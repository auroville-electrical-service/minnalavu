defmodule Alavi.Status.Html do
  @moduledoc """
  The markup the status pages share. Whatever comes from a device, the
  settings or a server goes through `text/1` or a helper that calls it;
  the iodata these return is markup already, never escaped again.
  """

  @style """
  body{font:14px/1.4 system-ui,sans-serif;margin:16px;color:#111;background:#fff}
  h1{font-size:20px}h2{font-size:17px;margin-top:28px;border-bottom:1px solid #999}
  h3{font-size:15px;margin-top:20px}
  table{border-collapse:collapse;margin:4px 0 8px}
  th,td{border:1px solid #ccc;padding:2px 6px;text-align:left;vertical-align:top}
  th{background:#eee}
  code,.mono{font-family:monospace;word-break:break-all}
  .bad{background:#fdd;color:#900;font-weight:bold}.warn{background:#ffe8b0}
  .ok{color:#060}.note{color:#555}.eps a{margin-right:10px;white-space:nowrap}
  .live th:first-child{min-width:190px}
  .live td{min-width:90px;text-align:right;font-variant-numeric:tabular-nums}
  .live td:first-child{text-align:left}
  button{font:inherit;padding:4px 14px;margin-right:8px}
  """

  @doc "A whole page: `title` is escaped here, `head` and `body` are markup."
  @spec document(String.t(), iodata(), iodata()) :: String.t()
  def document(title, head, body) do
    IO.iodata_to_binary([
      ~s|<!doctype html><html lang="en"><head><meta charset="utf-8">|,
      head,
      ~s|<meta name="viewport" content="width=device-width, initial-scale=1">|,
      "<title>",
      text(title),
      "</title><style>",
      @style,
      "</style></head><body>",
      body,
      "</body></html>"
    ])
  end

  @spec pairs([{iodata(), iodata()}]) :: iodata()
  def pairs(rows) do
    [
      "<table>",
      Enum.map(rows, fn {k, v} -> ["<tr><th>", k, "</th><td>", v, "</td></tr>"] end),
      "</table>"
    ]
  end

  @spec table([iodata()], [[iodata()]]) :: iodata()
  def table(heads, rows) do
    [
      "<table><tr>",
      Enum.map(heads, &["<th>", &1, "</th>"]),
      "</tr>",
      Enum.map(rows, fn row -> ["<tr>", Enum.map(row, &["<td>", &1, "</td>"]), "</tr>"] end),
      "</table>"
    ]
  end

  @spec ok(String.Chars.t()) :: iodata()
  def ok(value), do: [~s|<span class="ok">|, text(value), "</span>"]

  @spec warn(String.Chars.t()) :: iodata()
  def warn(value), do: [~s|<span class="warn">|, text(value), "</span>"]

  @spec bad(String.Chars.t()) :: iodata()
  def bad(value), do: [~s|<span class="bad">|, text(value), "</span>"]

  @spec code(String.Chars.t()) :: iodata()
  def code(value), do: ["<code>", text(value), "</code>"]

  @spec none(iodata()) :: iodata()
  def none(message), do: [~s|<p class="note">|, message, "</p>"]

  @spec none_text(iodata()) :: iodata()
  def none_text(message), do: [~s|<span class="note">|, message, "</span>"]

  @spec or_none(String.Chars.t() | nil, iodata()) :: iodata()
  def or_none(value, absent \\ "none")
  def or_none(nil, absent), do: none_text(absent)
  def or_none(value, _absent), do: text(value)

  @spec text(String.Chars.t()) :: String.t()
  def text(value), do: value |> to_string() |> escape()

  defp escape(string) do
    for <<char <- string>>, into: "" do
      case char do
        ?& -> "&amp;"
        ?< -> "&lt;"
        ?> -> "&gt;"
        ?" -> "&quot;"
        ?' -> "&#39;"
        other -> <<other>>
      end
    end
  end
end
