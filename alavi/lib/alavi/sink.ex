defmodule Alavi.Sink do
  @moduledoc """
  Where the poller hands over what it read: `{module, arg}`, called as
  `module.record(arg, events)` once per meter per round with its readings and
  missed reads, and once more with a meter's `Alavi.FirmwareRead` when it,
  serial and product code included, differs from the last the sink kept (and
  for the first after start), and with each meter's `Alavi.LatencyDay` when
  a UTC day ends and when the poller stops, and with each probe's
  `Alavi.ProbeRead`s. `Alavi.Clock.Check` calls it too,
  with each check's `Alavi.ClockCheck`s. A sink must not return `:ok` before the events
  are kept, and it runs in the caller's process, so it delays the endpoint's
  next read.
  """

  alias Alavi.{
    ClockCheck,
    FillResult,
    FirmwareRead,
    LatencyDay,
    MeterClockRead,
    MeterClockWrite,
    MeterUtcOffsetRead,
    MissedRead,
    ProbeRead,
    Reading,
    StoredEntry
  }

  @type event ::
          Reading.t()
          | MissedRead.t()
          | FirmwareRead.t()
          | ClockCheck.t()
          | LatencyDay.t()
          | StoredEntry.t()
          | MeterClockRead.t()
          | MeterClockWrite.t()
          | MeterUtcOffsetRead.t()
          | FillResult.t()
          | ProbeRead.t()
  @type t :: {module(), term()}

  @callback record(arg :: term(), [event(), ...]) :: :ok | {:error, term()}

  # contract: test/alavi/sink_test.exs "record/2"
  @spec record(t(), [event(), ...]) :: :ok | {:error, term()}
  def record({module, arg}, events) do
    case module.record(arg, events) do
      :ok -> :ok
      {:error, _reason} = error -> error
    end
  end
end
