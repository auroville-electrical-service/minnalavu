defmodule Alavi.ClockTrialTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase

  alias Alavi.{ClockTrial, FakeNtp}
  alias Simulator.Meter

  @moduletag :tmp_dir
  @moduletag :capture_log

  # Small stores, so each full copy is quick.
  @stores [histories: 2, snapshots: 2, days: 2]

  defp now_ntp,
    do: fn request -> {:reply, FakeNtp.reply(request, at: System.os_time(:nanosecond))} end

  defp start!(model, unit_id, set \\ & &1) do
    meter =
      unit_id
      |> Meter.new(Simulator.Profile.load!(model))
      |> Meter.stores(@stores)
      |> set.()

    start_chain!(:tcp, [meter])
  end

  defp trial(ctx, port, ntp_port, model, unit_id, fields) do
    struct!(
      ClockTrial,
      Keyword.merge(
        [
          host: "127.0.0.1",
          port: port,
          framing: :tcp,
          unit_id: unit_id,
          profile: Map.fetch!(profiles(), model),
          kind: :adjust,
          base: :meter,
          plus_s: 0,
          zone_offset_s: 0,
          ntp_servers: ["127.0.0.1"],
          ntp_port: ntp_port,
          out_dir: Path.join(ctx.tmp_dir, "trial"),
          timeout_ms: 200,
          retries: 0
        ],
        fields
      )
    )
  end

  defp record(ctx),
    do: ctx.tmp_dir |> Path.join("trial/trial.json") |> File.read!() |> JSON.decode!()

  defp step_s(record),
    do: NaiveDateTime.diff(time(record["after"]), time(record["before"]))

  defp time(iso), do: NaiveDateTime.from_iso8601!(iso)

  test "an adjust on a 440 moves its clock by the step asked, between two whole copies", ctx do
    {_sim, port} = start_440!(400)
    t = trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_440", 1, plus_s: 60)

    assert :ok = ClockTrial.run(t)
    r = record(ctx)
    assert r["result"] == "ok"
    assert r["serial"] == "SIM-1"
    assert %{"outcome" => ":done", "failures" => [], "restore_owed" => false} = r["copy_before"]
    assert %{"outcome" => ":done", "failures" => []} = r["copy_after"]
    assert r["written"]["reply"] == "ok"
    assert step_s(r) in 60..62
    assert [_ | _] = File.ls!(Path.join(ctx.tmp_dir, "trial/buffer"))
  end

  test "a set on a 500 takes its clock to NTP time plus the step, any distance", ctx do
    {_sim, port} = start!("elite_500", 3)

    t =
      trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_500", 3,
        kind: :set,
        base: :ntp,
        plus_s: -3600
      )

    assert :ok = ClockTrial.run(t)
    r = record(ctx)
    assert r["written"]["reply"] == "ok"
    assert step_s(r) in -3601..-3598
    assert abs(r["offset_ms"]) < 1_000
  end

  test "an adjust on a 500 set to IST, sent as UTC, is refused and ends the trial", ctx do
    {_sim, port} = start_500!(400)

    t =
      trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_500", 3,
        plus_s: 60,
        zone_offset_s: 19_800
      )

    assert {:error, "the write failed: {:exception, 3}"} = ClockTrial.run(t)
    r = record(ctx)
    assert r["written"]["reply"] == "{:exception, 3}"
    refute Map.has_key?(r, "copy_after")
  end

  # Each meter's clock is `into_s` seconds past a quarter hour now; the 500 is
  # on IST.
  defp start_440!(into_s), do: start!("elite_440", 1, &Meter.clock(&1, ahead(into_s), 0))

  defp start_500!(into_s) do
    start!(
      "elite_500",
      3,
      &(&1 |> Meter.clock(19_800 + ahead(into_s), 0) |> Meter.zone(19_800))
    )
  end

  defp ahead(into_s), do: Integer.mod(into_s - System.os_time(:second), 900)

  defp small_set(ctx, port, plus_s) do
    trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_500", 3,
      kind: :small_set,
      plus_s: plus_s,
      zone_offset_s: 19_800
    )
  end

  test "a small set on a 500 clear of a quarter hour steps its clock at once", ctx do
    {_sim, port} = start_500!(400)

    assert :ok = ClockTrial.run(small_set(ctx, port, -90))
    r = record(ctx)
    assert {r["kind"], r["written"]["reply"]} == {"small_set", "ok"}
    assert step_s(r) in -91..-88
    refute Map.has_key?(r, "waited_ms")
  end

  test "a small set asked for just after a quarter hour waits until clear of it", ctx do
    {_sim, port} = start_500!(2)

    assert :ok = ClockTrial.run(small_set(ctx, port, 0))
    r = record(ctx)
    assert r["waited_ms"] > 0
    assert r["written"]["reply"] == "ok"
    before = time(r["before"])
    assert rem(before.minute, 15) == 0 and before.second >= 10
  end

  test "an adjust asked for just after a quarter hour waits until clear of it", ctx do
    {_sim, port} = start_440!(2)

    assert :ok = ClockTrial.run(trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_440", 1, []))
    r = record(ctx)
    assert r["waited_ms"] > 0
    assert r["written"]["reply"] == "ok"
    before = time(r["before"])
    assert rem(before.minute, 15) == 0 and before.second >= 10
  end

  test "a small set beyond 120 s is not built, so not sent", ctx do
    {_sim, port} = start_500!(400)

    assert {:error, "no write built: :step_too_large"} =
             ClockTrial.run(small_set(ctx, port, 300))

    refute Map.has_key?(record(ctx), "written")
  end

  test "with no NTP answer nothing is copied or written", ctx do
    {_sim, port} = start!("elite_440", 1)
    t = trial(ctx, port, FakeNtp.start!(fn _ -> :drop end), "elite_440", 1, plus_s: 60)

    assert {:error, "no NTP server answered" <> _} = ClockTrial.run(t)
    r = record(ctx)
    refute Map.has_key?(r, "copy_before")
    refute Map.has_key?(r, "written")
    assert [%{"outcome" => "timeout"}] = r["clock_checks"]
  end

  test "a first copy with a store failing writes nothing", ctx do
    {sim, port} = start!("elite_440", 1)
    # The 440's history count, register 40520.
    Simulator.faults(sim, refused_reads: %{{1, 519} => 4})
    t = trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_440", 1, plus_s: 60)

    assert {:error, "copy_before did not finish whole" <> _} = ClockTrial.run(t)
    r = record(ctx)
    assert [_ | _] = r["copy_before"]["failures"]
    refute Map.has_key?(r, "written")
  end

  test "an adjust beyond 120 s is not built, so not sent", ctx do
    {_sim, port} = start!("elite_440", 1)
    t = trial(ctx, port, FakeNtp.start!(now_ntp()), "elite_440", 1, plus_s: 300)

    assert {:error, "no write built: :step_too_large"} = ClockTrial.run(t)
    r = record(ctx)
    assert r["copy_before"]["outcome"] == ":done"
    refute Map.has_key?(r, "written")
  end
end
