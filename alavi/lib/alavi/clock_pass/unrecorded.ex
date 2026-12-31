defmodule Alavi.ClockPass.Unrecorded do
  @moduledoc """
  A clock write kept on disk from just before it is sent until the sink has
  it, with the read it was built from, so that a collector that stops between
  the two still records it. One file per endpoint, `<host>_<port>.write`.
  """

  alias Alavi.Copy.Replaced
  alias Alavi.{MeterClockRead, MeterClockWrite}

  @format "alavi-clock-write.v1"
  @suffix ".write"
  @kinds %{"adjust" => :adjust, "small_set" => :small_set}

  @type endpoint :: %{host: String.t(), port: :inet.port_number()}

  # contract: test/alavi/clock_pass/unrecorded_test.exs "load/2"
  @doc "The read before the write, and the write, its outcome `:outcome_not_kept` and no read after."
  @spec load(Path.t(), endpoint()) ::
          {:ok, {MeterClockRead.t(), MeterClockWrite.t()}}
          | :none
          | {:error, Replaced.unreadable()}
  def load(dir, endpoint), do: Replaced.load(path(dir, endpoint), &parse(&1, endpoint))

  # contract: test/alavi/clock_pass/unrecorded_test.exs "load/2"
  @doc "Synced before it returns."
  @spec save(Path.t(), MeterClockRead.t(), MeterClockWrite.t()) ::
          :ok | {:error, {:file, File.posix()}}
  def save(dir, %MeterClockRead{} = before, %MeterClockWrite{} = write) do
    record = %{
      "format" => @format,
      "read_before" => MeterClockRead.to_wire(before),
      "kind" => Atom.to_string(write.kind),
      "written" => NaiveDateTime.to_iso8601(write.written),
      "sent_at" => DateTime.to_iso8601(write.sent_at)
    }

    Replaced.save(path(dir, write.endpoint), JSON.encode!(record))
  end

  # contract: test/alavi/clock_pass/unrecorded_test.exs "load/2"
  @spec clear(Path.t(), endpoint()) :: :ok | {:error, {:file, File.posix()}}
  def clear(dir, endpoint) do
    case File.rm(path(dir, endpoint)) do
      ok when ok in [:ok, {:error, :enoent}] -> :ok
      {:error, reason} -> {:error, {:file, reason}}
    end
  end

  defp parse(text, %{host: host, port: port} = endpoint) do
    case JSON.decode(text) do
      {:ok,
       %{
         "format" => @format,
         "read_before" => %{"endpoint" => %{"host" => ^host, "port" => ^port}} = before,
         "kind" => kind,
         "written" => written,
         "sent_at" => sent_at
       }}
      when is_map_key(@kinds, kind) ->
        events(before, @kinds[kind], written, sent_at, endpoint)

      {:ok, _} ->
        {:error, "not an #{@format} record of #{host}:#{port}"}

      {:error, _} ->
        {:error, "not JSON"}
    end
  end

  defp events(before, kind, written, sent_at, endpoint) do
    with {:ok, read} <- read(before, endpoint),
         {:ok, written} <- naive(written),
         {:ok, sent_at} <- utc(sent_at) do
      {:ok,
       {read,
        %MeterClockWrite{
          endpoint: endpoint,
          unit_id: read.unit_id,
          meter_serial: read.meter_serial,
          kind: kind,
          written: written,
          sent_at: sent_at,
          outcome: {:error, :outcome_not_kept},
          read_before_at: read.collector_at,
          read_after_at: nil
        }}}
    end
  end

  defp read(
         %{
           "unit_id" => unit_id,
           "meter_serial" => serial,
           "profile" => profile,
           "profile_version" => version,
           "meter_time" => meter_time,
           "collector_at" => collector_at
         },
         endpoint
       )
       when unit_id in 1..247 and is_binary(serial) and is_binary(profile) and is_integer(version) do
    with {:ok, meter_time} <- naive(meter_time),
         {:ok, collector_at} <- utc(collector_at) do
      {:ok,
       %MeterClockRead{
         endpoint: endpoint,
         unit_id: unit_id,
         meter_serial: serial,
         profile: profile,
         profile_version: version,
         meter_time: meter_time,
         collector_at: collector_at
       }}
    end
  end

  defp read(_json, _endpoint), do: {:error, "its read before the write is not whole"}

  defp naive(text) when is_binary(text) do
    with {:error, _} <- NaiveDateTime.from_iso8601(text),
         do: {:error, "#{inspect(text)} is not a time"}
  end

  defp naive(other), do: {:error, "#{inspect(other)} is not a time"}

  defp utc(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, 0} -> {:ok, at}
      _ -> {:error, "#{inspect(text)} is not a UTC time"}
    end
  end

  defp utc(other), do: {:error, "#{inspect(other)} is not a UTC time"}

  defp path(dir, %{host: host, port: port}), do: Replaced.path(dir, "#{host}_#{port}", @suffix)
end
