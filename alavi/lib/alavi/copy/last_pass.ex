defmodule Alavi.Copy.LastPass do
  @moduledoc """
  When an endpoint's last whole copy pass ended, by the collector's local
  clock, and the units and profile versions it covered: kept on disk so that a
  poller started again does not copy a second time in one window. One file per
  endpoint, `<host>_<port>.pass`, beside the meters' progress
  (`Alavi.Copy.Progress`) and replaced the same way (`Alavi.Copy.Replaced`).

  A file that cannot be used costs one more pass, never a copy missed.
  """

  require Logger

  alias Alavi.Config.Meter
  alias Alavi.Copy.Replaced

  @format "alavi-copy-pass.v1"
  @suffix ".pass"

  @type endpoint :: %{host: String.t(), port: :inet.port_number()}

  # contract: test/alavi/copy/last_pass_test.exs "ended_at/4"
  @doc """
  When the last pass over exactly these `meters` ended, or nil: none kept, one
  of other units or profile versions, one later than the local time `now` (the
  clock was set back, and would hold off every copy until it caught up), or a
  file that does not read whole, which is logged.
  """
  @spec ended_at(Path.t(), endpoint(), [Meter.t()], NaiveDateTime.t()) :: NaiveDateTime.t() | nil
  def ended_at(dir, endpoint, meters, now) do
    covered = covered(meters)

    case Replaced.load(path(dir, endpoint), &parse(&1, endpoint)) do
      {:ok, {at, ^covered}} ->
        unless NaiveDateTime.after?(at, now), do: at

      {:ok, _other_meters} ->
        nil

      :none ->
        nil

      {:error, {:unreadable, path, why}} ->
        Logger.warning(
          "alavi copies: #{path} does not read (#{why}); ignored, its endpoint copied once more"
        )

        nil
    end
  end

  # contract: test/alavi/copy/last_pass_test.exs "ended_at/4"
  @doc "A pass over `meters` ended at the local time `at`, with nothing left to copy again."
  @spec save(Path.t(), endpoint(), [Meter.t()], NaiveDateTime.t()) ::
          :ok | {:error, {:file, File.posix()}}
  def save(dir, endpoint, meters, at) do
    record = %{
      "format" => @format,
      "endpoint" => endpoint_json(endpoint),
      "ended_at_local" => NaiveDateTime.to_iso8601(at),
      "meters" => covered(meters)
    }

    Replaced.save(path(dir, endpoint), JSON.encode!(record))
  end

  # In the file's own form, so that what was read compares as it is.
  defp covered(meters) do
    meters
    |> Enum.sort_by(& &1.unit_id)
    |> Enum.map(fn %Meter{unit_id: unit, profile: profile} ->
      %{"unit_id" => unit, "profile" => profile.name, "profile_version" => profile.version}
    end)
  end

  defp parse(text, endpoint) do
    expected = endpoint_json(endpoint)

    case JSON.decode(text) do
      {:ok, %{"format" => @format, "endpoint" => ^expected} = json} ->
        pass(json)

      {:ok, %{"format" => @format, "endpoint" => other}} ->
        {:error, "names endpoint #{inspect(other)}, not #{inspect(expected)}"}

      {:ok, _} ->
        {:error, "not an #{@format} record"}

      {:error, _} ->
        {:error, "not JSON"}
    end
  end

  defp pass(%{"ended_at_local" => at, "meters" => meters})
       when is_binary(at) and is_list(meters) do
    case NaiveDateTime.from_iso8601(at) do
      {:ok, at} -> {:ok, {at, meters}}
      {:error, _} -> {:error, "ended_at_local #{inspect(at)} is not a local time"}
    end
  end

  defp pass(_json), do: {:error, "no ended_at_local time and meters"}

  defp endpoint_json(%{host: host, port: port}), do: %{"host" => host, "port" => port}

  defp path(dir, %{host: host, port: port}), do: Replaced.path(dir, "#{host}_#{port}", @suffix)
end
