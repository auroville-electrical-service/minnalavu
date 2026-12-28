defmodule Alavi.Status.MeterPage do
  @stale_ms 3_000

  @moduledoc """
  The page of one meter, where an operator starts and stops a watch of its
  live values, and what the page shows of a watch each second: the values
  and their age. Values older than #{@stale_ms} ms are greyed, under why there are
  no newer ones; a watch that is over shows none. Below them, what the
  collector last read from the meter for its own rounds, as it was when the
  page was loaded.

  The page's script, `live.js` beside this file, is compiled in.
  """

  import Alavi.Status.Html

  alias Alavi.Live.{Screen, Viewer}
  alias Alavi.MissedRead
  alias Alavi.Status.{Health, Snapshot}

  @script_path Path.join(__DIR__, "live.js")
  @external_resource @script_path
  @script File.read!(@script_path)

  @spec script() :: String.t()
  def script, do: @script

  # contract: test/alavi/status/meter_page_test.exs "render/4"
  @doc """
  The page of the meter at `unit` of the `n`th endpoint, from 1; `token` is
  what its requests to start and stop must carry.
  """
  @spec render(Snapshot.t(), pos_integer(), pos_integer(), String.t()) ::
          {:ok, String.t()} | :error
  def render(%Snapshot{} = snapshot, n, unit, token) do
    with {:ok, e, m} <- find(snapshot, n, unit) do
      title = "#{e.host}:#{e.port} unit #{unit}"
      head = ~s|<script src="/live.js" defer></script>|
      {:ok, document("alavi meter: #{title}", head, body(e, m, n, title, token))}
    end
  end

  @doc "The `n`th endpoint and its meter at `unit`."
  @spec find(Snapshot.t(), pos_integer(), pos_integer()) ::
          {:ok, Snapshot.endpoint(), Snapshot.meter()} | :error
  def find(%Snapshot{endpoints: endpoints}, n, unit) do
    with %{} = e <- Enum.at(endpoints, n - 1),
         %{} = m <- Enum.find(e.meters, &(&1.unit_id == unit)) do
      {:ok, e, m}
    else
      nil -> :error
    end
  end

  defp body(e, m, n, title, token) do
    [
      "<h1>alavi meter ",
      text(title),
      "</h1>",
      ~s|<p class="note"><a href="/">Find a meter</a>, or go to <a href="/endpoint/#{n}">its |,
      ~s|endpoint</a>. Live values are |,
      "read from the meter about once a second while this page is open, for a limited ",
      "time, and are not stored.</p>",
      pairs([{"Serial", serial(m)}, {"Profile", text(m.profile)}]),
      "<h2>Live values</h2>",
      ~s|<p><button id="start" type="button">Start reading</button>|,
      ~s|<button id="stop" type="button" disabled>Stop reading</button></p>|,
      ~s|<div id="live" data-watch="/endpoint/#{n}/meter/#{m.unit_id}/watch" |,
      ~s|data-token="|,
      text(token),
      ~s|"></div><noscript><p class="bad">Live values need JavaScript.</p></noscript>|,
      "<h2>The collector's own readings</h2>",
      ~s|<p class="note">As they were when this page was loaded. Times are UTC, but for |,
      "when the meter is next due, which is the collector's local time.</p>",
      pairs([
        {"Last round", meter_state(Health.meter(e, m))},
        {"Last read", or_none(m.last_read_at, "never")},
        {"Next due", next_due(m)},
        {"Serial expected", or_none(m.serial_expected, "not configured")},
        {"Product code read", or_none(m.product_code, "not read yet")},
        {"Firmware read", firmware(m.firmware)},
        {"Missed reads since start", flagged(m.missed_reads)}
      ]),
      registers(m.registers)
    ]
  end

  defp firmware(nil), do: none_text("not read yet")

  defp firmware(f) do
    names = [f.software, f.firmware_1, f.firmware_2, f.modbus_version]
    [Enum.map_intersperse(names, " / ", &or_none(&1, "not given")), " at ", text(f.read_at)]
  end

  defp registers(registers) do
    table(
      ["Register", "Value", "Unit", "Read at", "Source"],
      Enum.map(registers, fn r ->
        [text(r.key), [~s|<span class="mono">|, or_none(r.value, "not read yet"), "</span>"]] ++
          [text(r.unit), or_none(r.read_at), source(r)]
      end)
    )
  end

  defp source(%{placeholder: true} = r),
    do: [or_none(r.source), ~s| <span class="warn">placeholder</span>|]

  defp source(r), do: or_none(r.source)

  # contract: test/alavi/status/meter_page_test.exs "look/1"
  @doc "What a watch has to show now, and whether it is over."
  @spec look(Viewer.look()) :: %{over: boolean(), html: String.t()}
  def look(%{event: event} = look),
    do: %{over: match?({:ended, _}, event), html: IO.iodata_to_binary(shown(look))}

  defp shown(%{event: {:ended, why}}), do: ["<p>", warn(ended(why)), "</p>"]
  defp shown(%{sample: nil} = look), do: ["<p>", why_none(look), "</p>"]

  defp shown(%{sample: {sample, age}, profile: profile}) when age <= @stale_ms,
    do: screen("live", ok("Read #{seconds(age)} s ago"), profile, sample)

  defp shown(%{sample: {sample, age}, profile: profile} = look) do
    why = [why_none(look), text(" The last values are #{seconds(age)} s old.")]
    screen("live old", why, profile, sample)
  end

  defp screen(class, heading, profile, sample) do
    screen = Screen.new(profile, sample)
    {heads, texts} = Enum.unzip(screen.meter)

    [
      ~s|<div class="#{class}"><p>|,
      heading,
      "</p>",
      table(Enum.map(heads, &text/1), [Enum.map(texts, &text/1)]),
      Enum.map(screen.tables, &values/1),
      "</div>"
    ]
  end

  defp why_none(%{event: :none}), do: [waiting(), text(" Opening the meter.")]
  defp why_none(%{event: {:sample, _sample}}), do: waiting()

  defp why_none(%{event: {:missed, reason, _at}, age_ms: age}),
    do: [missed(reason), text(", #{seconds(age)} s ago. Still trying.")]

  defp missed({:exception, code}), do: bad("The meter or its gateway refused the read (#{code})")

  defp missed(reason) do
    {reason, _code, detail} = MissedRead.wire_reason(reason)
    [bad("Not answering"), text(" (#{reason}#{if detail, do: ": " <> detail})")]
  end

  defp waiting do
    [
      warn("In use by the collector"),
      text(" for its own reading, or the meter is slow to answer.")
    ]
  end

  defp values(%{title: title, columns: columns, rows: rows}) do
    table(
      Enum.map([title | columns], &text/1),
      Enum.map(rows, fn {label, cells} -> [text(label) | Enum.map(cells, &(&1 || ""))] end)
    )
  end

  defp seconds(ms), do: :erlang.float_to_binary(ms / 1000, decimals: 1)

  defp ended(:stopped), do: "Stopped."
  defp ended(:not_kept), do: "Stopped: this page had not asked for values for some seconds."
  defp ended(:limit), do: "Stopped at the time limit. Start reading again to go on."
  defp ended(:copying), do: "Stopped: " <> copying()
  defp ended(:retiring), do: "Stopped: the collector is stopping, or has new settings."
  defp ended(:poller_down), do: "Stopped by a fault in the collector; its log says which."
  defp ended({:refused, why}), do: "Not shown, as the values could be wrong: #{why}."

  # contract: test/alavi/status/web_test.exs "POST /endpoint/<n>/meter/<unit>/watch"
  @doc "Why a watch did not start."
  @spec refused(Viewer.refusal()) :: String.t()
  def refused({:watching, unit}),
    do:
      "Unit #{unit} on the same line is being watched, on another page. Stop it there; " <>
        "a page just closed lets go within some seconds."

  def refused(:copying), do: String.capitalize(copying())
  def refused(:no_live_map), do: "Live values are not known for this model."

  def refused(:polled_by_other_system),
    do: "Another system reads this line; the collector does not."

  def refused({:unknown_units, _units}), do: gone()
  def refused(:unknown_endpoint), do: gone()

  def refused(reason) when reason in [:retiring, :restarting, :poller_down, :not_running],
    do: "The collector is not reading this line just now; try again shortly."

  defp gone, do: "The collector no longer polls this meter; go back to the home page."

  defp copying,
    do: "the nightly copy of the meters' stored entries is using this line; try when it is done."
end
