defmodule Alavi.Live.Maps do
  @moduledoc false
  # contract/live's maps, by profile name, read when alavi compiles: a map
  # that does not parse fails the build, and a host needs no copy of them.

  alias Alavi.Live

  @dir Path.expand("../../../../contract/live", __DIR__)
  @paths @dir |> Path.join("*.json") |> Path.wildcard()
  for path <- @paths, do: @external_resource(path)

  @maps Map.new(@paths, fn path ->
          case path |> File.read!() |> JSON.decode!() |> Live.parse() do
            {:ok, live} -> {live.profile, live}
            {:error, reason} -> raise "#{path}: #{reason}"
          end
        end)

  # A map file added or removed since.
  @doc false
  def __mix_recompile__?, do: @dir |> Path.join("*.json") |> Path.wildcard() != @paths

  # contract: test/alavi/live_test.exs "Maps.fetch/1"
  @spec fetch(String.t()) :: {:ok, Live.t()} | {:error, :no_live_map}
  def fetch(profile) do
    case @maps do
      %{^profile => live} -> {:ok, live}
      _ -> {:error, :no_live_map}
    end
  end
end
