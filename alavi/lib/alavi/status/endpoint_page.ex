defmodule Alavi.Status.EndpointPage do
  @moduledoc """
  The page of one endpoint, from an `Alavi.Status.Snapshot`: its meters, each
  linked to its own page (`Alavi.Status.MeterPage`), and what its poller is
  doing: selectors, copies, last rounds, failures and request latency.
  """

  import Alavi.Status.Html

  alias Alavi.Status.{Health, Snapshot}

  @latency_heads ["Unit", "Since", "Answered", "On a retry", "Timed out"] ++
                   ["p50 ms", "p90 ms", "p99 ms", "Max ms"]
  @meter_heads ["Unit", "Serial", "Profile", "Last round", "Last read", "Next due"] ++
                 ["Missed reads since start"]

  # contract: test/alavi/status/endpoint_page_test.exs "render/3"
  @doc """
  The page of the `n`th endpoint in the polling config, from 1, refreshing
  itself every `refresh_s` seconds; `:error` if there is none.
  """
  @spec render(Snapshot.t(), pos_integer(), pos_integer()) :: {:ok, String.t()} | :error
  def render(%Snapshot{endpoints: endpoints}, n, refresh_s) do
    case Enum.at(endpoints, n - 1) do
      nil -> :error
      e -> {:ok, refreshing("alavi: #{e.host}:#{e.port}", refresh_s, body(e, n, refresh_s))}
    end
  end

  defp body(e, n, refresh_s) do
    [
      "<h1>alavi endpoint ",
      text(e.host),
      ":",
      text(e.port),
      "</h1>",
      ~s|<p class="note"><a href="/">Find a meter</a>. Refreshes every #{refresh_s} s. Times |,
      "are UTC, but for when a meter is next due, which is the collector's local time.</p>",
      pairs([{"State, by each meter's latest round", state(Health.endpoint(e))}]),
      "<h2>Meters</h2>",
      table(@meter_heads, Enum.map(e.meters, &meter(n, &1))),
      "<h2>Poller</h2>",
      pairs([
        {"Selectors", selectors(e.selectors)},
        {"Copies", copy(e.copy)},
        {"Last copy error", copy_error(e.copy.last_error)},
        {"Framing", text(e.framing)},
        {"Polled by another system", text(e.polled_by_other_system)}
      ]),
      "<h2>Last rounds</h2>",
      rounds(e.rounds),
      "<h2>Recent failures</h2>",
      failures(e.failures),
      "<h2>Request latency</h2>",
      latency(e.meters)
    ]
  end

  defp state(state) when state in [:ok, :waiting], do: text(Health.endpoint_label(state))
  defp state(state), do: bad(Health.endpoint_label(state))

  defp meter(n, m) do
    [
      meter_link(n, m.unit_id, text(m.unit_id)),
      serial(m),
      text(m.profile),
      meter_state(Health.meter(m)),
      or_none(m.last_read_at, "never"),
      next_due(m),
      flagged(m.missed_reads)
    ]
  end

  defp selectors(nil), do: none_text("never written")
  defp selectors(%{state: "restored"} = s), do: [ok("restored"), " at ", text(s.at)]

  defp selectors(%{state: "owed"} = s) do
    [bad("restore owed"), " at ", text(s.at), ", after ", text(s.attempts), " attempts: "] ++
      [or_none(s.detail), "; polls go on, no copy starts"]
  end

  defp selectors(%{state: "refused"} = s),
    do: [warn("session refused"), " at ", text(s.at), ", nothing written: ", or_none(s.detail)]

  defp copy(%{enabled: false}), do: none_text("off")

  defp copy(c) do
    window = [" (window ", text(c.window.start), "–", text(c.window.end), " collector time)"]

    finite =
      if c.not_finite > 0, do: ["; ", warn(c.not_finite), " not finite, not sent"], else: []

    [copy_state(c), window, finite]
  end

  defp copy_state(%{state: "waiting"}), do: text("waiting for the window")

  defp copy_state(%{state: "scanning"} = c),
    do: [
      ok("scanning"),
      " unit ",
      text(c.unit_id),
      " ",
      text(c.store),
      ", slot ",
      text(c.entry),
      " of ",
      text(c.of)
    ]

  defp copy_state(%{state: "copying"} = c),
    do: [
      ok("copying"),
      " unit ",
      text(c.unit_id),
      " ",
      text(c.store),
      ", entry ",
      text(c.entry),
      " of ",
      text(c.of)
    ]

  defp copy_state(%{state: "done"} = c), do: [ok("done for tonight"), " at ", text(c.at)]

  defp copy_state(%{state: "window_closed"} = c),
    do: [warn("stopped, the window closed"), " at ", text(c.at), "; resumes next night"]

  defp copy_state(%{state: "retiring"} = c),
    do: [warn("stopped, the poller retiring"), " at ", text(c.at)]

  defp copy_state(%{state: "faulted"} = c),
    do: [bad("stopped, a restore owed"), " at ", text(c.at)]

  defp copy_state(%{state: "unreachable"} = c),
    do: [bad("a meter not reached"), " at ", text(c.at), "; tried again after its retry interval"]

  defp copy_error(nil), do: none_text("none")

  defp copy_error(e),
    do: [warn("unit #{e.unit_id}"), " at ", text(e.at), ": ", text(e.detail)]

  defp rounds([]), do: none("No round yet.")

  defp rounds(rounds),
    do:
      table(
        ["At", "Per unit"],
        Enum.map(rounds, fn r -> [text(r.at), Enum.map(r.units, &unit/1)] end)
      )

  defp unit(%{outcome: "ok"} = u),
    do: [~s|<span class="ok">unit |, text(u.unit_id), " ok</span> "]

  defp unit(u) do
    [
      ~s|<span class="bad">unit |,
      text(u.unit_id),
      " ",
      text(u.outcome),
      " (",
      text(u.reason),
      ")</span> "
    ]
  end

  defp failures([]), do: none("None.")

  defp failures(failures) do
    table(
      ["At", "Unit", "Serial", "Register", "Reason", "Exception code", "Detail", "Attempts"],
      Enum.map(failures, fn f ->
        [text(f.at), text(f.unit_id), or_none(f.meter_serial), text(f.register_key)] ++
          [bad(f.reason), or_none(f.exception_code), or_none(f.detail), text(f.attempts)]
      end)
    )
  end

  defp latency(meters) do
    rows = for %{latency: l} = m <- meters, l != nil, do: latency_row(m.unit_id, l)

    [
      ~s|<p class="note">Each request's round trip since the collector started, from the |,
      "UTC day shown, a week at most. A percentile is at most the figure shown; a ",
      "timeout is counted, never a sample.</p>",
      case rows do
        [] -> none("No request yet.")
        rows -> table(@latency_heads, rows)
      end
    ]
  end

  defp latency_row(unit, l) do
    [text(unit), text(l.since), text(l.answered), text(l.retries), timeouts(l.timeouts)] ++
      Enum.map([l.p50, l.p90, l.p99, l.max], &or_none/1)
  end

  defp timeouts(0), do: text(0)
  defp timeouts(n), do: warn(n)
end
