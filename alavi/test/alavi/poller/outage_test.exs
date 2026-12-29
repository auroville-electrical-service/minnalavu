defmodule Alavi.Poller.OutageTest do
  use ExUnit.Case, async: true

  alias Alavi.Poller.Outage

  @timeout {:socket, :timeout}
  @refused {:socket, :econnrefused}
  @minute 60_000
  @hour 60 * @minute
  @day 24 * @hour

  # A monotonic clock may start anywhere, below 0 too; the wall clock beside it.
  @start -5_000_000
  defp at(ms),
    do: %{
      monotonic: @start + ms,
      utc: DateTime.add(~U[2026-11-01 06:30:15.250Z], ms, :millisecond)
    }

  # The lines of a connect failing for each `{ms, reason}`, and the outage after.
  defp failing(tries, restore_owed \\ false) do
    Enum.flat_map_reduce(tries, Outage.new("10.0.0.21:502"), fn {ms, reason}, outage ->
      Outage.failed(outage, reason, restore_owed, at(ms))
    end)
  end

  describe "failed/4" do
    test "the first failure is logged with its reason, and none after it within a day" do
      tries = [{0, @timeout}, {@hour, @refused}, {@day - 1, @timeout}]

      assert {["alavi: cannot connect to 10.0.0.21:502: {:socket, :timeout}"], outage} =
               failing(tries)

      assert Outage.down?(outage)
    end

    test "while it stays down, a line a day says since when, and its tries by reason, most first" do
      tries = [{0, @refused}] ++ for(h <- 1..49, do: {h * @hour, @timeout})
      assert {[_first, day_1, day_2], _outage} = failing(tries)

      assert day_1 ==
               "alavi: still cannot connect to 10.0.0.21:502, down since 2026-11-01T06:30:15Z, " <>
                 "failed tries: 24 {:socket, :timeout}, 1 {:socket, :econnrefused}"

      assert day_2 =~ "down since 2026-11-01T06:30:15Z, failed tries: 48 {:socket, :timeout}, 1 "
    end

    test "a wall clock set meanwhile brings no line and moves no time" do
      {[_first], outage} = failing([{0, @timeout}])
      ahead = %{at(@hour) | utc: ~U[2027-11-01 00:00:00Z]}
      assert {[], outage} = Outage.failed(outage, @timeout, false, ahead)
      behind = %{at(@day) | utc: ~U[2025-11-01 00:00:00Z]}
      assert {[line], _outage} = Outage.failed(outage, @timeout, false, behind)
      assert line =~ "down since 2026-11-01T06:30:15Z"
    end

    test "a selector restore owed is said in the first line and in each day's" do
      assert {[first, day_1], _outage} = failing([{0, @timeout}, {@day, @timeout}], true)
      assert first =~ ~r/; a selector restore is owed$/
      assert day_1 =~ ~r/; a selector restore is owed$/
    end
  end

  describe "connected/2" do
    test "says how long it was down and its tries by reason; the next failure is a first again" do
      {_lines, outage} = failing([{0, @timeout}, {@minute, @refused}, {2 * @minute, @timeout}])
      assert {[line], outage} = Outage.connected(outage, at(3 * @hour + 12 * @minute).monotonic)

      assert line ==
               "alavi: connected to 10.0.0.21:502 again after 3 h 12 min, " <>
                 "failed tries: 2 {:socket, :timeout}, 1 {:socket, :econnrefused}"

      refute Outage.down?(outage)

      assert {["alavi: cannot connect to " <> _], _} =
               Outage.failed(outage, @timeout, false, at(@day))
    end

    test "on an endpoint not down, says nothing" do
      assert {[], _outage} = Outage.connected(Outage.new("10.0.0.21:502"), @start)
    end

    for {ms, text} <- [
          {59_999, "59 s"},
          {@minute, "1 min"},
          {@hour, "1 h 0 min"},
          {2 * @day + 5 * @hour, "2 d 5 h"}
        ] do
      test "an outage of #{ms} ms is shown as #{text}" do
        {_lines, outage} = failing([{0, @timeout}])
        assert {[line], _outage} = Outage.connected(outage, at(unquote(ms)).monotonic)
        assert line =~ "again after #{unquote(text)}, "
      end
    end
  end
end
