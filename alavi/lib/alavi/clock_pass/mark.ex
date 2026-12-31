defmodule Alavi.ClockPass.Mark do
  @moduledoc """
  What the clock pass keeps on disk of one meter, by its serial, so that it
  holds across a restart and a move to another endpoint: the last day its
  clock was written, and why no more writes go to it, if none do. One file per
  meter, `<serial>.clock`. To clear a stop an operator deletes the file.

  A file that cannot be used stops the meter's writes until it is deleted.
  """

  alias Alavi.Copy.Replaced

  @format "alavi-clock-mark.v1"
  @suffix ".clock"

  @enforce_keys [:serial, :day, :stopped]
  defstruct @enforce_keys

  @typedoc "`day` is the date by NTP time, in the collector's zone, whatever its clock said."
  @type t :: %__MODULE__{serial: String.t(), day: Date.t(), stopped: String.t() | nil}

  # contract: test/alavi/clock_pass/mark_test.exs "load/2"
  @spec load(Path.t(), String.t()) :: {:ok, t()} | :none | {:error, Replaced.unreadable()}
  def load(dir, serial), do: Replaced.load(path(dir, serial), &parse(&1, serial))

  # contract: test/alavi/clock_pass/mark_test.exs "load/2"
  @doc "Synced before it returns."
  @spec save(Path.t(), t()) :: :ok | {:error, {:file, File.posix()}}
  def save(dir, %__MODULE__{} = mark) do
    record = %{
      "format" => @format,
      "meter_serial" => mark.serial,
      "day" => Date.to_iso8601(mark.day),
      "stopped" => mark.stopped
    }

    Replaced.save(path(dir, mark.serial), JSON.encode!(record))
  end

  @spec path(Path.t(), String.t()) :: Path.t()
  def path(dir, serial), do: Replaced.path(dir, serial, @suffix)

  defp parse(text, serial) do
    case JSON.decode(text) do
      {:ok, %{"format" => @format, "meter_serial" => ^serial} = json} -> mark(json)
      {:ok, %{"format" => @format}} -> {:error, "names another meter than #{inspect(serial)}"}
      {:ok, _} -> {:error, "not an #{@format} record"}
      {:error, _} -> {:error, "not JSON"}
    end
  end

  defp mark(%{"meter_serial" => serial, "day" => day, "stopped" => stopped})
       when is_binary(day) and (is_binary(stopped) or stopped == nil) do
    case Date.from_iso8601(day) do
      {:ok, day} -> {:ok, %__MODULE__{serial: serial, day: day, stopped: stopped}}
      {:error, _} -> {:error, "day #{inspect(day)} is not a date"}
    end
  end

  defp mark(_json), do: {:error, "no day and stopped"}
end
