defmodule Alavi.ClockPass.ModelStop do
  @moduledoc """
  That no meter of a model is to have its clock written, on any endpoint, and
  why, kept on disk until an operator deletes the file. One file per model,
  `<model>.stop`. One that does not read stops the model too.
  """

  alias Alavi.Copy.Replaced

  @format "alavi-clock-stop.v1"
  @suffix ".stop"

  # contract: test/alavi/clock_pass/model_stop_test.exs "load/2"
  @spec load(Path.t(), String.t()) :: {:ok, String.t()} | :none | {:error, Replaced.unreadable()}
  def load(dir, model), do: Replaced.load(path(dir, model), &parse(&1, model))

  # contract: test/alavi/clock_pass/model_stop_test.exs "load/2"
  @doc "Synced before it returns."
  @spec save(Path.t(), String.t(), String.t()) :: :ok | {:error, {:file, File.posix()}}
  def save(dir, model, why) do
    record = %{"format" => @format, "model" => model, "stopped" => why}
    Replaced.save(path(dir, model), JSON.encode!(record))
  end

  @spec path(Path.t(), String.t()) :: Path.t()
  def path(dir, model), do: Replaced.path(dir, model, @suffix)

  defp parse(text, model) do
    case JSON.decode(text) do
      {:ok, %{"format" => @format, "model" => ^model, "stopped" => why}} when is_binary(why) ->
        {:ok, why}

      {:ok, _} ->
        {:error, "not an #{@format} record of #{model}"}

      {:error, _} ->
        {:error, "not JSON"}
    end
  end
end
