defmodule Alavi.ClockPass do
  @moduledoc """
  The daily pass that steps meters' clocks to NTP time: one meter a step, its
  identity and clock read, at most one write, and the clock read again.

  A clock within 30 s of NTP time is left alone; one further off is moved to
  it, by at most 120 s a day (`Alavi.Modbus.ClockWrite`), so a clock far off
  comes in over days, each day's step taken from that day's read. One more
  than 2 hours off is left for an operator's forced set.

  A meter's day is used, on disk (`Alavi.ClockPass.Mark`), before its write is
  sent, so a write is sent once whatever stops in between; the write is kept
  there too (`Alavi.ClockPass.Unrecorded`) until the sink has it. No more go
  to a meter that refused one, or whose clock then read neither the time sent
  nor, unless it confirmed the write, the time it would have read without it. A
  gateway's or a busy meter's exception is no refusal.

  Only models in `writes?/1`: an Elite 500 is sent none until its own UTC
  offset is on record, which nothing reads yet.
  """

  require Logger

  alias Alavi.ClockPass.{Mark, Unrecorded}
  alias Alavi.Config.Meter
  alias Alavi.Decode.Stored, as: Decode
  alias Alavi.{LocalTime, MeterClockRead, MeterClockWrite, Sink}
  alias Alavi.Modbus.{Client, ClockWrite}

  @models ["elite_440"]
  @threshold_ms 30_000
  @far_ms 2 * 60 * 60 * 1_000
  @landed_ms 3_000
  # Acknowledge, busy, and the gateway's own two: the meter did not judge the write.
  @passing [0x05, 0x06, 0x0A, 0x0B]

  @typedoc "The poller's state, of which only these are read here."
  @type state :: %{
          :endpoint => %{
            :host => String.t(),
            :port => :inet.port_number(),
            optional(atom()) => term()
          },
          :sink => Sink.t(),
          :clock => (-> DateTime.t()),
          :clocks_dir => Path.t(),
          optional(atom()) => term()
        }

  @typedoc """
  How the poller reads: `read` tries again as its policy has it, connecting
  if need be; `client` sends on the connection held. `offset` is
  `Alavi.Clock.Check.offset/1`.
  """
  @type io :: %{
          identify: (Meter.t(), state() -> {term(), state()}),
          read: (state(), tuple() -> {{:ok, [0..0xFFFF]} | {atom(), term()}, state()}),
          client: (state(), (Client.t() -> {term(), Client.t()}) -> {term(), state()}),
          offset: (-> {:ok, integer()} | {:error, :unanswered})
        }

  @typedoc """
  `{:wait, ms}`: the meter's clock is too near a quarter hour; try it again
  then. `:no_time`: no NTP server answered, for this meter or any other.
  """
  @type result :: :done | {:wait, pos_integer()} | :no_time

  @type plan :: :near | {:far, integer()} | {:wait, pos_integer()} | {:write, ClockWrite.t()}

  @spec writes?(Meter.t()) :: boolean()
  def writes?(%Meter{profile: profile}),
    do: profile.name in @models and profile.meter_clock != nil

  # contract: test/alavi/clock_pass_test.exs "plan/4"
  @doc """
  What to do with a clock of `model` that reads `meter_now` at the NTP time
  `ntp_now`, both in the meter's local time, `zone_offset_s` ahead of UTC.
  `{:far, ms}` is how far ahead of NTP time the clock is.
  """
  @spec plan(ClockWrite.model(), NaiveDateTime.t(), NaiveDateTime.t(), integer()) :: plan()
  def plan(model, meter_now, ntp_now, zone_offset_s) do
    ahead = NaiveDateTime.diff(meter_now, ntp_now, :millisecond)

    cond do
      abs(ahead) <= @threshold_ms -> :near
      abs(ahead) > @far_ms -> {:far, ahead}
      true -> stepped(model, meter_now, -ahead, zone_offset_s)
    end
  end

  # Half a second more, as the write drops the fraction.
  defp stepped(model, meter_now, behind, zone_offset_s) do
    max = ClockWrite.max_step_s() * 1_000
    to = NaiveDateTime.add(meter_now, (behind + 500) |> min(max) |> max(-max), :millisecond)

    case ClockWrite.adjust(model, meter_now, to, zone_offset_s) do
      {:ok, write} -> {:write, write}
      # The clock reads in whole seconds, so a second more than asked.
      {:error, {:near_boundary, ms}} -> {:wait, ms + 1_000}
    end
  end

  # contract: test/alavi/clock_pass_test.exs "step/3"
  @spec step(Meter.t(), state(), io()) :: {result(), state()}
  def step(meter, state, io) do
    case io.identify.(meter, state) do
      {{:ok, %{serial: serial}}, state} -> identified(meter, serial, state, io)
      {_missed, state} -> {:done, state}
    end
  end

  defp identified(meter, serial, state, io) do
    case Mark.load(state.clocks_dir, serial) do
      {:ok, %Mark{stopped: nil, day: day}} ->
        timed(meter, serial, day, state, io)

      :none ->
        timed(meter, serial, nil, state, io)

      {:ok, %Mark{stopped: why}} ->
        warn(state, meter, "its clock is not written, for #{why}; #{clear(state, serial)}")
        {:done, state}

      {:error, {:unreadable, path, why}} ->
        warn(state, meter, "its clock is not written: #{path} does not read (#{why})")
        {:done, state}
    end
  end

  defp clear(state, serial),
    do: "to have it written again, delete #{Mark.path(state.clocks_dir, serial)}"

  defp timed(meter, serial, last_day, state, io) do
    with {%{} = before, state} <- read_clock(meter, serial, state, io),
         {{:ok, offset_ms}, state} <- {io.offset.(), state} do
      utc = DateTime.add(state.clock.(), offset_ms, :millisecond)
      ntp_now = LocalTime.of(utc)
      day = NaiveDateTime.to_date(ntp_now)

      if last_day != nil and not Date.after?(day, last_day) do
        {:done, state}
      else
        plan = plan(meter.profile.name, now(before), ntp_now, zone_s(utc, ntp_now))
        planned(plan, meter, before, day, state, io)
      end
    else
      {nil, state} -> {:done, state}
      {{:error, :unanswered}, state} -> {:no_time, state}
    end
  end

  defp zone_s(utc, local),
    do: local |> NaiveDateTime.diff(DateTime.to_naive(utc), :millisecond) |> div(1_000)

  defp planned(:near, _meter, _before, _day, state, _io), do: {:done, state}
  defp planned({:wait, ms}, _meter, _before, _day, state, _io), do: {{:wait, ms}, state}

  defp planned({:far, ms}, meter, _before, _day, state, _io) do
    warn(state, meter, "its clock is #{div(ms, 1_000)} s ahead of NTP time, too far to step")
    {:done, state}
  end

  defp planned({:write, request}, meter, before, day, state, io) do
    write = write(before.read, request, state.clock.())

    with :ok <- settle(state),
         :ok <- Mark.save(state.clocks_dir, mark(write, day, nil)),
         :ok <- Unrecorded.save(state.clocks_dir, before.read, write) do
      {:done, send_write(meter, {before, day, request, write}, state, io)}
    else
      {:error, why} ->
        warn(state, meter, "its clock is not written, for no record can be kept: #{inspect(why)}")
        {:done, state}
    end
  end

  defp write(%MeterClockRead{} = before, request, sent_at) do
    %MeterClockWrite{
      endpoint: before.endpoint,
      unit_id: before.unit_id,
      meter_serial: before.meter_serial,
      kind: ClockWrite.kind(request),
      written: ClockWrite.written(request),
      sent_at: sent_at,
      outcome: {:error, :outcome_not_kept},
      read_before_at: before.collector_at,
      read_after_at: nil
    }
  end

  defp mark(write, day, stopped),
    do: %Mark{serial: write.meter_serial, day: day, stopped: stopped}

  defp send_write(meter, {before, day, request, write}, state, io) do
    sent = %{time: ClockWrite.time(request), at: monotonic()}

    {outcome, state} =
      io.client.(state, fn client ->
        case Client.write_clock(client, meter.unit_id, request) do
          {:ok, client} -> {:ok, client}
          {:error, error, client} -> {{:error, error}, client}
        end
      end)

    {after_, state} = read_clock(meter, write.meter_serial, state, io)
    write = %{write | outcome: outcome, read_after_at: after_ && after_.read.collector_at}
    judged(stop(outcome, sent, before, after_), meter, write, day, state)
    record(state, meter, [before.read] ++ if(after_, do: [after_.read], else: []) ++ [write])
    state
  end

  defp stop({:error, {:exception, code}}, _sent, _before, _after) when code not in @passing,
    do: "it refused a write, exception #{code}"

  defp stop(_outcome, _sent, _before, nil), do: nil

  defp stop(outcome, sent, before, after_) do
    off = off_ms(after_, sent.time, sent.at)

    cond do
      abs(off) <= @landed_ms ->
        nil

      outcome != :ok and abs(off_ms(after_, before.read.meter_time, before.at)) <= @landed_ms ->
        nil

      true ->
        "it read #{div(off, 1_000)} s from the time written just after a write"
    end
  end

  # How far a clock read is ahead of one that showed `time` at `at`.
  defp off_ms(read, time, at),
    do: NaiveDateTime.diff(read.read.meter_time, time, :millisecond) - (read.at - at)

  defp judged(nil, meter, write, _day, state) do
    Logger.info(
      "#{label(state, meter)}: its clock written to #{write.written}: #{inspect(write.outcome)}"
    )
  end

  defp judged(why, meter, write, day, state) do
    warn(state, meter, "no more writes to its clock: #{why}; #{clear(state, write.meter_serial)}")

    with {:error, reason} <- Mark.save(state.clocks_dir, mark(write, day, why)),
         do:
           warn(
             state,
             meter,
             "that its clock is not to be written is not kept: #{inspect(reason)}"
           )
  end

  # Not recorded, the write stays on disk for `settle/1`.
  defp record(state, meter, events) do
    with :ok <- Sink.record(state.sink, events),
         :ok <- Unrecorded.clear(state.clocks_dir, endpoint(state)) do
      :ok
    else
      {:error, why} -> warn(state, meter, "its clock write is not settled: #{inspect(why)}")
    end
  end

  # contract: test/alavi/clock_pass_test.exs "settle/1"
  @doc "Record the endpoint's last write, if it was sent, or was about to be, and never recorded."
  @spec settle(state()) :: :ok | {:error, term()}
  def settle(state) do
    case Unrecorded.load(state.clocks_dir, endpoint(state)) do
      :none ->
        :ok

      {:ok, {before, write}} ->
        with :ok <- Sink.record(state.sink, [before, write]),
             do: Unrecorded.clear(state.clocks_dir, endpoint(state))

      {:error, {:unreadable, path, why}} ->
        Logger.warning("alavi clock pass: a write not recorded: #{path} does not read (#{why})")
    end
  end

  # `at` is monotonic, when the reply came.
  defp read_clock(meter, serial, state, io) do
    stamp = meter.profile.meter_clock
    {reply, state} = io.read.(state, {meter.unit_id, :holding, stamp.address, 2})
    at = monotonic()

    with {:ok, words} <- reply,
         {:ok, meter_time} <- Decode.stamp(stamp, words) do
      read = %MeterClockRead{
        endpoint: endpoint(state),
        unit_id: meter.unit_id,
        meter_serial: serial,
        profile: meter.profile.name,
        profile_version: meter.profile.version,
        meter_time: meter_time,
        collector_at: state.clock.()
      }

      {%{read: read, at: at}, state}
    else
      _not_read -> {nil, state}
    end
  end

  defp now(%{read: read, at: at}),
    do: NaiveDateTime.add(read.meter_time, monotonic() - at, :millisecond)

  defp endpoint(%{endpoint: %{host: host, port: port}}), do: %{host: host, port: port}

  defp warn(state, meter, line), do: Logger.warning("#{label(state, meter)}: #{line}")

  defp label(%{endpoint: %{host: host, port: port}}, meter),
    do: "alavi clock pass #{host}:#{port} unit #{meter.unit_id}"

  defp monotonic, do: System.monotonic_time(:millisecond)
end
