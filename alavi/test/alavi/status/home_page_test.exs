defmodule Alavi.Status.HomePageTest do
  use ExUnit.Case, async: true

  alias Alavi.{ClockCheckFixture, StatusFixture}
  alias Alavi.Status.{HomePage, Snapshot}

  @now ~U[2026-11-14 10:00:07.123Z]
  # At 1,500 meters on 300 endpoints: a link to each endpoint, and 50 meters found.
  @budget 64 * 1024

  defp home(snapshot, query \\ nil), do: HomePage.render(snapshot, query, @now)

  defp section(html, heading) do
    [_before, rest] = String.split(html, "<h2>#{heading}</h2>", parts: 2)
    rest |> String.split("<h2>", parts: 2) |> hd()
  end

  defp strip(snapshot), do: snapshot |> home() |> section("Collector")

  describe "render/3" do
    test "stays within its budget at 1,500 meters, all of them down and found" do
      snapshot = StatusFixture.snapshot(1_500, 5, down: Enum.to_list(1..300))
      html = home(snapshot, "sim")
      assert byte_size(html) <= @budget
      assert html =~ "The first 50 of 1500."
      assert length(Regex.scan(~r|href="/endpoint/\d+/meter/|, html)) == 50
    end

    test "says when it was loaded, and does not reload under a search being typed" do
      html = home(StatusFixture.snapshot(5))
      assert html =~ "As of 2026-11-14T10:00:07Z (UTC), when this page was loaded"
      refute html =~ "http-equiv"
      refute html =~ "Meters found"
    end

    test "lists the meters found, each linked to its page, with its last round" do
      snapshot = StatusFixture.snapshot(25, 5, missing: [{2, 3}])
      found = snapshot |> home("SIM-8") |> section("Meters found")

      assert found =~ ~s|<a href="/endpoint/2/meter/3">SIM-8 |
      assert found =~ ~s|<a href="/endpoint/2">#{StatusFixture.host(2)}:502</a></td><td>3</td>|
      assert found =~ ~s|<td><span class="bad">missed</span></td>|
      assert snapshot |> home("no-such") |> section("Meters found") =~ "No meter"
    end

    test "the strip of a collector that is well has nothing marked" do
      snapshot =
        25 |> StatusFixture.snapshot() |> Snapshot.clock_check(ClockCheckFixture.answered())

      strip = strip(put_in(snapshot.clock.source, "ntp"))

      assert strip =~ ~s|<span class="ok">OK</span> at 2026-11-14T10:00:00Z|
      assert strip =~ "<td>3 batches waiting</td>"
      assert strip =~ "<td>ntp, off by 4199 ms</td>"
      assert strip =~ "<td>5 of 5 OK</td><td>25 of 25 OK</td>"
      refute strip =~ "bad"
    end

    test "the strip marks what is wrong, each in its own cell" do
      backlog = %{
        events: 0,
        bytes: 0,
        batches: 7,
        oldest: nil,
        max_bytes: 100,
        refused: 2,
        discarded_files: 0,
        quarantined: 1
      }

      refused = %{digest: "a", refused: %{digest: "b", reason: "no"}}

      strip =
        25
        |> StatusFixture.snapshot(5, down: [2], missing: [{4, 3}])
        |> Snapshot.uplink({:not_sent, "batch-2", "timeout"}, 60_000, @now)
        |> Snapshot.backlog(backlog, @now)
        |> Snapshot.clock_check(ClockCheckFixture.failed(:timeout))
        |> Snapshot.config(refused)
        |> strip()

      assert strip =~ ~s|<td><span class="bad">not_sent</span> at |

      assert strip =~
               ~s|7 batches waiting, <span class="bad">3 refused, discarded or quarantined</span>|

      assert strip =~
               ~s|<span class="bad">unsynced</span>, check: <span class="bad">timeout</span>|

      assert strip =~ ~s|<span class="bad">new one refused</span>|
      assert strip =~ ~s|<td><span class="bad">2 not OK</span>, 3 of 5 OK</td>|
      assert strip =~ ~s|<td><span class="bad">6 not OK</span>, 19 of 25 OK</td>|
    end

    test "a buffer that did not answer is marked, not shown as empty" do
      assert 5 |> StatusFixture.snapshot() |> Snapshot.backlog(:unavailable, @now) |> strip() =~
               ~s|<span class="bad">did not answer</span>|
    end

    test "links every endpoint, those not OK marked" do
      snapshot = StatusFixture.snapshot(25, 5, down: [2], missing: [{4, 3}])
      endpoints = snapshot |> home() |> section("Endpoints")

      for n <- 1..5, do: assert(endpoints =~ ~s|<a href="/endpoint/#{n}">|)
      assert endpoints =~ ~s|#{StatusFixture.host(2)}:502</a> <span class="bad">down</span>|
      assert endpoints =~ ~s|#{StatusFixture.host(4)}:502</a> <span class="bad">not all OK</span>|
      assert length(Regex.scan(~r/class="bad"/, endpoints)) == 2
    end
  end
end
