defmodule Alavi.Selectors.Moved do
  @moduledoc """
  When a selector found elsewhere than the last session left it may be taken
  as found: once every session that tried has found it at one value for 24
  hours. Until then another client may be using the meter.
  """

  alias Alavi.Selectors.Record

  @held_s 24 * 60 * 60

  # contract: test/alavi/selectors/moved_test.exs "observed/4"
  @doc """
  What is known moved, from what was (`moved`), once a session has `found`
  these values where the last `left` others. A selector found where it was
  left is dropped, one at a new value starts again, and one not looked at
  stays.
  """
  @spec observed(Record.moved(), Record.left(), found :: Record.left(), DateTime.t()) ::
          Record.moved()
  def observed(moved, left, found, now) do
    seen =
      for {key, value} <- found,
          Map.get(left, key, value) != value,
          into: %{},
          do: {key, {value, since(moved[key], value, now)}}

    moved |> Map.drop(Map.keys(found)) |> Map.merge(seen)
  end

  # contract: test/alavi/selectors/moved_test.exs "held?/2"
  @spec held?({0..0xFFFF, DateTime.t()}, DateTime.t()) :: boolean()
  def held?({_value, since}, now), do: DateTime.diff(now, since) >= @held_s

  # A start later than now was read off a clock since set back.
  defp since({value, at}, value, now), do: Enum.min([at, now], DateTime)
  defp since(_seen, _value, now), do: now
end
