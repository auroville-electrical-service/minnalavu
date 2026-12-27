defmodule Alavi.Status.Search do
  @moduledoc """
  Finds meters by what an operator has at hand. A query is words, and a meter
  is found when each of them is one of:

  - its serial, expected or read, or at least three characters in a row of it;
  - its endpoint's IP address or host name, or whole parts of it in a row
    (`.18`, `1.18`, `18`), with or without the port (`:502`);
  - its unit ID, as `5` or, to mean nothing else, `u5`.

  Case does not matter. Pure.
  """

  alias Alavi.Status.Snapshot

  @serial_part 3

  @typedoc "An endpoint's place in the polling config, from 1, the endpoint and its meter."
  @type found :: {pos_integer(), Snapshot.endpoint(), Snapshot.meter()}

  # contract: test/alavi/status/search_test.exs "meters/2"
  @doc "The meters found, in the polling config's order; none for a query without a word."
  @spec meters(Snapshot.t(), String.t()) :: [found()]
  def meters(%Snapshot{endpoints: endpoints}, query) do
    case query |> String.downcase() |> String.split() do
      [] ->
        []

      words ->
        for {e, n} <- Enum.with_index(endpoints, 1),
            m <- e.meters,
            Enum.all?(words, &matches?(&1, e, m)),
            do: {n, e, m}
    end
  end

  defp matches?(word, e, m), do: unit?(word, m) or host?(word, e) or serial?(word, m)

  defp unit?(word, %{unit_id: unit}), do: word in ["#{unit}", "u#{unit}"]

  defp host?(word, e) do
    case word |> String.replace_suffix(":#{e.port}", "") |> String.trim(".") do
      "" -> word == ":#{e.port}"
      part -> String.contains?(".#{String.downcase(e.host)}.", ".#{part}.")
    end
  end

  defp serial?(word, m) do
    [m.serial_expected, m.serial]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&String.downcase/1)
    |> Enum.any?(
      &(&1 == word or (String.length(word) >= @serial_part and String.contains?(&1, word)))
    )
  end
end
