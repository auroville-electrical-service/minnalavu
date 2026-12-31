defmodule Alavi.CrashingClockSink do
  @moduledoc """
  `Alavi.TestSink`, but the poller crashes in place of recording its first
  confirmed or refused clock write, as a collector that stops between sending
  one and recording it.
  """

  @behaviour Alavi.Sink

  alias Alavi.MeterClockWrite

  @impl true
  def record({pid, counter}, events) do
    if Enum.any?(events, &match?(%MeterClockWrite{}, &1)) and :counters.get(counter, 1) == 0 do
      :counters.add(counter, 1, 1)
      raise "stopped before the write was recorded"
    end

    Alavi.TestSink.record(pid, events)
  end
end
