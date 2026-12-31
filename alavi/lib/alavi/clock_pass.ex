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

  An Elite 440 is sent an adjust, an Elite 500, which refuses those, a small
  set. The 500 takes a written time as UTC and adds the offset it is set to,
  so it is asked that offset first, once (`Alavi.ClockPass.UtcOffset`), and
  sent nothing unless it is +05:30. A 500 whose clock a write leaves at a time
  nobody sent stops the writes to every 500 (`Alavi.ClockPass.ModelStop`).
  """

  require Logger

  alias Alavi.ClockPass.{Mark, ModelStop, Unrecorded, UtcOffset}
  alias Alavi.Config.Meter
  alias Alavi.Decode.Stored, as: Decode
  alias Alavi.{LocalTime, MeterClockRead, MeterClockWrite, MeterUtcOffsetRead, Sink}
  alias Alavi.Modbus.{Client, ClockWrite}

  @models ["elite_440", "elite_500"]
  @asked_offset ["elite_500"]
  # The meters' local time, India's.
  @utc_offset_s 19_800
  @threshold_ms 30_000
  @far_ms 2 * 60 * 60 * 1_000
  @landed_ms 3_000
  # Acknowledge, busy, and the gateway's own two: the meter did not judge the request.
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

  # contract: test/alavi/clock_pass_test.exs "plan/3"
  @doc """
  What to do with a clock of `model` that reads `meter_now` at the NTP time
  `ntp_now`, both in the meter's local time.
  `{:far, ms}` is how far ahead of NTP time the clock is.
  """
  @spec plan(ClockWrite.model(), NaiveDateTime.t(), NaiveDateTime.t()) :: plan()
  def plan(model, meter_now, ntp_now) do
    ahead = NaiveDateTime.diff(meter_now, ntp_now, :millisecond)

    cond do
      abs(ahead) <= @threshold_ms -> :near
      abs(ahead) > @far_ms -> {:far, ahead}
      true -> stepped(model, meter_now, -ahead)
    end
  end

  # Half a second more, as the write drops the fraction.
  defp stepped(model, meter_now, behind) do
    max = ClockWrite.max_step_s() * 1_000
    to = NaiveDateTime.add(meter_now, (behind + 500) |> min(max) |> max(-max), :millisecond)

    case request(model, meter_now, to) do
      {:ok, write} -> {:write, write}
      # The clock reads in whole seconds, so a second more than asked.
      {:error, {:near_boundary, ms}} -> {:wait, ms + 1_000}
    end
  end

  defp request("elite_440" = model, meter_now, to),
    do: ClockWrite.adjust(model, meter_now, to, @utc_offset_s)

  defp request("elite_500" = model, meter_now, to),
    do: ClockWrite.small_set(model, meter_now, to, @utc_offset_s)

  # contract: test/alavi/clock_pass_test.exs "step/3"
  @spec step(Meter.t(), state(), io()) :: {result(), state()}
  def step(meter, state, io) do
    case io.identify.(meter, state) do
      {{:ok, %{serial: serial}}, state} -> identified(meter, serial, state, io)
      {_missed, state} -> {:done, state}
    end
  end

  defp identified(meter, serial, state, io) do
    model = meter.profile.name

    with {:ok, last_day} <- meter_open(state, serial),
         :ok <- model_open(state, model),
         {:ok, state} <- offset_open(model in @asked_offset, meter, serial, state, io) do
      timed(meter, serial, last_day, state, io)
    else
      {:stopped, why} ->
        warn(state, meter, "its clock is not written, for #{why}")
        {:done, state}

      {:stopped, why, state} ->
        warn(state, meter, "its clock is not written, for #{why}")
        {:done, state}
    end
  end

  # The last day it was written, nil if never.
  defp meter_open(state, serial) do
    case Mark.load(state.clocks_dir, serial) do
      {:ok, %Mark{stopped: nil, day: day}} -> {:ok, day}
      :none -> {:ok, nil}
      {:ok, %Mark{stopped: why}} -> {:stopped, "#{why}; #{clear(state, serial)}"}
      {:error, unreadable} -> {:stopped, unreadable(unreadable)}
    end
  end

  defp model_open(state, model) do
    case ModelStop.load(state.clocks_dir, model) do
      :none -> :ok
      {:ok, why} -> {:stopped, "#{why}; #{clear_model(state, model)}"}
      {:error, unreadable} -> {:stopped, unreadable(unreadable)}
    end
  end

  defp offset_open(false, _meter, _serial, state, _io), do: {:ok, state}

  defp offset_open(true, meter, serial, state, io) do
    case UtcOffset.load(state.clocks_dir, serial) do
      {:ok, answer} -> offset_judged(answer, serial, state)
      :none -> ask_offset(meter, serial, state, io)
      {:error, unreadable} -> {:stopped, unreadable(unreadable), state}
    end
  end

  defp offset_judged({:offset, @utc_offset_s}, _serial, state), do: {:ok, state}

  defp offset_judged({:offset, seconds}, serial, state),
    do: {:stopped, "it is set #{seconds} s ahead of UTC; #{ask_again(state, serial)}", state}

  defp offset_judged({:refused, why}, serial, state),
    do: {:stopped, "it does not give its UTC offset, #{why}; #{ask_again(state, serial)}", state}

  # Kept on disk only once the sink has it: an answer it did not take is asked
  # for again, rather than never reaching the store.
  defp ask_offset(meter, serial, state, io) do
    {outcome, state} =
      io.client.(state, fn client ->
        case Client.read_utc_offset(client, meter.unit_id) do
          {:ok, seconds, client} -> {{:ok, seconds}, client}
          {:error, error, client} -> {{:error, error}, client}
        end
      end)

    read = %MeterUtcOffsetRead{
      endpoint: endpoint(state),
      unit_id: meter.unit_id,
      meter_serial: serial,
      read_at: state.clock.(),
      outcome: outcome
    }

    with :ok <- Sink.record(state.sink, [read]),
         {:ok, answer} <- answer(outcome),
         :ok <- UtcOffset.save(state.clocks_dir, serial, answer) do
      offset_judged(answer, serial, state)
    else
      {:error, why} -> {:stopped, "its UTC offset is not on record: #{inspect(why)}", state}
    end
  end

  # What the meter itself said is not asked again; anything else is, the next day.
  defp answer({:ok, seconds}), do: {:ok, {:offset, seconds}}

  defp answer({:error, {:exception, code}}) when code not in @passing,
    do: {:ok, {:refused, "exception #{code}"}}

  defp answer({:error, {:rejected, code}}), do: {:ok, {:refused, "rejected with code #{code}"}}
  defp answer({:error, _error} = unanswered), do: unanswered

  defp unreadable({:unreadable, path, why}), do: "#{path} does not read (#{why})"

  defp clear(state, serial),
    do: "to have it written again, delete #{Mark.path(state.clocks_dir, serial)}"

  defp clear_model(state, model),
    do: "to have any #{model} written again, delete #{ModelStop.path(state.clocks_dir, model)}"

  defp ask_again(state, serial),
    do: "to have it asked again, delete #{UtcOffset.path(state.clocks_dir, serial)}"

  defp timed(meter, serial, last_day, state, io) do
    with {%{} = before, state} <- read_clock(meter, serial, state, io),
         {{:ok, offset_ms}, state} <- {io.offset.(), state} do
      ntp_now = state.clock.() |> DateTime.add(offset_ms, :millisecond) |> LocalTime.of()
      day = NaiveDateTime.to_date(ntp_now)

      if last_day != nil and not Date.after?(day, last_day) do
        {:done, state}
      else
        meter.profile.name
        |> plan(now(before), ntp_now)
        |> planned(meter, before, day, state, io)
      end
    else
      {nil, state} -> {:done, state}
      {{:error, :unanswered}, state} -> {:no_time, state}
    end
  end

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
    do: {:refused, "it refused a write, exception #{code}"}

  defp stop(_outcome, _sent, _before, nil), do: nil

  defp stop(outcome, sent, before, after_) do
    off = off_ms(after_, sent.time, sent.at)

    cond do
      abs(off) <= @landed_ms ->
        nil

      outcome != :ok and abs(off_ms(after_, before.read.meter_time, before.at)) <= @landed_ms ->
        nil

      true ->
        {:astray, "it read #{div(off, 1_000)} s from the time written just after a write"}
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

  defp judged({kind, why}, meter, write, day, state) do
    warn(state, meter, "no more writes to its clock: #{why}; #{clear(state, write.meter_serial)}")
    state.clocks_dir |> Mark.save(mark(write, day, why)) |> kept(meter, state)
    if kind == :astray, do: stop_model(meter, write, why, state)
  end

  # Only the 500's writes go by an offset that could be wrong on every meter.
  defp stop_model(%Meter{profile: %{name: model}} = meter, write, why, state)
       when model in @asked_offset do
    warn(state, meter, "no more writes to any #{model}'s clock; #{clear_model(state, model)}")

    state.clocks_dir
    |> ModelStop.save(model, "#{write.meter_serial}: #{why}")
    |> kept(meter, state)
  end

  defp stop_model(_meter, _write, _why, _state), do: :ok

  defp kept(:ok, _meter, _state), do: :ok

  defp kept({:error, reason}, meter, state),
    do: warn(state, meter, "that its clock is not to be written is not kept: #{inspect(reason)}")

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
