defmodule Alavi.ClockTrial do
  @moduledoc """
  One clock write to one meter, on an operator's command, to see what it does
  (`mix alavi.clock_write`): the meter copied in full, an NTP check, the
  meter clock read, one adjust, small set or forced set
  (`Alavi.Modbus.ClockWrite`), the clock read again, and the meter copied in
  full again.

  Nothing is written unless the first copy finished with no store failing and
  the NTP check answered. An adjust or small set asked for too near a quarter
  hour of the meter's clock waits, disconnected, until it is clear of it. The
  copies, both clock reads and the check go to a buffer in `out_dir`
  (`Alavi.Buffer`), to be drained into a store like a collector's; the write
  itself, which the batch has no field for yet, and each step's outcome go to
  `out_dir/trial.json`.

  The copies run `Alavi.Copy.Copier` as a poller does, each from empty
  progress, so each copies every entry the meter holds. The process is its
  own status server: the copier's reports arrive as casts in its mailbox.
  """

  alias Alavi.{Buffer, ClockCheck, Sink}
  alias Alavi.Clock.Check
  alias Alavi.Config.Meter
  alias Alavi.Copy.{Copier, Run}
  alias Alavi.Decode.Stored, as: Decode
  alias Alavi.Modbus.{Client, ClockWrite}
  alias Alavi.Profile
  alias Alavi.Profile.Identity

  @check_max_age_ms 60 * 60 * 1_000

  @enforce_keys [
    :host,
    :port,
    :framing,
    :unit_id,
    :profile,
    :kind,
    :base,
    :plus_s,
    :zone_offset_s,
    :ntp_servers,
    :ntp_port,
    :out_dir,
    :timeout_ms,
    :retries
  ]
  defstruct @enforce_keys

  @typedoc """
  The write's time is `base` plus `plus_s`, in the meter's frame: `:ntp` is
  NTP time shifted by `zone_offset_s`, the meter's offset from UTC; `:meter`
  is the meter's own time. A model that takes a written time as UTC is sent
  it less `zone_offset_s` (`Alavi.Modbus.ClockWrite`).
  """
  @type t :: %__MODULE__{
          host: String.t(),
          port: :inet.port_number(),
          framing: :tcp | :rtu_over_tcp,
          unit_id: 1..247,
          profile: Profile.t(),
          kind: ClockWrite.kind(),
          base: :ntp | :meter,
          plus_s: integer(),
          zone_offset_s: integer(),
          ntp_servers: [String.t(), ...],
          ntp_port: :inet.port_number(),
          out_dir: Path.t(),
          timeout_ms: pos_integer(),
          retries: non_neg_integer()
        }

  @spec run(t()) :: :ok | {:error, String.t()}
  def run(%__MODULE__{} = trial) do
    :ok = File.mkdir_p!(trial.out_dir)
    {:ok, buffer} = Buffer.start_link(buffer_options(trial.out_dir))
    state = state(trial, {Buffer, buffer})

    {result, state} = steps(state)
    record = Map.put(state.record, "result", outcome(result))
    File.write!(Path.join(trial.out_dir, "trial.json"), JSON.encode!(record))
    GenServer.stop(buffer)
    result
  end

  defp outcome(:ok), do: "ok"
  defp outcome({:error, why}), do: why

  defp buffer_options(out_dir) do
    [
      dir: Path.join(out_dir, "buffer"),
      max_bytes: 1_000_000_000,
      max_batch_events: 1_000,
      clock_status: &Alavi.Clock.unsynced/0
    ]
  end

  defp state(trial, sink) do
    %{
      trial: trial,
      meter: %Meter{
        unit_id: trial.unit_id,
        serial: nil,
        profile: trial.profile,
        interval_ms: 1,
        retry_ms: 1
      },
      endpoint: %{host: trial.host, port: trial.port},
      client: nil,
      connections: 0,
      sink: sink,
      status: self(),
      clock: fn -> DateTime.utc_now(:microsecond) end,
      selectors_dir: Path.join(trial.out_dir, "selectors"),
      copies_dir: nil,
      owed: false,
      record: %{
        "endpoint" => %{"host" => trial.host, "port" => trial.port},
        "framing" => Atom.to_string(trial.framing),
        "unit_id" => trial.unit_id,
        "profile" => trial.profile.name,
        "profile_version" => trial.profile.version,
        "kind" => Atom.to_string(trial.kind),
        "base" => Atom.to_string(trial.base),
        "plus_s" => trial.plus_s,
        "zone_offset_s" => trial.zone_offset_s
      }
    }
  end

  defp steps(state) do
    result =
      with {:ok, check, state} <- ntp(state),
           {:ok, state} <- connect(state),
           {:ok, state} <- copy(state, "copy_before"),
           {:ok, serial, state} <- identify_again(state),
           {:ok, state} <- write(state, serial, check) do
        copy(state, "copy_after")
      end

    case result do
      {:ok, state} -> {:ok, close(state)}
      {:error, why, state} -> {{:error, why}, close(state)}
    end
  end

  defp close(%{client: %Client{} = client} = state), do: %{state | client: Client.close(client)}
  defp close(state), do: state

  defp ntp(state) do
    opts = %{clock: state.clock, port: state.trial.ntp_port, timeout_ms: 5_000}
    checks = Check.ask(state.trial.ntp_servers, :start, opts)
    :ok = Sink.record(state.sink, checks)
    state = put(state, "clock_checks", Enum.map(checks, &ClockCheck.to_wire/1))

    case List.last(checks) do
      %ClockCheck{outcome: {:answered, _}} = check ->
        {:ok, check, put(state, "offset_ms", ClockCheck.offset_ms(check))}

      _ ->
        {:error, "no NTP server answered; nothing was written", state}
    end
  end

  defp connect(state) do
    t = state.trial

    case Client.connect(t.host, t.port, t.framing, timeout: t.timeout_ms, max_timeouts: 1) do
      {:ok, client} ->
        {:ok, %{state | client: Client.gateway_retries(client, t.retries), connections: 1}}

      {:error, reason} ->
        {:error, "cannot connect to #{t.host}:#{t.port}: #{inspect(reason)}", state}
    end
  end

  defp copy(state, label) do
    state = %{state | copies_dir: Path.join(state.trial.out_dir, label), owed: false}
    {run, state} = run_copy(Run.new([state.meter]), state)
    failures = copy_failures([])

    state =
      put(state, label, %{
        "outcome" => inspect(Run.outcome(run)),
        "failures" => Enum.map(failures, &inspect/1),
        "restore_owed" => state.owed
      })

    if Run.outcome(run) == :done and failures == [] and not state.owed,
      do: {:ok, state},
      else: {:error, "#{label} did not finish whole; see trial.json", state}
  end

  defp run_copy(run, state) do
    if Run.done?(run) do
      {run, state}
    else
      {run, state} = Copier.step(run, state, io())
      run_copy(run, state)
    end
  end

  defp copy_failures(acc) do
    receive do
      {:"$gen_cast", {:copy, _endpoint, {:error, unit, why}}} ->
        copy_failures([{unit, why} | acc])

      {:"$gen_cast", _report} ->
        copy_failures(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp io do
    %{
      identify: &identify/2,
      read: &read/2,
      connect: &held/1,
      answers: fn _meter, _state -> false end,
      client: fn state, call ->
        {result, client} = call.(state.client)
        {result, %{state | client: client}}
      end,
      owe_restore: &%{&1 | owed: true}
    }
  end

  # A trial never connects again on its own: a copy cut short fails it.
  defp held(%{client: %Client{socket: socket}} = state) when socket != nil, do: {:ok, state}
  defp held(state), do: {:error, :closed, state}

  defp read(%{client: %Client{}} = state, {unit, table, address, count}) do
    case Client.read(state.client, unit, table, address, count) do
      {:ok, words, client} -> {{:ok, words}, %{state | client: client}}
      {:error, error, client} -> {{:error, error}, %{state | client: client}}
    end
  end

  defp read(state, _read), do: {{:error, :closed}, state}

  defp identify(%Meter{unit_id: unit, profile: %{identity: identity}}, state) do
    {results, state} =
      identity
      |> Identity.requests()
      |> Enum.reduce({%{}, state}, &identity_request(&1, &2, unit))

    case Identity.verdict(identity, results) do
      {:ok, %{serial: serial, product_code: code} = seen}
      when is_binary(serial) and is_binary(code) ->
        {{:ok, seen}, state}

      {{:mismatch, detail}, seen} ->
        {{:missed, {:profile_mismatch, detail}, 0, seen.serial}, state}

      {outcome, seen} ->
        {{:missed, outcome, 0, seen.serial}, state}
    end
  end

  # A meter refuses a whole request if any register in it is missing, so on
  # an exception each read in it is made alone.
  defp identity_request({_, _, _, [single]}, acc, unit), do: identity_read(single, acc, unit)

  defp identity_request({table, address, count, reads} = request, {results, state}, unit) do
    case read(state, {unit, table, address, count}) do
      {{:ok, words}, state} ->
        {Map.merge(results, Identity.split(request, words)), state}

      {{:error, {:exception, _}}, state} ->
        Enum.reduce(reads, {results, state}, &identity_read(&1, &2, unit))

      {{:error, _} = error, state} ->
        {Map.new(reads, &{elem(&1, 0), error}) |> Map.merge(results), state}
    end
  end

  defp identity_read({check, table, address, count}, {results, state}, unit) do
    {result, state} = read(state, {unit, table, address, count})
    {Map.put(results, check, result), state}
  end

  defp identify_again(state) do
    case identify(state.meter, state) do
      {{:ok, %{serial: serial}}, state} -> {:ok, serial, put(state, "serial", serial)}
      {missed, state} -> {:error, "the meter was not identified: #{inspect(missed)}", state}
    end
  end

  defp write(state, serial, check) do
    with :ok <- fresh(check, state),
         {:ok, before, at, state} <- meter_clock(state, serial, "before") do
      state |> request(check, before, at) |> write(state, serial, check)
    end
  end

  defp write({:ok, request}, state, serial, _check) do
    with {:ok, state} <- send_write(state, request), do: after_write(state, serial)
  end

  defp write({:error, {:near_boundary, ms}}, state, serial, check) do
    with {:ok, state} <- wait(state, ms), do: write(state, serial, check)
  end

  defp write({:error, why}, state, _serial, _check),
    do: {:error, "no write built: #{inspect(why)}", state}

  # Disconnected, since a gateway may drop an idle connection. The clock reads
  # in whole seconds, so a second more than asked.
  defp wait(state, ms) do
    state = close(state)
    Process.sleep(ms + 1_000)
    connect(put(state, "waited_ms", Map.get(state.record, "waited_ms", 0) + ms + 1_000))
  end

  defp fresh(check, state) do
    if DateTime.diff(state.clock.(), check.t4, :millisecond) <= @check_max_age_ms,
      do: :ok,
      else: {:error, "the NTP check is more than an hour old; nothing was written", state}
  end

  defp meter_clock(state, serial, label) do
    case Copier.meter_clock(state.meter, serial, state, &read/2) do
      {{:ok, words}, state} ->
        at = System.monotonic_time(:millisecond)
        {:ok, meter_time} = Decode.stamp(state.trial.profile.meter_clock, words)
        {:ok, meter_time, at, put(state, label, NaiveDateTime.to_iso8601(meter_time))}

      {{:error, why}, state} ->
        {:error, "the meter clock was not read #{label} the write: #{inspect(why)}", state}
    end
  end

  # The meter's time now, from its read and the time since; the target,
  # rounded to the second.
  defp request(state, check, meter_time, read_at) do
    t = state.trial

    meter_now =
      NaiveDateTime.add(meter_time, System.monotonic_time(:millisecond) - read_at, :millisecond)

    to =
      NaiveDateTime.add(
        base(t.base, state, check, meter_now),
        t.plus_s * 1_000 + 500,
        :millisecond
      )

    case t.kind do
      :adjust -> ClockWrite.adjust(t.profile.name, meter_now, to, t.zone_offset_s)
      :small_set -> ClockWrite.small_set(t.profile.name, meter_now, to, t.zone_offset_s)
      :set -> ClockWrite.set(t.profile.name, to, t.zone_offset_s)
    end
  end

  defp base(:meter, _state, _check, meter_now), do: meter_now

  defp base(:ntp, state, check, _meter_now) do
    state.clock.()
    |> DateTime.add(ClockCheck.offset_ms(check), :millisecond)
    |> DateTime.add(state.trial.zone_offset_s, :second)
    |> DateTime.to_naive()
  end

  defp send_write(state, request) do
    sent_at = state.clock.()
    {result, client} = Client.write_clock(state.client, state.trial.unit_id, request) |> split()

    state =
      put(%{state | client: client}, "written", %{
        "time" => NaiveDateTime.to_iso8601(ClockWrite.time(request)),
        "sent_at" => DateTime.to_iso8601(sent_at),
        "reply" => if(result == :ok, do: "ok", else: inspect(result))
      })

    if result == :ok,
      do: {:ok, state},
      else: {:error, "the write failed: #{inspect(result)}", state}
  end

  defp split({:ok, client}), do: {:ok, client}
  defp split({:error, error, client}), do: {error, client}

  defp after_write(state, serial) do
    state = reconnected(state)

    case meter_clock(state, serial, "after") do
      {:ok, _time, _at, state} -> {:ok, state}
      {:error, why, state} -> {:error, why, state}
    end
  end

  # A failed write closes the connection; one that landed keeps it, but a
  # gateway may still have dropped it.
  defp reconnected(%{client: %Client{socket: nil}} = state) do
    case connect(state) do
      {:ok, state} -> state
      {:error, _why, state} -> state
    end
  end

  defp reconnected(state), do: state

  defp put(state, key, value), do: %{state | record: Map.put(state.record, key, value)}
end
