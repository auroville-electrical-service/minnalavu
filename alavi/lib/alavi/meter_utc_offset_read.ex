defmodule Alavi.MeterUtcOffsetRead do
  @moduledoc """
  One read of the UTC offset an Elite 500 is set to
  (`Alavi.Modbus.UtcOffsetRead`), and what the meter answered: the offset in
  seconds ahead of UTC, or why there is none.
  """

  alias Alavi.{MissedRead, Reading}
  alias Alavi.Modbus.Client

  @enforce_keys [:endpoint, :unit_id, :meter_serial, :read_at, :outcome]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          endpoint: Reading.endpoint(),
          unit_id: 1..247,
          meter_serial: String.t(),
          read_at: DateTime.t(),
          outcome: {:ok, integer()} | {:error, Client.offset_error()}
        }

  # contract: test/alavi/wire_test.exs "MeterUtcOffsetRead.to_wire/1"
  @spec to_wire(t()) :: %{String.t() => term()}
  def to_wire(%__MODULE__{} = r) do
    {seconds, {reason, code, detail}} = outcome(r.outcome)

    %{
      "endpoint" => %{"host" => r.endpoint.host, "port" => r.endpoint.port},
      "unit_id" => r.unit_id,
      "meter_serial" => r.meter_serial,
      "read_at" => DateTime.to_iso8601(r.read_at),
      "utc_offset_s" => seconds,
      "reason" => reason,
      "exception_code" => code,
      "detail" => detail
    }
  end

  defp outcome({:ok, seconds}), do: {seconds, {nil, nil, nil}}

  defp outcome({:error, {:rejected, code}}),
    do: {nil, {"unexpected_response", nil, "rejected with code #{code}"}}

  defp outcome({:error, error}), do: {nil, MissedRead.wire_reason(error)}
end
