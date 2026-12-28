defmodule Alavi.Live.ViewerTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase

  alias Alavi.Live.{Sample, Viewer}
  alias Alavi.Pollers
  alias Simulator.Meter

  @moduletag :capture_log

  defp start!(limits \\ %{}) do
    {sim, port} = start_chain!(:tcp, [Meter.new(1, Simulator.Profile.load!("elite_440"))])
    limits = Map.merge(%{every_ms: 50, keep_ms: 60_000, limit_ms: 60_000}, limits)

    pollers =
      start_supervised!(
        {Pollers,
         config: config!([endpoint(port, "tcp", [meter(1, "elite_440")])]),
         sink: {Alavi.TestSink, self()},
         clock: &DateTime.utc_now/0,
         raw_log: raw_log(),
         status: no_status(),
         selectors_dir: selectors_dir!(),
         watch: limits}
      )

    viewer = :"viewer_#{System.unique_integer([:positive])}"
    start_supervised!({Viewer, name: viewer})
    %{sim: sim, pollers: pollers, viewer: viewer, endpoint: {"127.0.0.1", port}}
  end

  defp watch!(c) do
    assert {:ok, id} = Viewer.watch(c.viewer, c.pollers, c.endpoint, {1, "elite_440"})
    id
  end

  defp event(c, id) do
    {:ok, look} = Viewer.look(c.viewer, c.pollers, id)
    look.event
  end

  describe "watch/4" do
    test "is refused as the pollers refuse it" do
      c = start!()
      watch!(c)
      again = Viewer.watch(c.viewer, c.pollers, c.endpoint, {1, "elite_440"})
      assert again == {:error, {:watching, 1}}
      elsewhere = Viewer.watch(c.viewer, c.pollers, {"127.0.0.1", 1}, {1, "elite_440"})
      assert elsewhere == {:error, :unknown_endpoint}
    end

    test "without pollers, or a viewer to hold it, does not start" do
      c = start!()
      gone = Viewer.watch(c.viewer, :no_pollers, c.endpoint, {1, "elite_440"})
      assert gone == {:error, :not_running}
      unheld = Viewer.watch(:no_viewer, c.pollers, c.endpoint, {1, "elite_440"})
      assert unheld == {:error, :not_running}
      watch!(c)
    end
  end

  describe "look/3" do
    test "gives the last event and the last sample, each with its age, and :error for a watch not known" do
      c = start!()
      Simulator.live(c.sim, 1, "voltage_l1", Decimal.new("231.5"))
      id = watch!(c)
      :ok = eventually!(fn -> match?({:sample, _}, event(c, id)) end)
      {:ok, look} = Viewer.look(c.viewer, c.pollers, id)
      assert %{profile: "elite_440", event: {:sample, %Sample{} = sample}, age_ms: age} = look
      assert look.sample == {sample, age}
      assert sample.values["voltage_l1"] == Decimal.new("231.5")
      assert age in 0..2_000

      Simulator.faults(c.sim, silent_units: [1])
      :ok = eventually!(fn -> match?({:missed, :timeout, _}, event(c, id)) end)
      {:ok, missed} = Viewer.look(c.viewer, c.pollers, id)
      assert {%Sample{serial: "SIM-1"}, since} = missed.sample
      assert since > missed.age_ms
      assert Viewer.look(c.viewer, c.pollers, "unknown") == :error
    end

    test "keeps the watch going, which ends once nobody looks" do
      c = start!(%{keep_ms: 400})
      id = watch!(c)

      for _ <- 1..8 do
        Process.sleep(100)
        refute match?({:ended, _}, event(c, id))
      end

      Process.sleep(700)
      assert event(c, id) == {:ended, :not_kept}
    end

    test "a poller that crashes ends the watch" do
      c = start!()
      id = watch!(c)
      {:ok, poller} = Pollers.poller(c.pollers, c.endpoint)
      Process.exit(poller, :kill)
      :ok = eventually!(fn -> event(c, id) == {:ended, :poller_down} end)
    end

    test "a poller that retires ends it for that reason, not as a crash" do
      c = start!()
      id = watch!(c)
      {:ok, poller} = Pollers.poller(c.pollers, c.endpoint)
      monitor = Process.monitor(poller)
      Alavi.Poller.retire(poller, :stopping)
      assert_receive {:DOWN, ^monitor, _, _, _}, 2_000
      assert event(c, id) == {:ended, :retiring}
    end
  end

  describe "stop/3" do
    test "ends the watch, and leaves the line to the next" do
      c = start!()
      id = watch!(c)
      assert Viewer.stop(c.viewer, c.pollers, id) == :ok
      :ok = eventually!(fn -> event(c, id) == {:ended, :stopped} end)
      assert Viewer.stop(c.viewer, c.pollers, id) == :ok
      assert Viewer.stop(c.viewer, c.pollers, "unknown") == :error
      refute watch!(c) == id
    end
  end
end
