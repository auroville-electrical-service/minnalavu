defmodule Alavi.MeterClockWrite do
  @moduledoc """
  One write to a meter's clock, sent once, and what the meter answered. A
  write that failed may have landed all the same. `read_before_at` and
  `read_after_at` are the `collector_at` of the `Alavi.MeterClockRead`s either
  side of it, the second nil when the clock could not be read; the store
  refuses a write whose reads are not in its batch, so all are handed to the
  sink in one `Alavi.Sink.record/2`.

  `:outcome_not_kept` is a write recorded only later, from what was kept on
  disk before it was sent (`Alavi.ClockPass.Unrecorded`): the collector
  stopped, or the sink refused it. What the meter answered is not known.
  """

  alias Alavi.{MissedRead, Reading}
  alias Alavi.Modbus.Client

  @enforce_keys [
    :endpoint,
    :unit_id,
    :meter_serial,
    :kind,
    :written,
    :sent_at,
    :outcome,
    :read_before_at,
    :read_after_at
  ]
  defstruct @enforce_keys

  @typedoc """
  `written` is the time as written, in the frame the model's register takes
  (`t:Alavi.Modbus.ClockWrite.frame/0`), not always the meter's own time.
  """
  @type t :: %__MODULE__{
          endpoint: Reading.endpoint(),
          unit_id: 1..247,
          meter_serial: String.t(),
          kind: :adjust | :small_set,
          written: NaiveDateTime.t(),
          sent_at: DateTime.t(),
          outcome: :ok | {:error, Client.write_error() | :outcome_not_kept},
          read_before_at: DateTime.t(),
          read_after_at: DateTime.t() | nil
        }

  # contract: test/alavi/wire_test.exs "MeterClockWrite.to_wire/1"
  @spec to_wire(t()) :: %{String.t() => term()}
  def to_wire(%__MODULE__{} = w) do
    {reason, code, detail} = outcome(w.outcome)

    %{
      "endpoint" => %{"host" => w.endpoint.host, "port" => w.endpoint.port},
      "unit_id" => w.unit_id,
      "meter_serial" => w.meter_serial,
      "kind" => Atom.to_string(w.kind),
      "written" => NaiveDateTime.to_iso8601(w.written),
      "sent_at" => DateTime.to_iso8601(w.sent_at),
      "reason" => reason,
      "exception_code" => code,
      "detail" => detail,
      "read_before_at" => DateTime.to_iso8601(w.read_before_at),
      "read_after_at" => w.read_after_at && DateTime.to_iso8601(w.read_after_at)
    }
  end

  defp outcome(:ok), do: {nil, nil, nil}
  defp outcome({:error, :echo_mismatch}), do: {"unexpected_response", nil, "echo_mismatch"}
  defp outcome({:error, :outcome_not_kept}), do: {"closed", nil, "outcome_not_kept"}
  defp outcome({:error, error}), do: MissedRead.wire_reason(error)
end
