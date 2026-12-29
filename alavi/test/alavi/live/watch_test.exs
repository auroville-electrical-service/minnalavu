defmodule Alavi.Live.WatchTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase

  alias Alavi.Live
  alias Alavi.Live.{Maps, Sample, Watch}
  alias Alavi.{MissedRead, Poller, Pollers, Reading}
  alias Simulator.Meter

  @moduletag :capture_log
  @host "127.0.0.1"
  @limits %{every_ms: 50, keep_ms: 60_000, limit_ms: 60_000}

  # Units 1 (a 440) and 3 (a 500) polled once; the poller, its first round done.
  defp watched!(opts \\ []) do
    m440 = Meter.new(1, Simulator.Profile.load!("elite_440"))
    m500 = Meter.new(3, Simulator.Profile.load!("elite_500"))
    {sim, port} = start_chain!(:tcp, [m440, m500], Keyword.get(opts, :sim, []))
    changes = Keyword.get(opts, :endpoint, %{})
    units = [meter(1, "elite_440"), meter(3, "elite_500")]

    sup =
      start_supervised!(
        {Pollers,
         config: config!([endpoint(port, "tcp", units, changes)]),
         sink: {Alavi.TestSink, self()},
         clock: &DateTime.utc_now/0,
         raw_log: raw_log(),
         status: no_status(),
         selectors_dir: selectors_dir!(),
         watch: Map.merge(@limits, Keyword.get(opts, :limits, %{}))}
      )

    for _ <- 1..2, do: recorded!()
    for _ <- 1..2, do: assert_receive({:firmware, _}, 2_000)
    for _ <- 1..2, do: assert_receive({:meter_clock, _}, 2_000)
    [{_, pid, _, _}] = Supervisor.which_children(sup)
    %{sim: sim, sup: sup, port: port, poller: pid}
  end

  defp next!(ref, timeout \\ 2_000) do
    assert_receive {:alavi_watch, ^ref, event}, timeout
    event
  end

  defp sample!(ref, tries \\ 50) do
    case next!(ref) do
      {:sample, sample} -> sample
      {:missed, _, _} when tries > 0 -> sample!(ref, tries - 1)
    end
  end

  defp ended!(ref) do
    case next!(ref) do
      {:ended, why} -> why
      _event -> ended!(ref)
    end
  end

  describe "Poller.watch/3" do
    test "samples a 440 over and over: its identity, setup, clock and values" do
      %{sim: sim, poller: poller} = watched!()
      Simulator.live(sim, 1, "voltage_l1", Decimal.new("231.5"))
      Simulator.live(sim, 1, "voltage_l2", :nan)
      Simulator.live(sim, 1, "wiring", Decimal.new(3))

      assert {:ok, ref} = Poller.watch(poller, 1, self())
      assert %Sample{serial: "SIM-1", product_code: "ELITE440-445"} = sample = sample!(ref)
      assert sample.setup["wiring"] == {3, "LT 3-phase 4-wire"}
      assert sample.setup["primary_voltage"] == Decimal.new(240)
      assert sample.values["voltage_l1"] == Decimal.new("231.5")
      assert sample.values["voltage_l2"] == nil
      # The simulated meter keeps UTC as its local time.
      assert abs(NaiveDateTime.diff(sample.meter_time, DateTime.to_naive(sample.at))) <= 1

      Simulator.live(sim, 1, "voltage_l1", Decimal.new("232.5"))
      sample!(ref)
      assert sample!(ref).values["voltage_l1"] == Decimal.new("232.5")
    end

    test "samples a 500, all of its values" do
      %{poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 3, self())
      assert %Sample{serial: "SIM-3"} = sample = sample!(ref)
      assert sample.setup["wiring"] == {1, "HV 3-phase 4-wire"}
      assert map_size(sample.values) == 63
      assert Enum.all?(sample.values, fn {_key, value} -> value != nil end)
      assert abs(NaiveDateTime.diff(sample.meter_time, DateTime.to_naive(sample.at))) <= 1
    end

    test "an older 440 is not asked for the averages it does not have" do
      %{sim: sim, poller: poller} = watched!()
      Simulator.name(sim, 1, :software, "M3X2G05")
      Simulator.faults(sim, refused_reads: %{{1, 195} => 2})
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample = sample!(ref)
      assert sample.values["voltage_line_average"] == nil
      assert Decimal.equal?(sample.values["voltage_average"], 240)
    end

    test "a setup register the meter refuses has no value, and the rest are shown" do
      %{sim: sim, poller: poller} = watched!()
      Simulator.faults(sim, refused_reads: %{{1, 43} => 2})
      assert {:ok, ref} = Poller.watch(poller, 1, self())

      assert %Sample{setup: %{"primary_current" => nil, "secondary_current" => %Decimal{}}} =
               sample!(ref)
    end

    test "records nothing, and leaves the latency counts, which are sent, as they were" do
      %{sup: sup, poller: poller} = watched!()
      :ok = Pollers.record_latency(sup, 1_000)
      assert_receive {:latency, before}

      assert {:ok, ref} = Poller.watch(poller, 1, self())
      for _ <- 1..5, do: sample!(ref)

      :ok = Pollers.record_latency(sup, 1_000)
      assert_receive {:latency, ^before}
      refute_received {:recorded, _}
      refute_received {:firmware, _}
      refute_received {:meter_clock, _}
    end

    test "another meter in the unit's place is not shown: the watch ends" do
      %{sim: sim, poller: poller} = watched!()
      Simulator.identify(sim, 1, :product_code, "OTHER")
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      assert {:refused, "product code" <> _} = ended!(ref)
      refute_receive {:alavi_watch, ^ref, _}, 200
    end

    test "powers in another unit than the map's are not shown: the watch ends" do
      %{sim: sim, poller: poller} = watched!()
      Simulator.live(sim, 1, "power_unit", 2)
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      assert {:ended, {:refused, "power unit code 2" <> _}} = next!(ref)
    end

    test "a meter that stops answering is missed, once a try, and opened again when it answers" do
      %{sim: sim, poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      Simulator.faults(sim, silent_units: [1])
      assert {:missed, :timeout, %DateTime{}} = missed!(ref)

      # It could be another meter by the time it answers.
      Simulator.identify(sim, 1, :serial, "SIM-9")
      Simulator.clear_faults(sim)
      assert %Sample{serial: "SIM-9"} = sample!(ref)
    end

    test "a read the gateway answers with 0B is sent again at once, and is no miss" do
      %{sim: sim, poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      Simulator.faults(sim, gateway_misses: %{first_block() => 1})
      for _ <- 1..5, do: assert({:sample, _} = next!(ref))
    end

    test "after a lone 0B miss the meter is not opened again; after three in a row it is" do
      %{sim: sim, poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      # Shown only once the meter is opened again.
      Simulator.identify(sim, 1, :serial, "SIM-9")

      # Each miss is two requests.
      Simulator.faults(sim, gateway_misses: %{first_block() => 2})
      assert {:missed, {:exception, 0x0B}, _at} = missed!(ref)
      assert {:sample, %Sample{serial: "SIM-1"}} = next!(ref)

      Simulator.faults(sim, gateway_misses: %{first_block() => 6})
      assert {:missed, {:exception, 0x0B}, _at} = missed!(ref)
      for _ <- 1..2, do: assert({:missed, {:exception, 0x0B}, _at} = next!(ref))
      assert {:sample, %Sample{serial: "SIM-9"}} = next!(ref)
    end

    for {whose, byte} <- [{"a byte of its own", 7}, {"the unit asked", 1}] do
      test "a two-byte 0B under #{whose} is sent again at once, live and in opening, and is no miss" do
        %{sim: sim, poller: poller} = watched!()
        Simulator.faults(sim, two_byte_misses: %{{1, 43} => {1, unquote(byte)}})
        assert {:ok, ref} = Poller.watch(poller, 1, self())
        assert {:sample, _} = next!(ref)

        Simulator.faults(sim, two_byte_misses: %{first_block() => {1, unquote(byte)}})
        for _ <- 1..5, do: assert({:sample, _} = next!(ref))
      end

      test "a two-byte 0B under #{whose} that persists is a 0B miss, and three in a row open the meter again" do
        %{sim: sim, poller: poller} = watched!()
        assert {:ok, ref} = Poller.watch(poller, 1, self())
        sample!(ref)
        # Shown only once the meter is opened again.
        Simulator.identify(sim, 1, :serial, "SIM-9")

        # Each miss is two requests.
        Simulator.faults(sim, two_byte_misses: %{first_block() => {4, unquote(byte)}})
        assert {:missed, {:exception, 0x0B}, _at} = missed!(ref)
        assert {:missed, {:exception, 0x0B}, _at} = next!(ref)
        assert {:sample, %Sample{serial: "SIM-1"}} = next!(ref)

        Simulator.faults(sim, two_byte_misses: %{first_block() => {6, unquote(byte)}})
        assert {:missed, {:exception, 0x0B}, _at} = missed!(ref)
        for _ <- 1..2, do: assert({:missed, {:exception, 0x0B}, _at} = next!(ref))
        assert {:sample, %Sample{serial: "SIM-9"}} = next!(ref)
      end
    end

    for {byte, reason} <- [{7, :unexpected_response}, {1, :malformed_response}] do
      test "a poll between a watch's reads still records a two-byte 0B under #{byte} as #{reason}, retried" do
        %{sim: sim, poller: poller} = watched!(endpoint: %{"interval_ms" => 1_000})
        assert {:ok, ref} = Poller.watch(poller, 1, self())
        sample!(ref)
        Simulator.faults(sim, two_byte_replies: %{1 => unquote(byte)})
        assert {:missed, {:exception, 0x0B}, _at} = missed!(ref)

        assert %MissedRead{unit_id: 1, reason: unquote(reason), attempts: 3} = first_missed!()
      end
    end

    test "a request is made once: a busy meter is missed without waiting out the retries" do
      %{sim: sim, poller: poller} = watched!(endpoint: %{"busy_backoff_ms" => 5_000})
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      Simulator.faults(sim, busy: true)
      assert {:missed, {:exception, 6}, _at} = missed!(ref)
    end

    test "an endpoint gone offline is missed, and the poller still answers between tries" do
      %{sim: sim, poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      Simulator.offline(sim)
      assert {:missed, _why, _at} = missed!(ref)
      Simulator.online(sim)
      assert %Sample{} = sample!(ref)
      assert is_map(Poller.serials(poller))
    end

    test "rounds go on at their slots" do
      %{poller: poller} = watched!(endpoint: %{"interval_ms" => 1_000})
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      for unit <- [1, 3, 1, 3], do: assert([%Reading{unit_id: ^unit} | _] = recorded!())
      sample!(ref)
    end

    test "ends when it is not kept, and goes on while it is" do
      %{poller: poller} = watched!(limits: %{keep_ms: 400})
      assert {:ok, ref} = Poller.watch(poller, 1, self())

      for _ <- 1..8 do
        Process.sleep(100)
        :ok = Poller.keep_watch(poller, ref)
      end

      refute_received {:alavi_watch, ^ref, {:ended, _}}
      assert ended!(ref) == :not_kept
      :ok = Poller.keep_watch(poller, ref)
      refute_receive {:alavi_watch, ^ref, _}, 200
    end

    test "ends at its limit, however often it is kept" do
      %{poller: poller} = watched!(limits: %{limit_ms: 300})
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      for _ <- 1..4, do: Poller.keep_watch(poller, ref)
      assert ended!(ref) == :limit
    end

    test "ends when stopped, and only by its own reference" do
      %{poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      :ok = Poller.unwatch(poller, make_ref())
      sample!(ref)
      :ok = Poller.unwatch(poller, ref)
      assert ended!(ref) == :stopped
      refute_receive {:alavi_watch, ^ref, _}, 200
    end

    test "ends when the poller is retired, which then stops" do
      %{poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      sample!(ref)
      monitor = Process.monitor(poller)
      :ok = Poller.retire(poller, :stopping)
      assert ended!(ref) == :retiring
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}, 2_000
    end

    test "an endpoint has one at a time, and another once it is over" do
      %{poller: poller} = watched!()
      assert {:ok, ref} = Poller.watch(poller, 1, self())
      assert Poller.watch(poller, 3, self()) == {:error, {:watching, 1}}
      :ok = Poller.unwatch(poller, ref)
      assert {:ok, other} = Poller.watch(poller, 3, self())
      assert %Sample{serial: "SIM-3"} = sample!(other)
    end
  end

  describe "Pollers.watch/4" do
    test "reaches the poller of the endpoint named, to keep and stop it too" do
      %{sup: sup, port: port} = watched!()
      assert {:ok, ref} = Pollers.watch(sup, {@host, port}, 3, self())
      assert %Sample{serial: "SIM-3"} = sample!(ref)
      assert Pollers.keep_watch(sup, {@host, port}, ref) == :ok
      assert Pollers.unwatch(sup, {@host, port}, ref) == :ok
      assert ended!(ref) == :stopped

      assert Pollers.watch(sup, {@host, port}, 7, self()) == {:error, {:unknown_units, [7]}}
      assert Pollers.watch(sup, {"10.9.9.9", port}, 1, self()) == {:error, :unknown_endpoint}
    end
  end

  describe "over/2" do
    test "from the last time it was kept, or from its start, whichever limit comes first" do
      watch = new(%{every_ms: 1_000, keep_ms: 5_000, limit_ms: 20_000})
      assert Watch.over(watch, 4_999) == nil
      assert Watch.over(watch, 5_000) == :not_kept
      kept = Watch.keep(watch, 17_000)
      assert Watch.over(kept, 19_999) == nil
      assert Watch.over(kept, 20_000) == :limit
    end
  end

  describe "due/4" do
    test "at once after opening, a period from a sample's start, a period from a miss's end" do
      watch = new(%{every_ms: 1_000, keep_ms: 5_000, limit_ms: 20_000})
      assert Watch.due(watch, nil, 100, 300) == 300
      assert Watch.due(watch, {:sample, nil}, 100, 300) == 1_100
      assert Watch.due(watch, {:sample, nil}, 100, 1_500) == 1_500
      assert Watch.due(watch, {:missed, :timeout, nil}, 100, 1_500) == 2_500
    end
  end

  defp first_block do
    {:ok, live} = Maps.fetch("elite_440")
    [%{address: address} | _] = Live.blocks(live, nil)
    {1, address}
  end

  # Past the rounds read before the fault was set.
  defp first_missed! do
    case recorded!() do
      [%MissedRead{} = missed | _] -> missed
      [%Reading{} | _] -> first_missed!()
    end
  end

  defp missed!(ref) do
    case next!(ref) do
      {:missed, _, _} = missed -> missed
      {:sample, _} -> missed!(ref)
    end
  end

  defp new(limits) do
    [%{meters: [meter]}] = config!([endpoint(502, "tcp", [meter(1, "elite_440")])]).endpoints
    {:ok, live} = Maps.fetch("elite_440")
    Watch.new(self(), meter, live, limits, 0)
  end
end
