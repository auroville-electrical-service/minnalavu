defmodule Alavi.Status.HomePage do
  @most 50

  @moduledoc """
  The first page: a search for a meter (`Alavi.Status.Search`), at most
  #{@most} of those found, a strip saying whether the collector is well, and a
  link to every endpoint, those not OK marked.

  It does not refresh itself, which would clear a search being typed; it says
  when it was loaded instead.
  """

  import Alavi.Status.Html

  alias Alavi.Status.{Health, Search, Snapshot}

  # contract: test/alavi/status/home_page_test.exs "render/3"
  @doc "The page as of `now`, with what `query` finds; nil when nothing was searched for."
  @spec render(Snapshot.t(), String.t() | nil, DateTime.t()) :: String.t()
  def render(%Snapshot{} = s, query, now) do
    document("alavi collector", [], [
      "<h1>alavi collector</h1>",
      form(query || ""),
      results(s, query),
      "<h2>Collector</h2>",
      strip(s),
      ~s|<p class="note">As of |,
      text(now |> DateTime.truncate(:second) |> DateTime.to_iso8601()),
      ~s| (UTC), when this page was loaded; reload it for now. <a href="/collector">In |,
      "full</a>, refreshing itself.</p>",
      endpoints(s.endpoints)
    ])
  end

  defp form(query) do
    [
      ~s|<form action="/" method="get"><input type="search" name="q" autofocus |,
      ~s|aria-label="Find a meter" placeholder="Serial, IP address or unit" value="|,
      text(query),
      ~s|"><button type="submit">Find a meter</button></form>|,
      ~s|<p class="note">A serial or part of it, an IP address or a number in it, a unit |,
      "ID, or several of these: <code>.18 u5</code> is unit 5 at an address with 18 in it.</p>"
    ]
  end

  defp results(_snapshot, nil), do: []

  defp results(snapshot, query) do
    ["<h2>Meters found</h2>", snapshot |> Search.meters(query) |> found()]
  end

  defp found([]), do: none("No meter this collector polls matches.")

  defp found(meters) do
    [
      table(
        ["Serial", "Endpoint", "Unit", "Profile", "Last round"],
        meters |> Enum.take(@most) |> Enum.map(&row/1)
      ),
      more(length(meters))
    ]
  end

  defp more(count) when count <= @most, do: []
  defp more(count), do: none("The first #{@most} of #{count}. Add a word to narrow it.")

  defp row({n, e, m}) do
    [
      meter_link(n, m.unit_id, serial(m)),
      endpoint_link(e, n),
      text(m.unit_id),
      text(m.profile),
      meter_state(Health.meter(e, m))
    ]
  end

  defp strip(s) do
    c = Health.counts(s)

    table(
      ["Uplink", "Buffer", "Clock", "Polling config", "Endpoints", "Meters"],
      [
        [
          uplink(s.uplink),
          buffer(s.buffer),
          clock(s),
          config(s.config),
          tally(c.endpoints),
          [tally(c.meters), mismatched(c.mismatched)]
        ]
      ]
    )
  end

  defp uplink(nil), do: none_text("no attempt yet")

  defp uplink(%{result: result} = u) when result in ["stored", "empty"],
    do: [ok("OK"), " at ", text(u.last_attempt_at)]

  defp uplink(u), do: [bad(u.result), " at ", text(u.last_attempt_at)]

  defp buffer(nil), do: none_text("not asked yet")
  defp buffer(%{backlog: nil}), do: bad("did not answer")

  defp buffer(%{backlog: b}) do
    waiting = [text(b["batches"]), " batches waiting"]

    case b["refused"] + b["discarded_files"] + b["quarantined"] do
      0 -> waiting
      n -> [waiting, ", ", bad("#{n} refused, discarded or quarantined")]
    end
  end

  defp clock(%{clock: %{source: source}, clock_check: check}),
    do: [clock_source(source), ", ", clock_check(check)]

  defp clock_source("unsynced"), do: bad("unsynced")
  defp clock_source(source), do: text(source)

  defp clock_check(nil), do: none_text("not checked")
  defp clock_check(%{outcome: "answered", offset_ms: ms}), do: text("off by #{ms} ms")
  defp clock_check(%{outcome: outcome}), do: ["check: ", bad(outcome)]

  defp config(nil), do: none_text("not fetched")
  defp config(%{"refused_digest" => nil}), do: ok("OK")
  defp config(_refused), do: bad("new one refused")

  defp tally(%{ok: ok, waiting: waiting} = counts) do
    total = counts |> Map.values() |> Enum.sum()
    wrong = total - ok - waiting

    [
      if(wrong > 0, do: [bad("#{wrong} not OK"), ", "], else: []),
      text("#{ok} of #{total} OK"),
      if(waiting > 0, do: text(", #{waiting} not read yet"), else: [])
    ]
  end

  defp mismatched(0), do: []
  defp mismatched(n), do: [", ", bad("#{n} with another serial")]

  defp endpoints(endpoints) do
    links =
      for {e, n} <- Enum.with_index(endpoints, 1),
          do: [~s|<span class="ep">|, endpoint_link(e, n), mark(Health.endpoint(e)), "</span> "]

    ["<h2>Endpoints</h2>", if(links == [], do: none("None."), else: ["<p>", links, "</p>"])]
  end

  defp mark(state) when state in [:ok, :waiting], do: []
  defp mark(:degraded), do: [" ", bad("not all OK")]
  defp mark(state), do: [" ", bad(state)]
end
