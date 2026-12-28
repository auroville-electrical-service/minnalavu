defmodule Alavi.Status.MeterPageTest do
  use ExUnit.Case, async: true

  alias Alavi.Live.{Maps, Sample}
  alias Alavi.Status.MeterPage
  alias Alavi.StatusFixture

  @hostile "<script>alert(1)</script>"

  defp look(event, age_ms \\ 400, last \\ nil) do
    last = if match?({:sample, _}, event), do: {elem(event, 1), age_ms}, else: last
    MeterPage.look(%{profile: "elite_440", event: event, age_ms: age_ms, sample: last})
  end

  defp sample(serial \\ "SIM-1") do
    {:ok, live} = Maps.fetch("elite_440")

    {:sample,
     %Sample{
       serial: serial,
       product_code: "ELITE440-445",
       setup: %{"wiring" => {3, "LT 3-phase 4-wire"}},
       at: ~U[2026-12-27 06:00:00Z],
       meter_time: nil,
       values: Map.new(live.registers, &{&1.key, Decimal.new("231.5")})
     }}
  end

  describe "render/4" do
    test "names the meter, and carries where to start a watch and the token" do
      {:ok, html} = 25 |> StatusFixture.snapshot() |> MeterPage.render(2, 3, "tok-1")
      assert html =~ "<h1>alavi meter #{StatusFixture.host(2)}:502 unit 3</h1>"
      assert html =~ ~s|data-watch="/endpoint/2/meter/3/watch" data-token="tok-1"|
      assert html =~ "SIM-8"
      assert html =~ ~s|<a href="/endpoint/2">|
    end

    test "shows what the collector last read: names, registers and their sources" do
      snapshot = StatusFixture.snapshot(10, 5, missing: [{1, 2}])
      {:ok, html} = MeterPage.render(snapshot, 1, 1, "tok-1")

      assert html =~ "<th>Product code read</th><td>ELITE440-445</td>"

      assert html =~
               "<th>Firmware read</th><td>SIM-SW / SIM-F1 / SIM-F2 / 0100 at 2026-11-14T10:00:00Z"

      for r <- hd(hd(snapshot.endpoints).meters).registers do
        assert html =~ "<td>#{r.key}</td>"
        assert html =~ "<td>#{r.source}</td>"
      end

      assert html =~
               ~s|<span class="mono">123456.789</span></td><td>kWh</td><td>2026-11-14T10:00:00Z</td>|

      {:ok, missed} = MeterPage.render(snapshot, 1, 2, "tok-1")
      assert missed =~ ~s|<th>Last round</th><td><span class="bad">missed</span>|
      assert missed =~ ~s|<th>Missed reads since start</th><td><span class="bad">40</span>|
    end
  end

  describe "look/1" do
    test "shows fresh values with their age, what the meter sent escaped" do
      assert %{over: false, html: html} = look(sample(@hostile))
      assert html =~ "Read 0.4 s ago"
      assert html =~ "<td>Line Voltage (V)</td><td>231.5000</td>"
      assert html =~ "&lt;script&gt;"
      refute html =~ "<script"
    end

    test "old values are greyed, with their age: the line is in use, or the meter slow" do
      assert %{over: false, html: html} = look(sample(), 3_001)
      assert html =~ "In use by the collector"
      assert html =~ "3.0 s old"
      assert html =~ ~s|<div class="live old">|
      assert html =~ "231.5"
      assert look(:none).html =~ "Opening the meter"
    end

    test "a meter that does not answer is said to, with why" do
      at = ~U[2026-12-27 06:00:00Z]
      timeout = look({:missed, :timeout, at})
      assert timeout.html =~ "Not answering</span> (timeout), 0.4 s ago. Still trying.</p>"
      refute timeout.over
      assert look({:missed, {:socket, :econnrefused}, at}).html =~ "(socket: econnrefused)"
      assert look({:missed, {:exception, 6}, at}).html =~ "refused the read (6)"
    end

    test "after a miss the last values stay, greyed with their age once they are old" do
      {:sample, last} = sample()
      missed = {:missed, {:exception, 11}, ~U[2026-12-27 06:00:00Z]}
      fresh = look(missed, 400, {last, 2_000}).html
      assert fresh =~ ~s|<div class="live"><p><span class="ok">Read 2.0 s ago|
      assert fresh =~ "231.5"

      old = look(missed, 400, {last, 4_000}).html
      assert old =~ ~s|<div class="live old">|
      assert old =~ "refused the read (11)</span>, 0.4 s ago. Still trying."
      assert old =~ "The last values are 4.0 s old."
      assert old =~ "231.5"
    end

    test "every way a watch ends is over, and says why" do
      for why <- [:stopped, :not_kept, :limit, :copying, :retiring, :poller_down] do
        assert %{over: true, html: ~s|<p><span class="warn">Stopped| <> _} = look({:ended, why})
      end

      {:sample, last} = sample()
      refused = {:ended, {:refused, "power unit #{@hostile}"}}
      assert %{over: true, html: html} = look(refused, 400, {last, 1_000})
      refute html =~ "231.5"
      assert html =~ "the values could be wrong: power unit &lt;script&gt;"
    end
  end
end
