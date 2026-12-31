defmodule Alavi.ClockPass.UtcOffset do
  @moduledoc """
  What an Elite 500 answered when asked its UTC offset, kept on disk by its
  serial, so that it is asked once: the offset, or its refusal. One file per
  meter, `<serial>.offset`. An operator deletes the file to have it asked
  again.
  """

  alias Alavi.Copy.Replaced

  @format "alavi-utc-offset.v1"
  @suffix ".offset"

  @typedoc "`{:refused, why}`: the meter's own refusal, not a reply that never came."
  @type answer :: {:offset, integer()} | {:refused, String.t()}

  # contract: test/alavi/clock_pass/utc_offset_test.exs "load/2"
  @spec load(Path.t(), String.t()) :: {:ok, answer()} | :none | {:error, Replaced.unreadable()}
  def load(dir, serial), do: Replaced.load(path(dir, serial), &parse(&1, serial))

  # contract: test/alavi/clock_pass/utc_offset_test.exs "load/2"
  @doc "Synced before it returns."
  @spec save(Path.t(), String.t(), answer()) :: :ok | {:error, {:file, File.posix()}}
  def save(dir, serial, answer) do
    record = Map.merge(%{"format" => @format, "meter_serial" => serial}, fields(answer))
    Replaced.save(path(dir, serial), JSON.encode!(record))
  end

  @spec path(Path.t(), String.t()) :: Path.t()
  def path(dir, serial), do: Replaced.path(dir, serial, @suffix)

  defp fields({:offset, seconds}), do: %{"utc_offset_s" => seconds, "refused" => nil}
  defp fields({:refused, why}), do: %{"utc_offset_s" => nil, "refused" => why}

  defp parse(text, serial) do
    case JSON.decode(text) do
      {:ok, %{"format" => @format, "meter_serial" => ^serial} = json} -> answer(json)
      {:ok, _} -> {:error, "not an #{@format} record of #{inspect(serial)}"}
      {:error, _} -> {:error, "not JSON"}
    end
  end

  defp answer(%{"utc_offset_s" => seconds, "refused" => nil}) when is_integer(seconds),
    do: {:ok, {:offset, seconds}}

  defp answer(%{"utc_offset_s" => nil, "refused" => why}) when is_binary(why),
    do: {:ok, {:refused, why}}

  defp answer(_json), do: {:error, "neither an offset nor a refusal"}
end
