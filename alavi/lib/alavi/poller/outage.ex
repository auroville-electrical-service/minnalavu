defmodule Alavi.Poller.Outage do
  @moduledoc """
  The lines a poller logs as its endpoint goes down and comes back: one when a
  connect first fails, one a day while it stays down, so that a rotated log
  still says so, and one when it connects again. Pure: the poller passes in
  the time and logs what comes back.
  """

  @day_ms 86_400_000

  @enforce_keys [:endpoint, :down]
  defstruct @enforce_keys

  @typedoc """
  When a connect failed: `monotonic` ms, which every duration is taken from,
  and `utc`, only shown, since a wall clock may be set meanwhile.
  """
  @type at :: %{monotonic: integer(), utc: DateTime.t()}

  @typedoc """
  `down` is nil while the last connect succeeded, or none was tried;
  `logged` is when the last line was, and `tries` counts the failed connects
  by reason.
  """
  @type t :: %__MODULE__{
          endpoint: String.t(),
          down:
            %{first: at(), logged: integer(), tries: %{(reason :: term()) => pos_integer()}} | nil
        }

  @spec new(String.t()) :: t()
  def new(endpoint), do: %__MODULE__{endpoint: endpoint, down: nil}

  @spec down?(t()) :: boolean()
  def down?(%__MODULE__{down: down}), do: down != nil

  # contract: test/alavi/poller/outage_test.exs "failed/4"
  @doc "A connect failed. `restore_owed`: a selector restore waits for the endpoint, which each line then says."
  @spec failed(t(), term(), boolean(), at()) :: {[String.t()], t()}
  def failed(%__MODULE__{down: nil} = outage, reason, restore_owed, at) do
    line = "alavi: cannot connect to #{outage.endpoint}: #{inspect(reason)}#{owed(restore_owed)}"
    {[line], %{outage | down: %{first: at, logged: at.monotonic, tries: %{reason => 1}}}}
  end

  def failed(%__MODULE__{down: down} = outage, reason, restore_owed, at) do
    down = %{down | tries: Map.update(down.tries, reason, 1, &(&1 + 1))}

    if at.monotonic - down.logged >= @day_ms,
      do:
        {[still(outage.endpoint, down) <> owed(restore_owed)],
         %{outage | down: %{down | logged: at.monotonic}}},
      else: {[], %{outage | down: down}}
  end

  # contract: test/alavi/poller/outage_test.exs "connected/2"
  @doc "A connect succeeded, at `now` in monotonic ms."
  @spec connected(t(), integer()) :: {[String.t()], t()}
  def connected(%__MODULE__{down: nil} = outage, _now), do: {[], outage}

  def connected(%__MODULE__{down: down} = outage, now) do
    lasted = duration(div(now - down.first.monotonic, 1000))
    line = "alavi: connected to #{outage.endpoint} again after #{lasted}, #{tries(down.tries)}"
    {[line], %{outage | down: nil}}
  end

  defp still(endpoint, down) do
    since = down.first.utc |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    "alavi: still cannot connect to #{endpoint}, down since #{since}, #{tries(down.tries)}"
  end

  defp owed(true), do: "; a selector restore is owed"
  defp owed(false), do: ""

  defp tries(tries) do
    by_reason =
      tries
      |> Enum.sort_by(fn {reason, n} -> {-n, inspect(reason)} end)
      |> Enum.map_join(", ", fn {reason, n} -> "#{n} #{inspect(reason)}" end)

    "failed tries: #{by_reason}"
  end

  defp duration(s) when s < 60, do: "#{s} s"
  defp duration(s) when s < 3600, do: "#{div(s, 60)} min"
  defp duration(s) when s < 86_400, do: "#{div(s, 3600)} h #{div(rem(s, 3600), 60)} min"
  defp duration(s), do: "#{div(s, 86_400)} d #{div(rem(s, 86_400), 3600)} h"
end
