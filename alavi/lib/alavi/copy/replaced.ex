defmodule Alavi.Copy.Replaced do
  @moduledoc """
  A small file replaced whole: `<path>.new` written and synced, then renamed
  over `path`. A rename over an existing file need not be atomic (on Windows
  OTP may delete the old file first), so while a `.new` file exists that reads
  whole, it is the newer, and one that does not was never renamed and is
  passed over.
  """

  require Logger

  @new ".new"

  @type unreadable :: {:unreadable, Path.t(), String.t()}
  @type parse(parsed) :: (binary() -> {:ok, parsed} | {:error, String.t()})

  @doc "Characters of `name` a file name may not hold, on Windows above all, become `_`."
  @spec path(Path.t(), String.t(), String.t()) :: Path.t()
  def path(dir, name, suffix),
    do: Path.join(dir, String.replace(name, ~r/[^A-Za-z0-9.-]/, "_") <> suffix)

  # contract: test/alavi/copy/progress_test.exs "load/2"
  @spec load(Path.t(), parse(parsed)) :: {:ok, parsed} | :none | {:error, unreadable()}
        when parsed: term()
  def load(path, parse) do
    with :none <- read_new(path <> @new, parse), do: read(path, parse)
  end

  # contract: test/alavi/copy/progress_test.exs "load/2"
  @doc "Synced before it returns."
  @spec save(Path.t(), iodata()) :: :ok | {:error, {:file, File.posix()}}
  def save(path, data) do
    with :ok <- file(File.mkdir_p(Path.dirname(path))),
         {:ok, fd} <- file(:file.open(path <> @new, [:write, :binary, :raw])),
         :ok <- written(fd, path <> @new, data) do
      file(:file.rename(path <> @new, path))
    end
  end

  defp read_new(path, parse) do
    with {:ok, text} <- File.read(path),
         {:ok, parsed} <- parse.(text) do
      {:ok, parsed}
    else
      {:error, :enoent} ->
        :none

      {:error, why} ->
        Logger.warning("alavi copies: #{path} does not read whole (#{inspect(why)}); passed over")
        :none
    end
  end

  defp read(path, parse) do
    with {:ok, text} <- File.read(path),
         {:ok, parsed} <- parse.(text) do
      {:ok, parsed}
    else
      {:error, :enoent} -> :none
      {:error, why} -> {:error, {:unreadable, path, format(why)}}
    end
  end

  defp format(why) when is_binary(why), do: why
  defp format(reason), do: reason |> :file.format_error() |> to_string()

  defp written(fd, path, data) do
    with :ok <- :file.write(fd, data),
         :ok <- :file.sync(fd) do
      file(:file.close(fd))
    else
      {:error, reason} ->
        _ = :file.close(fd)
        _ = File.rm(path)
        {:error, {:file, reason}}
    end
  end

  defp file(:ok), do: :ok
  defp file({:ok, fd}), do: {:ok, fd}
  defp file({:error, reason}), do: {:error, {:file, reason}}
end
