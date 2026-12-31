defmodule Alavi.Config.Endpoint do
  @moduledoc """
  One IP endpoint in front of an RS-485 chain, and how to poll it; the fields
  are described in `contract/config/config.v1.schema.json`. `max_timeouts` is
  nil for RTU over TCP, and `trailing_crc` false. `adjust_clocks` is never true with
  `polled_by_other_system`. `probe` is the units with no profile, and
  `probe_profiles` every loaded profile with an identity section, by name,
  whose identity reads a probe makes; none when nothing is probed.
  """

  alias Alavi.Config.{Fields, Meter, Schema}
  alias Alavi.Modbus.Framing
  alias Alavi.Profile
  alias Alavi.Profile.Identity

  @enforce_keys [
    :host,
    :port,
    :framing,
    :polled_by_other_system,
    :timeout_ms,
    :max_timeouts,
    :retries,
    :busy_backoff_ms,
    :reconnect_backoff_ms,
    :copy,
    :trailing_crc,
    :adjust_clocks,
    :meters,
    :probe,
    :probe_profiles
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          host: String.t(),
          port: :inet.port_number(),
          framing: Framing.t(),
          polled_by_other_system: boolean(),
          timeout_ms: pos_integer(),
          max_timeouts: pos_integer() | nil,
          retries: non_neg_integer(),
          busy_backoff_ms: non_neg_integer(),
          reconnect_backoff_ms: %{min: pos_integer(), max: pos_integer()},
          copy: boolean(),
          trailing_crc: boolean(),
          adjust_clocks: boolean(),
          meters: [Meter.t()],
          probe: [1..247],
          probe_profiles: [Profile.t()]
        }

  @path ["endpoints"]
  @fields Schema.fields(@path)
  @framings %{"tcp" => :tcp, "rtu_over_tcp" => :rtu_over_tcp}
  @host Schema.pattern(@path ++ ["host"])
  @host_rule "an address or name without spaces or control characters"
  @port Schema.range(@path ++ ["port"])
  @max_timeouts Schema.range(@path ++ ["max_timeouts"])
  @timeout Schema.range(@path ++ ["timeout_ms"])
  @retries Schema.range(@path ++ ["retries"])
  @busy Schema.range(@path ++ ["busy_backoff_ms"])
  @backoff_fields Schema.fields(@path ++ ["reconnect_backoff_ms"])
  @backoff_min Schema.range(@path ++ ["reconnect_backoff_ms", "min"])
  @backoff_max Schema.range(@path ++ ["reconnect_backoff_ms", "max"])
  @interval Schema.range(@path ++ ["interval_ms"])
  @retry Schema.range(@path ++ ["retry_ms"])
  @unit Schema.range(@path ++ ["meters", "unit_id"])

  # contract: test/alavi/config_test.exs "parse/2"
  @doc false
  @spec parse(term(), %{String.t() => Profile.t()}) :: {:ok, t()} | {:error, String.t()}
  def parse(entry, profiles) when is_map(entry) do
    with :ok <- Fields.only(entry, @fields),
         {:ok, host} <- Fields.matching(entry, "host", @host, @host_rule),
         {:ok, port} <- Fields.integer(entry, "port", @port),
         {:ok, framing} <- Fields.lookup(entry, "framing", @framings),
         {:ok, max_timeouts} <- max_timeouts(entry, framing),
         {:ok, trailing_crc} <- trailing_crc(entry, framing),
         {:ok, other} <- Fields.boolean(entry, "polled_by_other_system"),
         {:ok, adjust_clocks} <- adjust_clocks(entry, other),
         {:ok, timeout} <- Fields.integer(entry, "timeout_ms", @timeout),
         {:ok, retries} <- Fields.integer(entry, "retries", @retries),
         {:ok, busy} <- Fields.integer(entry, "busy_backoff_ms", @busy),
         {:ok, backoff} <- backoff(entry),
         {:ok, interval} <- Fields.interval(entry, "interval_ms", @interval),
         {:ok, retry} <- Fields.integer(entry, "retry_ms", @retry),
         {:ok, copy} <- Fields.boolean(entry, "copy"),
         {:ok, meters} <- meters(entry, %{interval_ms: interval, retry_ms: retry}, profiles),
         :ok <- Fields.unique(meters, & &1.unit_id, "unit_id"),
         {:ok, probe} <- probe(entry, meters) do
      {:ok,
       %__MODULE__{
         host: host,
         port: port,
         framing: framing,
         polled_by_other_system: other,
         timeout_ms: timeout,
         max_timeouts: max_timeouts,
         retries: retries,
         busy_backoff_ms: busy,
         reconnect_backoff_ms: backoff,
         copy: copy,
         trailing_crc: trailing_crc,
         adjust_clocks: adjust_clocks,
         meters: meters,
         probe: probe,
         probe_profiles: probe_profiles(probe, profiles)
       }}
    end
  end

  def parse(_entry, _profiles), do: {:error, "endpoint entry is not an object"}

  # An endpoint may have no meters when it probes units.
  defp meters(%{"meters" => [], "probe" => _}, _endpoint, _profiles), do: {:ok, []}

  defp meters(entry, endpoint, profiles),
    do: Fields.each(entry, "meters", &Meter.parse(&1, endpoint, profiles))

  defp probe(entry, _meters) when not is_map_key(entry, "probe"), do: {:ok, []}

  defp probe(%{"probe" => [_ | _] = units}, meters) do
    polled = MapSet.new(meters, & &1.unit_id)

    cond do
      not Enum.all?(units, &(is_integer(&1) and &1 in @unit)) ->
        {:error, "probe must list unit IDs, integers from #{@unit.first} to #{@unit.last}"}

      Enum.any?(units, &(&1 in polled)) ->
        {:error,
         "probe: unit #{Enum.find(units, &(&1 in polled))} is also a meter; a unit is probed " <>
           "or polled, not both"}

      true ->
        with :ok <- Fields.unique(units, & &1, "probed unit"), do: {:ok, units}
    end
  end

  defp probe(_entry, _meters), do: {:error, "probe must be a non-empty list of unit IDs"}

  defp probe_profiles([], _profiles), do: []

  defp probe_profiles(_probe, profiles) do
    profiles
    |> Map.values()
    |> Enum.reject(&Identity.empty?(&1.identity))
    |> Enum.sort_by(& &1.name)
  end

  defp max_timeouts(entry, :tcp), do: Fields.integer(entry, "max_timeouts", @max_timeouts)

  defp max_timeouts(entry, :rtu_over_tcp) when is_map_key(entry, "max_timeouts"),
    do: {:error, "max_timeouts applies only to framing tcp; RTU over TCP closes on every timeout"}

  defp max_timeouts(_entry, :rtu_over_tcp), do: {:ok, nil}

  defp trailing_crc(%{"trailing_crc" => true}, :tcp), do: {:ok, true}
  defp trailing_crc(entry, _framing) when not is_map_key(entry, "trailing_crc"), do: {:ok, false}
  defp trailing_crc(_entry, :tcp), do: {:error, "trailing_crc must be true, or left out"}

  defp trailing_crc(_entry, :rtu_over_tcp),
    do: {:error, "trailing_crc applies only to framing tcp; an RTU frame carries its own CRC"}

  defp adjust_clocks(entry, _other) when not is_map_key(entry, "adjust_clocks"), do: {:ok, false}
  defp adjust_clocks(%{"adjust_clocks" => true}, false), do: {:ok, true}

  defp adjust_clocks(%{"adjust_clocks" => true}, true),
    do: {:error, "adjust_clocks is not allowed on an endpoint another system polls"}

  defp adjust_clocks(_entry, _other), do: {:error, "adjust_clocks must be true, or left out"}

  defp backoff(entry) do
    with {:ok, %{} = b} <- Map.fetch(entry, "reconnect_backoff_ms"),
         :ok <- Fields.only(b, @backoff_fields),
         {:ok, min} <- Fields.integer(b, "min", @backoff_min),
         {:ok, max} <-
           Fields.integer(b, "max", max(min, @backoff_max.first)..@backoff_max.last//1) do
      {:ok, %{min: min, max: max}}
    else
      {:error, reason} -> {:error, "reconnect_backoff_ms: #{reason}"}
      _ -> {:error, "reconnect_backoff_ms must be an object with min and max"}
    end
  end
end
