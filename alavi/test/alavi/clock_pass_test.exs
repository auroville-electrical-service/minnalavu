defmodule Alavi.ClockPassTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase
  import ExUnit.CaptureLog

  alias Alavi.{ClockPass, MeterClockRead, MeterClockWrite, MeterUtcOffsetRead}
  alias Alavi.ClockPass.{Mark, ModelStop, UtcOffset}
  alias Alavi.Modbus.ClockWrite
  alias Alavi.Selectors.{Record, Store}
  alias Simulator.Meter

  @moduletag :capture_log

  @clock 173
  @history 520
  # Where the simulator's faults find unit 1's code 65 request: its bytes 2 and 3.
  @code_65 {1, 0x0300}

  describe "plan/3" do
    # Clear of a quarter hour by 7 and a half minutes.
    @ntp ~N[2027-01-02 10:07:30.000]

    defp plan(ahead_s, ntp \\ @ntp),
      do: ClockPass.plan("elite_440", NaiveDateTime.add(ntp, ahead_s), ntp)

    defp written(ahead_s) do
      {:write, write} = plan(ahead_s)
      ClockWrite.written(write)
    end

    test "within 30 s left alone, beyond it moved all the way to NTP time" do
      assert plan(30) == :near
      assert plan(-30) == :near
      assert written(31) == ~N[2027-01-02 10:07:30]
      assert written(-31) == ~N[2027-01-02 10:07:30]
      assert written(119) == ~N[2027-01-02 10:07:30]
    end

    test "beyond 120 s moved by 120 s, either way" do
      assert written(200) == ~N[2027-01-02 10:08:50]
      assert written(-200) == ~N[2027-01-02 10:06:10]
    end

    test "beyond 2 hours left for a forced set" do
      assert {:write, _} = plan(-7_200)
      assert plan(7_201) == {:far, 7_201_000}
      assert plan(-7_201) == {:far, -7_201_000}
    end

    test "near a quarter hour of the meter's own clock, waits until a second after it is clear" do
      # The meter reads 10:00:20 and is to move by 40.5 s: clear at 10:00:50.5.
      assert plan(-40, ~N[2027-01-02 10:01:00.000]) == {:wait, 31_500}
      # NTP time is on the quarter, the meter's clock 7 min past it.
      assert {:write, _} = plan(420, ~N[2027-01-02 10:00:00.000])
    end

    test "a 440 is sent an adjust in local time, a 500 a small set in UTC" do
      fast = NaiveDateTime.add(@ntp, 60)
      assert {:write, w440} = ClockPass.plan("elite_440", fast, @ntp)
      assert {:write, w500} = ClockPass.plan("elite_500", fast, @ntp)

      assert {ClockWrite.kind(w440), ClockWrite.written(w440)} ==
               {:adjust, ~N[2027-01-02 10:07:30]}

      assert {ClockWrite.kind(w500), ClockWrite.written(w500)} ==
               {:small_set, ~N[2027-01-02 04:37:30]}
    end
  end

  # A 440 at unit 1 whose clock is now `into_s` past a quarter hour, and NTP
  # time such that it is `ahead_s` ahead of it. `shift` moves the day.
  defp clocks(ahead_s, into_s \\ 400) do
    {:ok, shift} = Agent.start_link(fn -> 0 end)
    offset_s = Integer.mod(into_s - System.os_time(:second), 900)

    %{
      offset_s: offset_s,
      ntp_offset: fn -> {:ok, (offset_s - ahead_s) * 1_000} end,
      shift: shift,
      clock: fn -> DateTime.add(DateTime.utc_now(), Agent.get(shift, & &1)) end,
      now: fn -> System.os_time(:millisecond) + Agent.get(shift, & &1) * 1_000 end
    }
  end

  defp sim!(clocks, model \\ "elite_440", zone_s \\ 19_800) do
    meter =
      1
      |> Meter.new(Simulator.Profile.load!(model))
      |> Meter.clock(clocks.offset_s, 0)
      |> Meter.zone(zone_s)

    start_chain!(:tcp, [meter], now: clocks.now)
  end

  defp poll!(port, clocks, dir, opts \\ []) do
    {model, opts} = Keyword.pop(opts, :model, "elite_440")
    {changes, opts} = Keyword.pop(opts, :endpoint, %{"adjust_clocks" => true})

    defaults = [
      config: config!([endpoint(port, "tcp", [meter(1, model)], changes)]),
      sink: {Alavi.TestSink, self()},
      clock: clocks.clock,
      raw_log: raw_log(),
      status: no_status(),
      selectors_dir: dir,
      recheck_ms: 20,
      ntp_offset: clocks.ntp_offset
    ]

    start_supervised!({Alavi.Pollers, Keyword.merge(defaults, opts)})
  end

  # The next recorded clock write, with the reads beside it.
  defp write!(timeout \\ 2_000) do
    receive do
      {:recorded, events} ->
        case List.last(events) do
          %MeterClockWrite{} = write -> {Enum.drop(events, -1), write}
          _reading -> write!(timeout)
        end
    after
      timeout -> flunk("no clock write recorded")
    end
  end

  defp no_write!(ms \\ 300) do
    receive do
      {:recorded, events} ->
        refute Enum.any?(events, &match?(%MeterClockWrite{}, &1))
        no_write!(ms)
    after
      ms -> :ok
    end
  end

  # The next UTC offset read recorded.
  defp offset_read!(timeout \\ 2_000) do
    receive do
      {:recorded, [%MeterUtcOffsetRead{} = read]} -> read
      {:recorded, _other} -> offset_read!(timeout)
    after
      timeout -> flunk("no UTC offset read recorded")
    end
  end

  defp no_offset_or_write!(ms \\ 300) do
    receive do
      {:recorded, events} ->
        refute Enum.any?(events, &(&1.__struct__ in [MeterClockWrite, MeterUtcOffsetRead]))
        no_offset_or_write!(ms)
    after
      ms -> :ok
    end
  end

  defp moved_s([before, after_]), do: NaiveDateTime.diff(after_.meter_time, before.meter_time)

  defp clocks_dir(dir), do: Path.join(dir, "clocks")

  describe "Poller.start_link/1" do
    @describetag :tmp_dir

    test "a clock a minute fast is set back to NTP time, recorded with the reads either side",
         ctx do
      clocks = clocks(60)
      {_sim, port} = sim!(clocks)
      poll!(port, clocks, ctx.tmp_dir)

      assert {[%MeterClockRead{} = before, %MeterClockRead{} = after_] = reads, write} = write!()
      assert %{kind: :adjust, outcome: :ok, meter_serial: "SIM-1", unit_id: 1} = write

      assert {write.read_before_at, write.read_after_at} ==
               {before.collector_at, after_.collector_at}

      assert moved_s(reads) in -61..-58
      assert abs(NaiveDateTime.diff(after_.meter_time, write.written)) <= 1
      assert {:ok, %Mark{stopped: nil}} = Mark.load(clocks_dir(ctx.tmp_dir), "SIM-1")
      no_write!()
    end

    test "one ten minutes slow is moved 120 s a day, and not again by a restart", ctx do
      clocks = clocks(-600)
      {_sim, port} = sim!(clocks)
      poll!(port, clocks, ctx.tmp_dir)
      assert {reads, _write} = write!()
      assert moved_s(reads) in 118..121

      :ok = stop_supervised(Alavi.Pollers)
      poll!(port, clocks, ctx.tmp_dir)
      no_write!()

      Agent.update(clocks.shift, &(&1 + 86_400))
      assert {reads, _write} = write!()
      assert moved_s(reads) in 118..121
      no_write!()
    end

    test "nothing is written to one in time or hours off, or where not switched on",
         ctx do
      for {name, clocks, model, changes} <- [
            {"near", clocks(20), "elite_440", %{"adjust_clocks" => true}},
            {"far", clocks(3 * 3_600), "elite_440", %{"adjust_clocks" => true}},
            {"off", clocks(60), "elite_440", %{}}
          ] do
        {_sim, port} = sim!(clocks, model)
        poll!(port, clocks, Path.join(ctx.tmp_dir, name), model: model, endpoint: changes)
        no_write!()
        :ok = stop_supervised(Alavi.Pollers)
      end
    end

    test "near a quarter hour, the pass comes back once the meter's clock is clear of it", ctx do
      # A step of 40 s needs 50 s clear: 2 s from now, and a second more.
      clocks = clocks(40, 48)
      {_sim, port} = sim!(clocks)
      poll!(port, clocks, ctx.tmp_dir)
      no_write!(1_500)
      assert {[before | _] = reads, %{outcome: :ok}} = write!(5_000)
      assert moved_s(reads) in -41..-38

      assert Integer.mod(NaiveDateTime.diff(before.meter_time, ~N[2000-01-01 00:00:00]), 900) >=
               50
    end

    test "with no NTP answer nothing is written, and the pass does not ask again at once", ctx do
      test = self()

      ntp_offset = fn ->
        send(test, :asked)
        {:error, :unanswered}
      end

      clocks = clocks(60)
      {_sim, port} = sim!(clocks)
      poll!(port, clocks, ctx.tmp_dir, ntp_offset: ntp_offset)
      assert_receive :asked, 2_000
      no_write!()
      refute_received :asked
      assert Mark.load(clocks_dir(ctx.tmp_dir), "SIM-1") == :none
    end

    test "a meter that refuses is written to no more until its file is deleted", ctx do
      clocks = clocks(60)
      {sim, port} = sim!(clocks)
      Simulator.faults(sim, refused_writes: [{{1, @clock}, 3}])

      log =
        capture_log(fn ->
          poll!(port, clocks, ctx.tmp_dir)
          assert {[_before, _after], %{outcome: {:error, {:exception, 3}}}} = write!()
        end)

      assert log =~ "refused a write, exception 3"
      Simulator.clear_faults(sim)
      Agent.update(clocks.shift, &(&1 + 86_400))
      no_write!()

      File.rm!(Mark.path(clocks_dir(ctx.tmp_dir), "SIM-1"))
      Agent.update(clocks.shift, &(&1 + 86_400))
      assert {_reads, %{outcome: :ok}} = write!()
    end

    test "a write the gateway did not pass on is not sent again that day, and is the next", ctx do
      clocks = clocks(60)
      {sim, port} = sim!(clocks)
      Simulator.faults(sim, refused_writes: [{{1, @clock}, 0x0B}])
      poll!(port, clocks, ctx.tmp_dir)
      assert {_reads, %{outcome: {:error, {:exception, 0x0B}}}} = write!()
      no_write!()

      Simulator.clear_faults(sim)
      Agent.update(clocks.shift, &(&1 + 86_400))
      assert {_reads, %{outcome: :ok}} = write!()
    end

    test "a write confirmed that did not move the clock stops the meter", ctx do
      clocks = clocks(60)
      {sim, port} = sim!(clocks)
      Simulator.faults(sim, lost_writes: [{1, @clock}])
      poll!(port, clocks, ctx.tmp_dir)
      assert {_reads, %{outcome: :ok}} = write!()
      assert {:ok, %Mark{stopped: why}} = Mark.load(clocks_dir(ctx.tmp_dir), "SIM-1")
      assert why =~ "from the time written"
    end

    test "a write the collector stopped before recording is recorded at the next start, once, " <>
           "though switched off since",
         ctx do
      clocks = clocks(60)
      {_sim, port} = sim!(clocks)
      sink = {Alavi.CrashingClockSink, {self(), :counters.new(1, [])}}
      poll!(port, clocks, ctx.tmp_dir, sink: sink)

      assert {[%MeterClockRead{} = before], write} = write!()
      assert %{outcome: {:error, :outcome_not_kept}, read_after_at: nil} = write
      assert write.read_before_at == before.collector_at
      no_write!()

      :ok = stop_supervised(Alavi.Pollers)
      poll!(port, clocks, ctx.tmp_dir, endpoint: %{})
      no_write!()
    end

    test "a 500 is asked its UTC offset once, then set as a 440 is adjusted", ctx do
      clocks = clocks(-600)
      {sim, port} = sim!(clocks, "elite_500")
      poll!(port, clocks, ctx.tmp_dir, model: "elite_500")

      assert %{outcome: {:ok, 19_800}, meter_serial: "SIM-1", unit_id: 1} = offset_read!()
      assert {reads, %{kind: :small_set, outcome: :ok}} = write!()
      assert moved_s(reads) in 118..121

      # Asked again, it would now refuse, and be sent nothing.
      Simulator.faults(sim, refused_reads: [{@code_65, 1}])
      Agent.update(clocks.shift, &(&1 + 86_400))
      assert {reads, %{kind: :small_set, outcome: :ok}} = write!()
      assert moved_s(reads) in 118..121
    end

    test "a 500 set to another offset, or that refuses to say, is sent nothing, nor asked again",
         ctx do
      for {name, zone_s, faults, outcome} <- [
            {"utc", 0, [], {:ok, 0}},
            {"refuses", 19_800, [refused_reads: [{@code_65, 1}]], {:error, {:exception, 1}}}
          ] do
        clocks = clocks(60)
        dir = Path.join(ctx.tmp_dir, name)
        {sim, port} = sim!(clocks, "elite_500", zone_s)
        Simulator.faults(sim, faults)
        poll!(port, clocks, dir, model: "elite_500")
        assert %{outcome: ^outcome} = offset_read!()

        Simulator.clear_faults(sim)
        Agent.update(clocks.shift, &(&1 + 86_400))
        no_offset_or_write!()
        :ok = stop_supervised(Alavi.Pollers)
      end
    end

    test "a 500 whose offset did not come is sent nothing, and asked again the next day", ctx do
      for {faults, outcome} <- [
            {[silent_reads: [@code_65]], {:error, :timeout}},
            {[refused_reads: [{@code_65, 0x0B}]], {:error, {:exception, 0x0B}}}
          ] do
        clocks = clocks(60)
        {sim, port} = sim!(clocks, "elite_500")
        dir = Path.join(ctx.tmp_dir, inspect(elem(outcome, 1)) |> String.replace(~r/\W/, "_"))
        Simulator.faults(sim, faults)
        poll!(port, clocks, dir, model: "elite_500")
        assert %{outcome: ^outcome} = offset_read!()
        no_offset_or_write!()

        Simulator.clear_faults(sim)
        Agent.update(clocks.shift, &(&1 + 86_400))
        assert %{outcome: {:ok, 19_800}} = offset_read!()
        assert {_reads, %{outcome: :ok}} = write!()
        :ok = stop_supervised(Alavi.Pollers)
      end
    end

    test "an offset the sink refused is asked for again, and nothing written", ctx do
      clocks = clocks(60)
      {_sim, port} = sim!(clocks, "elite_500")
      poll!(port, clocks, ctx.tmp_dir, model: "elite_500", sink: {Alavi.RefusingSink, self()})
      assert %{outcome: {:ok, 19_800}} = offset_read!()
      no_offset_or_write!()
      assert UtcOffset.load(clocks_dir(ctx.tmp_dir), "SIM-1") == :none
    end

    test "a 500 set that lands wrong stops every 500, and no 440, until both files are deleted",
         ctx do
      clocks = clocks(60)
      {sim, port} = sim!(clocks, "elite_500")
      Simulator.faults(sim, lost_writes: [{1, 1871}])

      log =
        capture_log(fn ->
          poll!(port, clocks, ctx.tmp_dir, model: "elite_500")
          assert {_reads, %{outcome: :ok}} = write!()
          eventually!(fn -> ModelStop.load(clocks_dir(ctx.tmp_dir), "elite_500") != :none end)
        end)

      assert log =~ "no more writes to any elite_500's clock"
      :ok = stop_supervised(Alavi.Pollers)
      Simulator.clear_faults(sim)

      # Not the meter's own stop alone: another 500 would be sent nothing too.
      File.rm!(Mark.path(clocks_dir(ctx.tmp_dir), "SIM-1"))
      poll!(port, clocks, ctx.tmp_dir, model: "elite_500")
      no_offset_or_write!()
      :ok = stop_supervised(Alavi.Pollers)

      {_sim, port_440} = sim!(clocks)
      poll!(port_440, clocks, ctx.tmp_dir)
      assert {_reads, %{kind: :adjust, outcome: :ok}} = write!()
      :ok = stop_supervised(Alavi.Pollers)

      File.rm!(ModelStop.path(clocks_dir(ctx.tmp_dir), "elite_500"))
      File.rm!(Mark.path(clocks_dir(ctx.tmp_dir), "SIM-1"))
      poll!(port, clocks, ctx.tmp_dir, model: "elite_500")
      assert {_reads, %{kind: :small_set, outcome: :ok}} = write!()
    end

    test "while a selector restore is owed no clock is written, and once it is done one is",
         ctx do
      clocks = clocks(60)
      {sim, port} = sim!(clocks)
      :ok = Simulator.select(sim, 1, @history, 3)
      Simulator.faults(sim, refused_writes: [{{1, @history}, 4}])

      :ok =
        Store.owe(ctx.tmp_dir, %Record{
          endpoint: %{host: "127.0.0.1", port: port},
          unit_id: 1,
          model: "elite_440",
          selectors: [%{name: :history, value: 0, bound: 6}]
        })

      poll!(port, clocks, ctx.tmp_dir)
      no_write!()
      Simulator.clear_faults(sim)
      assert {_reads, %{outcome: :ok}} = write!()
    end
  end

  describe "step/3" do
    @describetag :tmp_dir

    # A meter whose clock reads 60 s ahead of NTP, then `after_s` from that;
    # its write ends in `outcome`.
    defp step!(dir, outcome, after_s) do
      [endpoint] = config!([endpoint(502, "tcp", [meter(1, "elite_440")])]).endpoints
      [meter] = endpoint.meters
      # Seven and a half minutes past a quarter hour, whenever the test runs.
      now = ~U[2027-01-02 10:07:30Z]
      {:ok, reads} = Agent.start_link(fn -> [60, 60 + after_s] end)

      io = %{
        identify: fn _meter, state -> {{:ok, %{serial: "SIM-1", product_code: "P"}}, state} end,
        read: fn state, _read ->
          ahead = Agent.get_and_update(reads, fn [s | rest] -> {s, rest} end)
          {{:ok, words(NaiveDateTime.add(Alavi.LocalTime.of(now), ahead))}, state}
        end,
        client: fn state, _send -> {outcome, state} end,
        offset: fn -> {:ok, 0} end
      }

      state = %{
        endpoint: endpoint,
        sink: {Alavi.TestSink, self()},
        clock: fn -> now end,
        clocks_dir: dir
      }

      assert {:done, ^state} = ClockPass.step(meter, state, io)
      assert_received {:recorded, [_before, _after, %MeterClockWrite{outcome: ^outcome}]}
      {:ok, mark} = Mark.load(dir, "SIM-1")
      mark.stopped
    end

    defp words(time) do
      seconds = NaiveDateTime.diff(time, ~N[1988-01-01 00:00:00])
      [rem(seconds, 0x10000), div(seconds, 0x10000)]
    end

    test "a write with no reply stops no meter, landed or not", %{tmp_dir: dir} do
      assert step!(dir, {:error, :timeout}, -60) == nil
      File.rm_rf!(dir)
      assert step!(dir, {:error, :timeout}, 0) == nil
    end

    test "a clock then at neither time, reply or not, stops the meter", %{tmp_dir: dir} do
      assert step!(dir, {:error, :timeout}, 600) =~ "it read 660 s from the time written"
      File.rm_rf!(dir)
      assert step!(dir, :ok, 600) =~ "it read 660 s from the time written"
    end
  end

  describe "settle/1" do
    @describetag :tmp_dir

    test "a write the sink refuses is kept, and recorded when it next takes one", ctx do
      clocks = clocks(60)
      {_sim, port} = sim!(clocks)
      poll!(port, clocks, ctx.tmp_dir, sink: {Alavi.RefusingSink, self()})
      assert {[_before, _after], %{sent_at: sent_at}} = write!()
      :ok = stop_supervised(Alavi.Pollers)

      state = %{
        endpoint: %{host: "127.0.0.1", port: port},
        sink: {Alavi.TestSink, self()},
        clock: clocks.clock,
        clocks_dir: clocks_dir(ctx.tmp_dir)
      }

      assert ClockPass.settle(state) == :ok
      assert {[_before], %{sent_at: ^sent_at, outcome: {:error, :outcome_not_kept}}} = write!()
      assert ClockPass.settle(state) == :ok
      no_write!()
    end
  end
end
