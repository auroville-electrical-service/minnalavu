defmodule Alavi.Status.CollectorPageTest do
  use ExUnit.Case, async: true

  alias Alavi.{ClockCheckFixture, StatusFixture}
  alias Alavi.Status.{CollectorPage, Snapshot}

  # The summary's budget at 1,500 meters, whatever their state; see `render/2`'s tests.
  @budget 64 * 1024

  defp summary(meters, opts \\ []),
    do: meters |> StatusFixture.snapshot(5, opts) |> CollectorPage.render(5)

  defp section(html, heading) do
    [_before, rest] = String.split(html, "<h2>#{heading}</h2>", parts: 2)
    rest |> String.split("<h2>", parts: 2) |> hd()
  end

  describe "render/2" do
    # 1,500 meters on 300 endpoints: 64 KB every 5 s is 13 KB/s on loopback, about a
    # thirtieth of what one page with every endpoint in full weighed; the margin is
    # for raw-bytes lines (50 kept) and longer hosts than the fixture's.
    test "stays within its budget at 1,500 meters, healthy or failing" do
      every = Enum.to_list(1..300)

      for opts <- [[], [down: every], [missing: for(n <- every, u <- 2..5, do: {n, u})]] do
        size = byte_size(summary(1_500, opts))
        assert size <= @budget, "#{size} bytes with #{inspect(Keyword.keys(opts))}"
      end
    end

    test "lists an endpoint down and a meter missed under Not OK, linked to their pages" do
      html = summary(25, down: [2], missing: [{4, 3}])
      not_ok = section(html, "Not OK")

      assert not_ok =~ ~s|<a href="/endpoint/2">#{StatusFixture.host(2)}:502</a></td><td>down|
      assert not_ok =~ "missed (timeout): units 1, 2, 3, 4, 5"
      assert not_ok =~ ~s|<a href="/endpoint/4">#{StatusFixture.host(4)}:502</a>|
      assert not_ok =~ "some units not OK"
      assert not_ok =~ "missed (timeout): unit 3<"
      refute not_ok =~ "/endpoint/1\""
    end

    test "counts endpoints and meters by state" do
      html = summary(25, down: [2], missing: [{4, 3}])
      counts = section(html, "Endpoints and meters")

      assert counts =~
               ~s|<td>5</td><td>3</td><td><span class="bad">1</span></td><td><span class="bad">1</span></td><td>0</td><td>0</td></tr>|

      assert counts =~
               ~s|<td>25</td><td>19</td><td>0</td><td><span class="bad">6</span></td><td>0</td>|
    end

    test "after a retry round of only the silent units, the endpoint is not down, its other meters OK" do
      html =
        5
        |> StatusFixture.snapshot(5, missing: [{1, 3}])
        |> StatusFixture.missed_round(1, %{3 => :timeout})
        |> CollectorPage.render(5)

      assert section(html, "Not OK") =~ "<td>some units not OK</td>"
      assert section(html, "Not OK") =~ "missed (timeout): unit 3<"

      assert section(html, "Endpoints and meters") =~
               ~s|<td>5</td><td>4</td><td>0</td><td><span class="bad">1</span></td><td>0</td>|
    end

    test "an endpoint whose units were each missed in their latest round is down, whichever round that was" do
      html =
        5
        |> StatusFixture.snapshot(5, missing: [{1, 1}, {1, 2}, {1, 3}])
        |> StatusFixture.missed_round(1, %{4 => :timeout, 5 => {:exception, 11}})
        |> CollectorPage.render(5)

      assert section(html, "Not OK") =~ "<td>down</td>"

      assert section(html, "Not OK") =~
               "missed (exception): unit 5; missed (timeout): units 1, 2, 3, 4<"
    end

    test "an endpoint its last round could not connect to is down, though other units read earlier" do
      read = StatusFixture.snapshot(5)

      not_ok =
        &(read
          |> StatusFixture.missed_round(1, &1)
          |> CollectorPage.render(5)
          |> section("Not OK"))

      down = {:unreachable, {:socket, :timeout}}

      assert not_ok.(%{2 => down, 3 => down}) =~ "<td>down</td>"
      assert not_ok.(%{2 => down, 3 => down}) =~ "missed (unreachable): units 2, 3<"
      assert not_ok.(%{2 => down, 3 => :timeout}) =~ "<td>some units not OK</td>"
    end

    test "lists an endpoint with a selector restore owed as faulted, counted as such" do
      at = ~U[2026-11-14 10:00:00Z]
      endpoint = %{host: StatusFixture.host(3), port: 502}

      html =
        25
        |> StatusFixture.snapshot()
        |> Snapshot.selectors(endpoint, {:owed, "{:read, :history, :timeout}", 2}, at)
        |> CollectorPage.render(5)

      assert section(html, "Not OK") =~
               ~s|:502</a></td><td>faulted: selector restore owed</td>|

      assert section(html, "Not OK") =~
               "selector restore owed, 2 attempts: {:read, :history, :timeout}"

      assert section(html, "Endpoints and meters") =~ ~s|<td><span class="bad">1</span></td></tr>|
    end

    test "shows the last clock check: its outcome, and an answer's offset" do
      assert section(summary(5), "Summary") =~ "No check yet"

      answered =
        5 |> StatusFixture.snapshot() |> Snapshot.clock_check(ClockCheckFixture.answered())

      summary = answered |> CollectorPage.render(5) |> section("Summary")
      assert summary =~ ~s|<span class="ok">answered</span>|
      assert summary =~ "pool.ntp.org at 192.0.2.123"
      assert summary =~ "<td>4199</td>"

      failed =
        5
        |> StatusFixture.snapshot()
        |> Snapshot.clock_check(ClockCheckFixture.failed(:timeout))
        |> CollectorPage.render(5)

      assert section(failed, "Summary") =~ ~s|<span class="bad">timeout</span>|
    end

    test "shows the polling config applied by its digest, and a refusal with its reason" do
      assert section(summary(5), "Summary") =~ "this collector does not fetch its config"
      applied = String.duplicate("a", 64)
      refused = String.duplicate("b", 64)

      fine =
        5
        |> StatusFixture.snapshot()
        |> Snapshot.config(%{digest: applied, refused: nil})
        |> CollectorPage.render(5)
        |> section("Summary")

      assert fine =~ applied
      assert fine =~ ~s|<span class="ok">none</span>|

      report = %{digest: applied, refused: %{digest: refused, reason: "serial <too> long"}}

      refusing =
        5
        |> StatusFixture.snapshot()
        |> Snapshot.config(report)
        |> CollectorPage.render(5)
        |> section("Summary")

      assert refusing =~ ~s|<span class="bad">#{refused}</span>|
      assert refusing =~ "serial &lt;too&gt; long"
    end

    test "says so when nothing is wrong" do
      assert section(summary(10), "Not OK") =~ "Every endpoint polled so far read every meter"
    end

    test "marks batches refused, discarded or quarantined" do
      backlog = %{
        events: 0,
        bytes: 0,
        batches: 0,
        oldest: nil,
        max_bytes: 100,
        refused: 2,
        discarded_files: 0,
        quarantined: 1
      }

      html = 5 |> StatusFixture.snapshot() |> Snapshot.backlog(backlog, ~U[2026-11-14 10:00:00Z])
      html = CollectorPage.render(html, 5)

      assert html =~ ~s|<th>quarantined</th><td><span class="bad">1</span>|
      assert html =~ ~s|<th>refused</th><td><span class="bad">2</span>|
      assert html =~ ~s|<th>discarded_files</th><td>0</td>|
    end
  end
end
