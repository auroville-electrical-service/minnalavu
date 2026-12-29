defmodule Alavi.Status.CollectorPage do
  @moduledoc """
  The collector's own state in full, from an `Alavi.Status.Snapshot`: clock,
  uplink, polling config and buffer, endpoints and meters counted by state
  (`Alavi.Status.Health`), what is not OK, raw-bytes lines and settings.
  It stays small whatever the number of meters.
  """

  import Alavi.Status.Html

  alias Alavi.Status.{Health, Snapshot}

  # contract: test/alavi/status/collector_page_test.exs "render/2"
  @doc "The page, refreshing itself every `refresh_s` seconds."
  @spec render(Snapshot.t(), pos_integer()) :: String.t()
  def render(%Snapshot{} = s, refresh_s) do
    refreshing("alavi collector", refresh_s, [
      "<h1>alavi collector</h1>",
      ~s|<p class="note"><a href="/">Find a meter</a>. Refreshes every #{refresh_s} s. |,
      ~s|Times are UTC. The same data: <a href="/status.json">status.json</a>.</p>|,
      summary(s),
      counts(Health.counts(s)),
      not_ok(Enum.with_index(s.endpoints, 1)),
      raw_lines(s.raw_lines),
      settings(s.settings)
    ])
  end

  defp summary(s) do
    [
      "<h2>Summary</h2>",
      pairs([
        {"Version", text(s.version)},
        {"Started at", text(s.started_at)},
        {"Clock source", clock_source(s.clock.source)},
        {"Clock last synced", or_none(s.clock.last_sync_at, "never")}
      ]),
      "<h3>Clock check</h3>",
      clock_check(s.clock_check),
      "<h3>Uplink</h3>",
      uplink(s.uplink),
      "<h3>Polling config</h3>",
      config(s.config),
      "<h3>Buffer</h3>",
      buffer(s.buffer)
    ]
  end

  defp clock_source("unsynced"), do: bad("unsynced")
  defp clock_source(source), do: text(source)

  defp clock_check(nil), do: ~s|<p class="note">No check yet, or none configured.</p>|

  defp clock_check(c) do
    pairs([
      {"Last check", [text(c.at), " (", text(c.trigger), ")"]},
      {"Server", [text(c.server), address(c.address)]},
      {"Outcome", check_outcome(c.outcome)},
      {"Stratum", or_none(c.stratum)},
      {"Offset (server minus collector, ms; display only)", or_none(c.offset_ms)}
    ])
  end

  defp address(nil), do: []
  defp address(ip), do: [" at ", text(ip)]

  defp check_outcome("answered"), do: ok("answered")
  defp check_outcome(outcome), do: bad(outcome)

  defp uplink(nil), do: ~s|<p class="note">No attempt yet.</p>|

  defp uplink(u) do
    pairs([
      {"Last attempt", text(u.last_attempt_at)},
      {"Result", uplink_result(u.result)},
      {"Batch", or_none(u.batch_id)},
      {"Detail", or_none(u.detail)},
      {"Next attempt", text(u.next_attempt_at)}
    ])
  end

  defp uplink_result(result) when result in ["stored", "empty"], do: ok(result)
  defp uplink_result(result), do: bad(result)

  defp config(nil),
    do: ~s|<p class="note">Not reported: this collector does not fetch its config.</p>|

  defp config(%{"digest" => digest, "refused_digest" => nil}),
    do: pairs([{"Applied (digest)", text(digest)}, {"Refused", ok("none")}])

  defp config(%{"digest" => digest, "refused_digest" => refused, "reason" => reason}),
    do:
      pairs([
        {"Applied (digest)", text(digest)},
        {"Refused (digest)", bad(refused)},
        {"Why refused", text(reason)}
      ])

  defp buffer(nil), do: ~s|<p class="note">Not asked yet.</p>|

  defp buffer(%{as_of: at, backlog: nil}),
    do: [~s|<p class="bad">The buffer did not answer at |, text(at), ".</p>"]

  defp buffer(%{as_of: at, backlog: backlog}) do
    rows =
      backlog |> Enum.sort() |> Enum.map(fn {key, value} -> {text(key), count(key, value)} end)

    pairs([{"As of", text(at)} | rows])
  end

  # Batches the buffer refused, discarded or quarantined are each a fault to look into.
  defp count(key, n) when key in ["refused", "discarded_files", "quarantined"] and n > 0,
    do: bad(n)

  defp count(_key, value), do: or_none(value)

  defp counts(c) do
    [
      "<h2>Endpoints and meters</h2>",
      "<p>Each meter by the latest round that polled it, and each endpoint by its meters; ",
      "an endpoint is also down when its last round could not connect.</p>",
      tally("Endpoints", c.endpoints, Health.endpoint_labels()),
      tally("Meters", c.meters, Health.meter_labels()),
      pairs([{"Meters whose serial read is not the one expected", flagged(c.mismatched)}])
    ]
  end

  defp tally(what, counts, states) do
    total = counts |> Map.values() |> Enum.sum()
    cells = Enum.map(states, fn {state, _} -> tally_cell(state, counts[state]) end)
    ["<h3>", what, "</h3>", table(["Total" | Keyword.values(states)], [[text(total) | cells]])]
  end

  defp tally_cell(state, n) when state in [:ok, :waiting] or n == 0, do: text(n)
  defp tally_cell(_state, n), do: bad(n)

  # One row per endpoint, the units grouped by what went wrong: the table stays
  # short when many meters fail together.
  defp not_ok(numbered) do
    rows =
      numbered
      |> Enum.map(fn {e, n} -> {e, n, Health.endpoint(e)} end)
      |> Enum.filter(fn {_e, _n, state} -> state in [:faulted, :down, :degraded] end)
      |> Enum.map(fn {e, n, state} ->
        [
          endpoint_link(e, n),
          text(Health.endpoint_label(state)),
          last_round(e.rounds),
          wrong(state, e)
        ]
      end)

    [
      "<h2>Not OK</h2>",
      case rows do
        [] ->
          none("Every endpoint polled so far read every meter, each in its latest round.")

        rows ->
          table(
            ["Endpoint", "State", "Last round", "Not OK, each unit by its latest round"],
            rows
          )
      end
    ]
  end

  defp last_round([]), do: none_text("none yet")
  defp last_round([last | _]), do: text(last.at)

  defp wrong(:faulted, %{selectors: s} = e) do
    restore = ["selector restore owed, ", text(s.attempts), " attempts: ", text(s.detail)]
    if e.rounds == [], do: restore, else: [restore, "; ", wrong(:degraded, e)]
  end

  defp wrong(_state, e) do
    groups =
      e.meters
      |> Enum.reject(&(Health.meter(&1) in [:ok, :waiting]))
      |> Enum.sort_by(& &1.unit_id)
      |> Enum.group_by(&{&1.last_round.outcome, &1.last_round.reason}, & &1.unit_id)
      |> Enum.sort()
      |> Enum.map(fn {{outcome, reason}, units} ->
        [text(outcome), " (", text(reason), "): ", ids(units)]
      end)

    mismatches = e.meters |> Enum.filter(&Health.mismatched?/1) |> Enum.map(&mismatch/1)
    Enum.intersperse(groups ++ mismatches, "; ")
  end

  defp ids([unit]), do: ["unit ", text(unit)]
  defp ids(units), do: ["units ", Enum.map_join(units, ", ", &text/1)]

  defp mismatch(m) do
    ["unit ", text(m.unit_id), " serial ", text(m.serial)] ++
      [~s| <span class="bad">MISMATCH</span> (expected |, text(m.serial_expected), ")"]
  end

  defp raw_lines(lines) do
    [
      "<h2>Raw bytes of unexpected replies</h2>",
      case lines do
        [] -> none("None since start.")
        lines -> table(["At", "Line"], Enum.map(lines, &[text(&1.at), code(&1.line)]))
      end
    ]
  end

  defp settings(settings) do
    [
      "<h2>Settings</h2>",
      ~s|<p class="note">As read at start. The token is never shown.</p>|,
      table(["Setting", "Value"], Enum.map(settings, &[code(&1.key), code(&1.value)]))
    ]
  end
end
