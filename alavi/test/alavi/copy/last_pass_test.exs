defmodule Alavi.Copy.LastPassTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase
  import ExUnit.CaptureLog

  alias Alavi.Copy.LastPass

  @moduletag :tmp_dir

  @endpoint %{host: "127.0.0.1", port: 5020}
  @file_name "127.0.0.1_5020.pass"
  @at ~N[2026-11-16 02:10:00.250]
  @later ~N[2026-11-16 02:30:00.000]

  defp meters(units) do
    [endpoint] = config!([endpoint(5020, "tcp", units)]).endpoints
    endpoint.meters
  end

  defp two, do: meters([meter(1, "elite_440"), meter(3, "elite_500")])

  defp ended_at(dir, meters, now \\ @later), do: LastPass.ended_at(dir, @endpoint, meters, now)

  describe "ended_at/4" do
    test "none kept; then when the last pass ended, of the same meters in any order", %{
      tmp_dir: dir
    } do
      dir = Path.join(dir, "copied")
      assert ended_at(dir, two()) == nil
      assert LastPass.save(dir, @endpoint, two(), @at) == :ok
      assert File.ls!(dir) == [@file_name]
      assert ended_at(dir, two()) == @at
      assert ended_at(dir, Enum.reverse(two())) == @at
      assert ended_at(dir, two(), @at) == @at

      assert LastPass.save(dir, @endpoint, two(), @later) == :ok
      assert ended_at(dir, two()) == @later
    end

    test "not for a unit added, dropped or given another profile or version", %{tmp_dir: dir} do
      [first, second] = two()
      :ok = LastPass.save(dir, @endpoint, two(), @at)
      newer = %{first | profile: %{first.profile | version: first.profile.version + 1}}

      assert ended_at(dir, two() ++ meters([meter(2, "elite_440")])) == nil
      assert ended_at(dir, [first]) == nil
      assert ended_at(dir, [newer, second]) == nil
      assert ended_at(dir, meters([meter(1, "elite_440"), meter(3, "elite_440")])) == nil
    end

    test "not one later than now, as after a clock set back", %{tmp_dir: dir} do
      :ok = LastPass.save(dir, @endpoint, two(), @later)
      assert ended_at(dir, two(), @at) == nil
    end

    test "a file that does not read whole, or names another endpoint, is logged and ignored",
         %{tmp_dir: dir} do
      path = Path.join(dir, @file_name)
      :ok = LastPass.save(dir, @endpoint, two(), @at)
      whole = File.read!(path)

      for {text, why} <- [
            {"nope", "not JSON"},
            {"{}", "not an alavi-copy-pass.v1 record"},
            {String.replace(whole, "2026-11-16", "2026-13-16"), "is not a local time"},
            {String.replace(whole, "ended_at_local", "ended_at"), "no ended_at_local time"},
            {String.replace(whole, "5020", "5021"), "names endpoint"}
          ] do
        File.write!(path, text)
        log = capture_log(fn -> assert ended_at(dir, two()) == nil end)
        assert log =~ @file_name
        assert log =~ why
      end
    end

    test "a host a file name may not hold is kept under a safe name", %{tmp_dir: dir} do
      endpoint = %{host: "fe80::1", port: 502}
      :ok = LastPass.save(dir, endpoint, two(), @at)
      assert File.ls!(dir) == ["fe80__1_502.pass"]
      assert LastPass.ended_at(dir, endpoint, two(), @later) == @at
    end
  end
end
