defmodule Alavi.Status.EndpointPageTest do
  use ExUnit.Case, async: true

  alias Alavi.Status.{EndpointPage, Snapshot}
  alias Alavi.StatusFixture

  defp section(html, heading) do
    [_before, rest] = String.split(html, "<h2>#{heading}</h2>", parts: 2)
    rest |> String.split("<h2>", parts: 2) |> hd()
  end

  describe "render/3" do
    test "shows the endpoint's selectors: never written, restore owed, restored, refused" do
      snapshot = StatusFixture.snapshot(1, 5)
      endpoint = %{host: StatusFixture.host(1), port: 502}
      at = ~U[2026-11-14 10:00:00Z]

      shown =
        &(EndpointPage.render(Snapshot.selectors(snapshot, endpoint, &1, at), 1, 5) |> elem(1))

      {:ok, html} = EndpointPage.render(snapshot, 1, 5)
      assert html =~ ~s|<th>Selectors</th><td><span class="note">never written</span>|
      assert shown.({:owed, "found at start", 0}) =~ ~s|<span class="bad">restore owed</span>|
      assert shown.({:owed, "found at start", 0}) =~ "faulted: selector restore owed"
      assert shown.(:restored) =~ ~s|<th>Selectors</th><td><span class="ok">restored</span>|

      assert shown.({:refused, "{:moved, :history, 3, 0}"}) =~
               "session refused</span> at 2026-11-14T10:00:00Z, nothing written: {:moved, :history, 3, 0}"
    end

    test "shows the endpoint's copies: off, where a copy has got to, how it ended, its last error" do
      snapshot = StatusFixture.snapshot(1, 5)
      endpoint = %{host: StatusFixture.host(1), port: 502}
      at = ~U[2026-11-14 10:00:00Z]
      waiting = &%{&1 | copy: %{&1.copy | enabled: true, state: "waiting"}}
      on = %{snapshot | endpoints: Enum.map(snapshot.endpoints, waiting)}
      shown = &(EndpointPage.render(Snapshot.copy(on, endpoint, &1, at), 1, 5) |> elem(1))

      {:ok, html} = EndpointPage.render(snapshot, 1, 5)
      assert html =~ ~s|<th>Copies</th><td><span class="note">off</span>|
      assert html =~ ~s|<th>Last copy error</th><td><span class="note">none</span>|

      assert shown.({:at, 2, :load_survey, :copying, 4, 49}) =~
               ~s|<span class="ok">copying</span> unit 2 load_survey, entry 4 of 49 (window 02:00–03:00 collector time)|

      assert shown.({:at, 2, :history, :scanning, 1, 6}) =~ "slot 1 of 6"
      assert shown.({:finished, :done}) =~ "done for tonight</span> at 2026-11-14T10:00:00Z"
      assert shown.({:finished, :window}) =~ "the window closed</span>"

      assert shown.({:finished, :fault}) =~
               ~s|<span class="bad">cut short</span> at 2026-11-14T10:00:00Z|

      assert shown.({:finished, :retiring}) =~ "the poller retiring</span>"

      assert shown.({:finished, :unreachable}) =~
               ~s|<span class="bad">a meter not reached</span> at 2026-11-14T10:00:00Z; tried again|

      assert shown.({:not_finite, 3}) =~
               ~s|waiting for the window (window 02:00–03:00 collector time); <span class="warn">3</span> not finite, not sent|

      assert shown.({:error, 2, "{:history, :timeout}"}) =~
               "unit 2</span> at 2026-11-14T10:00:00Z: {:history, :timeout}"
    end

    test "shows the endpoint's rounds, failures and meters, each linked to its page" do
      snapshot = StatusFixture.snapshot(10, 5, missing: [{1, 2}])
      {:ok, html} = EndpointPage.render(snapshot, 1, 5)

      assert html =~ ~s|<meta http-equiv="refresh" content="5">|
      assert html =~ "<h1>alavi endpoint #{StatusFixture.host(1)}:502</h1>"
      assert html =~ "<th>Framing</th><td>tcp</td>"
      assert html =~ "<th>Polled by another system</th><td>false</td>"

      rounds = section(html, "Last rounds")
      assert length(Regex.scan(~r/<tr><td>2026-11-14T/, rounds)) == 10

      assert rounds =~
               ~s|<span class="ok">unit 1 ok</span> <span class="bad">unit 2 missed (timeout)</span>|

      failures = section(html, "Recent failures")
      assert length(Regex.scan(~r/<tr><td>2026/, failures)) == 20

      assert failures =~
               ~s|<td>2</td><td><span class="note">none</span></td><td>active_energy_import</td><td><span class="bad">timeout</span></td>|

      meters = section(html, "Meters")

      assert meters =~
               ~s|<tr><td><a href="/endpoint/1/meter/1">1</a></td><td>SIM-1</td><td>elite_440</td>| <>
                 "<td>OK</td><td>2026-11-14T10:00:00Z</td>"

      assert meters =~
               ~s|<a href="/endpoint/1/meter/2">2</a></td><td>SIM-2 <span class="note">(not read yet)</span></td>| <>
                 ~s|<td>elite_500</td><td><span class="bad">missed</span></td><td><span class="note">never</span></td>|

      assert meters =~ ~s|<td><span class="bad">40</span></td></tr>|
    end

    test "shows each meter's next due time, and a retry after a miss" do
      endpoint = %{host: StatusFixture.host(1), port: 502}

      by_unit = %{
        1 => %{next_due_at: "2026-11-14T16:00:00+05:30", retrying: false},
        2 => %{next_due_at: "2026-11-14T15:59:30+05:30", retrying: true}
      }

      snapshot = 10 |> StatusFixture.snapshot(5) |> Snapshot.schedule(endpoint, by_unit)
      {:ok, html} = EndpointPage.render(snapshot, 1, 5)
      meters = section(html, "Meters")

      assert meters =~ "<td>2026-11-14T16:00:00+05:30</td>"

      assert meters =~
               ~s|<td>2026-11-14T15:59:30+05:30 <span class="warn">retry after a miss</span></td>|

      assert meters =~ ~s|<td><span class="note">not known yet</span></td>|
    end

    test "shows each meter's request latency, a meter not asked yet left out" do
      summary = %{since: ~D[2026-11-08], answered: 1_440, retries: 2, timeouts: 3}
      endpoint = %{host: StatusFixture.host(1), port: 502}
      by_unit = %{1 => Map.merge(summary, %{p50: 40, p90: 50, p99: 80, max: 75}), 2 => nil}

      by_unit =
        Map.put(
          by_unit,
          3,
          %{summary | answered: 0, retries: 0, timeouts: 0} |> Map.merge(no_figures())
        )

      snapshot = 10 |> StatusFixture.snapshot(5) |> Snapshot.latency(endpoint, by_unit)
      {:ok, html} = EndpointPage.render(snapshot, 1, 5)
      latency = section(html, "Request latency")

      assert latency =~
               "<tr><td>1</td><td>2026-11-08</td><td>1440</td><td>2</td>" <>
                 ~s|<td><span class="warn">3</span></td>| <>
                 "<td>40</td><td>50</td><td>80</td><td>75</td></tr>"

      assert latency =~ "<tr><td>3</td><td>2026-11-08</td><td>0</td><td>0</td><td>0</td>"
      assert latency =~ ~s|<td><span class="note">none</span></td></tr>|
      refute latency =~ "<tr><td>2</td>"

      {:ok, html} = EndpointPage.render(StatusFixture.snapshot(10), 1, 5)
      assert section(html, "Request latency") =~ "No request yet."
    end

    test "is :error for an endpoint the config does not have" do
      snapshot = StatusFixture.snapshot(10)
      assert {:ok, _} = EndpointPage.render(snapshot, 2, 5)
      assert EndpointPage.render(snapshot, 3, 5) == :error
    end
  end

  defp no_figures, do: %{p50: nil, p90: nil, p99: nil, max: nil}
end
