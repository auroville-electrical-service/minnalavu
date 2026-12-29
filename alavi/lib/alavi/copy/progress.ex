defmodule Alavi.Copy.Progress do
  @moduledoc """
  How far each meter's stores have been copied: per store, the meter's stamp
  of the last entry copied and buffered (a load survey's, of its last day
  copied whole). One file per meter serial in one directory,
  `<serial>.copied`, replaced whole (`Alavi.Copy.Replaced`).

  A meter with no file has copied nothing. A file that does not read whole,
  or names another serial, is refused, never read in part.
  """

  alias Alavi.Copy.{Replaced, Stores}

  @format "alavi-copy-progress.v1"
  @suffix ".copied"

  @type t :: %{optional(Stores.store()) => NaiveDateTime.t()}

  @stores %{"history" => :history, "snapshot" => :snapshot, "load_survey" => :load_survey}

  # contract: test/alavi/copy/progress_test.exs "load/2"
  @spec load(Path.t(), String.t()) :: {:ok, t()} | {:error, Replaced.unreadable()}
  def load(dir, serial) do
    with :none <- Replaced.load(path(dir, serial), &parse(&1, serial)), do: {:ok, %{}}
  end

  # contract: test/alavi/copy/progress_test.exs "load/2"
  @doc "Replaces the meter's progress with `progress`, synced before it returns."
  @spec save(Path.t(), String.t(), t()) :: :ok | {:error, {:file, File.posix()}}
  def save(dir, serial, progress),
    do: Replaced.save(path(dir, serial), encode(serial, progress))

  # contract: test/alavi/copy/progress_test.exs "load/2"
  @spec encode(String.t(), t()) :: String.t()
  def encode(serial, progress) do
    stores =
      Map.new(progress, fn {store, at} ->
        {Atom.to_string(store), NaiveDateTime.to_iso8601(at)}
      end)

    JSON.encode!(%{"format" => @format, "meter_serial" => serial, "stores" => stores})
  end

  # contract: test/alavi/copy/progress_test.exs "load/2"
  @spec parse(binary(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(text, serial) do
    case JSON.decode(text) do
      {:ok, %{"format" => @format, "meter_serial" => ^serial, "stores" => %{} = stores} = json}
      when map_size(json) == 3 ->
        stores(stores)

      {:ok, %{"format" => @format, "meter_serial" => other}} ->
        {:error, "names meter #{inspect(other)}, not #{inspect(serial)}"}

      {:ok, _} ->
        {:error, "not an #{@format} record"}

      {:error, _} ->
        {:error, "not JSON"}
    end
  end

  defp stores(stores) do
    Enum.reduce_while(stores, {:ok, %{}}, fn {name, at}, {:ok, acc} ->
      with {:ok, store} <- Map.fetch(@stores, name),
           true <- is_binary(at),
           {:ok, %NaiveDateTime{} = stamp} <- NaiveDateTime.from_iso8601(at) do
        {:cont, {:ok, Map.put(acc, store, stamp)}}
      else
        _ -> {:halt, {:error, "store #{inspect(name)}: not a store with a meter time"}}
      end
    end)
  end

  # The record names its serial, so two that map to one file name cannot be confused.
  defp path(dir, serial), do: Replaced.path(dir, serial, @suffix)
end
