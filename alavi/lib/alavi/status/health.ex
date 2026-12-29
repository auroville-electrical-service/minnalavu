defmodule Alavi.Status.Health do
  @moduledoc """
  What is wrong, judged from an `Alavi.Status.Snapshot`'s endpoints: what the
  status page summarises. Pure; it changes nothing.

  A meter is judged by the latest round that polled it, `:waiting` before one.
  An endpoint is judged by all its meters so, not by its last round alone,
  which may have polled only the meters that never answer. It is `:faulted`
  while a selector restore is owed on it, whatever its rounds; otherwise
  `:down` when its last round reached no meter for want of a connection, or
  every meter polled so far was missed; `:waiting` before its first round;
  `:degraded` when some meter did not read fully or its serial read is not the
  one expected; and `:ok` otherwise.
  """

  alias Alavi.Status.Snapshot

  @type endpoint_state :: :ok | :faulted | :degraded | :down | :waiting
  @type meter_state :: :ok | :partial | :missed | :waiting

  @typedoc "How many endpoints and meters are in each state, and meters whose serial is not the one expected."
  @type counts :: %{
          endpoints: %{endpoint_state() => non_neg_integer()},
          meters: %{meter_state() => non_neg_integer()},
          mismatched: non_neg_integer()
        }

  @endpoint_labels [
    ok: "OK",
    degraded: "some units not OK",
    down: "down",
    waiting: "no round yet",
    faulted: "faulted: selector restore owed"
  ]
  @meter_labels [ok: "OK", partial: "partial", missed: "missed", waiting: "not read yet"]

  @doc "Every state of an endpoint, in the order shown, and what the pages call it."
  @spec endpoint_labels() :: [{endpoint_state(), String.t()}]
  def endpoint_labels, do: @endpoint_labels

  @doc "Every state of a meter, in the order shown, and what the pages call it."
  @spec meter_labels() :: [{meter_state(), String.t()}]
  def meter_labels, do: @meter_labels

  @spec endpoint_label(endpoint_state()) :: String.t()
  def endpoint_label(state), do: Keyword.fetch!(@endpoint_labels, state)

  @spec meter_label(meter_state()) :: String.t()
  def meter_label(state), do: Keyword.fetch!(@meter_labels, state)

  # contract: test/alavi/status/collector_page_test.exs "render/2"
  @spec endpoint(Snapshot.endpoint()) :: endpoint_state()
  def endpoint(%{selectors: %{state: "owed"}}), do: :faulted

  def endpoint(e) do
    polled = e.meters |> Enum.map(&meter/1) |> Enum.reject(&(&1 == :waiting))

    cond do
      unreachable?(e.rounds) -> :down
      polled == [] -> :waiting
      Enum.all?(polled, &(&1 == :missed)) -> :down
      Enum.any?(polled, &(&1 != :ok)) -> :degraded
      Enum.any?(e.meters, &mismatched?/1) -> :degraded
      true -> :ok
    end
  end

  defp unreachable?([]), do: false

  defp unreachable?([last | _]),
    do: Enum.all?(last.units, &(&1.outcome == "missed" and &1.reason == "unreachable"))

  # contract: test/alavi/status/collector_page_test.exs "render/2"
  @doc "The meter's outcome in the latest round that polled it."
  @spec meter(Snapshot.meter()) :: meter_state()
  def meter(%{last_round: nil}), do: :waiting
  def meter(%{last_round: %{outcome: outcome}}), do: state(outcome)

  # contract: test/alavi/status/collector_page_test.exs "render/2"
  @doc "A serial was read, one was configured, and they differ."
  @spec mismatched?(Snapshot.meter()) :: boolean()
  def mismatched?(%{serial_expected: nil}), do: false
  def mismatched?(%{serial: nil}), do: false
  def mismatched?(%{serial_expected: expected, serial: read}), do: expected != read

  # contract: test/alavi/status/collector_page_test.exs "render/2"
  @spec counts(Snapshot.t()) :: counts()
  def counts(%Snapshot{endpoints: endpoints}) do
    meters = Enum.flat_map(endpoints, & &1.meters)

    %{
      endpoints: tally(endpoints, @endpoint_labels, &endpoint/1),
      meters: tally(meters, @meter_labels, &meter/1),
      mismatched: Enum.count(meters, &mismatched?/1)
    }
  end

  defp tally(items, states, state_of) do
    zero = Map.new(states, fn {state, _label} -> {state, 0} end)
    Enum.reduce(items, zero, fn item, acc -> Map.update!(acc, state_of.(item), &(&1 + 1)) end)
  end

  defp state("ok"), do: :ok
  defp state("partial"), do: :partial
  defp state("missed"), do: :missed
end
