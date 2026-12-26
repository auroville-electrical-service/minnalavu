defmodule Mix.Tasks.Alavi.ClockWriteTest do
  use ExUnit.Case, async: true

  alias Alavi.ClockTrial
  alias Mix.Tasks.Alavi.ClockWrite

  @moduletag :tmp_dir

  defp args(ctx, changes \\ []) do
    base = [
      host: "192.0.2.10",
      port: "502",
      framing: "tcp",
      unit: "1",
      model: "elite_500",
      kind: "set",
      to: "ntp",
      zone: "+05:30",
      ntp: "pool.ntp.org",
      out: Path.join(ctx.tmp_dir, "new")
    ]

    base
    |> Keyword.merge(changes)
    |> Enum.reject(fn {_k, v} -> v == nil end)
    |> Enum.flat_map(fn {k, v} -> ["--#{k}", v] end)
  end

  test "every switch parses into the trial", ctx do
    assert {:ok, %ClockTrial{} = t} =
             ClockWrite.parse(args(ctx) ++ ["--plus", "-3600", "--ntp", "time.example"])

    assert {t.host, t.port, t.framing, t.unit_id} == {"192.0.2.10", 502, :tcp, 1}
    assert {t.profile.name, t.kind, t.base, t.plus_s} == {"elite_500", :set, :ntp, -3600}
    assert t.zone_offset_s == 19_800
    assert t.ntp_servers == ["pool.ntp.org", "time.example"]
    assert t.ntp_port == 123
  end

  test "--kind small_set is a small set", ctx do
    assert {:ok, %ClockTrial{kind: :small_set}} = ClockWrite.parse(args(ctx, kind: "small_set"))
  end

  test "--plus may be left out, and is then no step", ctx do
    assert {:ok, %ClockTrial{plus_s: 0}} = ClockWrite.parse(args(ctx))
  end

  test "each missing or unknown value is refused, naming the switch", ctx do
    assert {:error, "missing --zone"} = ClockWrite.parse(args(ctx, zone: nil))
    assert {:error, "--zone" <> _} = ClockWrite.parse(args(ctx, zone: "+5:30"))
    assert {:error, "--kind" <> _} = ClockWrite.parse(args(ctx, kind: "step"))
    assert {:error, "--to" <> _} = ClockWrite.parse(args(ctx, to: "utc"))
    assert {:error, "--framing" <> _} = ClockWrite.parse(args(ctx, framing: "rtu"))
    assert {:error, "--model" <> _} = ClockWrite.parse(args(ctx, model: "elite_443"))
    assert {:error, "--unit" <> _} = ClockWrite.parse(args(ctx, unit: "0"))
    assert {:error, "not understood" <> _} = ClockWrite.parse(args(ctx) ++ ["--force"])
  end

  test "an --out that exists is refused", ctx do
    assert {:error, _} = ClockWrite.parse(args(ctx, out: ctx.tmp_dir))
  end
end
