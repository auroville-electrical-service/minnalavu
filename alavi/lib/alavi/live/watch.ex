defmodule Alavi.Live.Watch do
  @reopen_after 3

  @moduledoc """
  One operator's live view of one meter, as its poller runs it
  (`Alavi.Poller.watch/3`): a step opens the meter (its identity, its power
  unit setting, its software name where a block depends on it, and its setup),
  then each step reads the live blocks. The next step opens the meter again
  after a miss with no reply, or #{@reopen_after} exceptions in a row, so no
  values are shown for a meter whose identity was read before an outage. A
  single exception, which some gateways send every few seconds, is no outage,
  and opening takes seconds of reads.

  A meter that is not what its profile says, or whose powers are in another
  unit than the map gives, ends the watch: its values would be shown wrong.
  """

  alias Alavi.Config.Meter
  alias Alavi.Decode
  alias Alavi.Live
  alias Alavi.Live.Sample
  alias Alavi.Modbus.PDU
  alias Alavi.Profile.{Firmware, Identity}

  @enforce_keys [:ref, :to, :meter, :live, :limits, :started, :kept_at, :phase]
  defstruct @enforce_keys

  @typedoc """
  How often values are read, how long the watch goes on without being kept
  (`keep/2`), and how long it lasts however often it is.
  """
  @type limits :: %{every_ms: pos_integer(), keep_ms: pos_integer(), limit_ms: pos_integer()}
  @typedoc "What opening the meter found, and the misses in a row since."
  @type opened :: %{
          seen: Identity.observed(),
          setup: %{String.t() => Decimal.t() | Live.code() | nil},
          blocks: [Live.block()],
          misses: non_neg_integer()
        }
  @type t :: %__MODULE__{
          ref: reference(),
          to: pid(),
          meter: Meter.t(),
          live: Live.t(),
          limits: limits(),
          started: integer(),
          kept_at: integer(),
          phase: :opening | {:open, opened()} | {:ended, ended()}
        }
  @typedoc """
  `:refused`: not the meter, or the power unit, the maps describe. `:copying`:
  the endpoint's nightly copy began.
  """
  @type ended ::
          :stopped | :not_kept | :limit | :copying | :retiring | {:refused, String.t()}
  @type event :: {:sample, Sample.t()} | {:missed, term(), DateTime.t()}

  @type state :: term()
  @type read :: {1..247, PDU.table(), 0..0xFFFF, 1..125}
  @typedoc """
  The poller's reads. `read` tells a register the meter refused from a meter
  that could not be read.
  """
  @type io :: %{
          identify: (Meter.t(), state() -> {{:ok, Identity.observed()} | tuple(), state()}),
          read: (state(), read() ->
                   {{:ok, [0..0xFFFF]} | {:refused, term()} | {:error, term()}, state()}),
          clock: (-> DateTime.t())
        }

  @spec new(pid(), Meter.t(), Live.t(), limits(), integer()) :: t()
  def new(to, %Meter{} = meter, %Live{} = live, limits, now) do
    %__MODULE__{
      ref: make_ref(),
      to: to,
      meter: meter,
      live: live,
      limits: limits,
      started: now,
      kept_at: now,
      phase: :opening
    }
  end

  @spec keep(t(), integer()) :: t()
  def keep(%__MODULE__{} = watch, now), do: %{watch | kept_at: now}

  # contract: test/alavi/live/watch_test.exs "over/2"
  @doc "Why the watch is over at `now` (monotonic milliseconds), nil while it is not."
  @spec over(t(), integer()) :: ended() | nil
  def over(%__MODULE__{phase: {:ended, why}}, _now), do: why

  def over(%__MODULE__{limits: limits} = watch, now) do
    cond do
      now - watch.started >= limits.limit_ms -> :limit
      now - watch.kept_at >= limits.keep_ms -> :not_kept
      true -> nil
    end
  end

  # contract: test/alavi/live/watch_test.exs "due/4"
  @doc """
  When the step after one that began at `began` and ended at `now` is due:
  at once after opening, a period from the start of a sample, and a period
  from the end of a miss, so that a meter that does not answer leaves the
  endpoint free between tries.
  """
  @spec due(t(), event() | nil, integer(), integer()) :: integer()
  def due(_watch, nil, _began, now), do: now
  def due(%{limits: %{every_ms: ms}}, {:sample, _}, began, now), do: max(began + ms, now)
  def due(%{limits: %{every_ms: ms}}, {:missed, _, _}, _began, now), do: now + ms

  # contract: test/alavi/live/watch_test.exs "Poller.watch/3"
  @doc "The next step, and what it has to tell, if anything."
  @spec step(t(), state(), io()) :: {t(), event() | nil, state()}
  def step(%__MODULE__{phase: :opening} = watch, state, io) do
    case open(watch, state, io) do
      {{:ok, opened}, state} -> {%{watch | phase: {:open, opened}}, nil, state}
      {{:ended, why}, state} -> {%{watch | phase: {:ended, {:refused, why}}}, nil, state}
      {{:error, reason}, state} -> {watch, missed(reason, io), state}
    end
  end

  def step(%__MODULE__{phase: {:open, opened}} = watch, state, io) do
    case blocks(watch, opened.blocks, state, io) do
      {{:ok, words}, state} ->
        watch = %{watch | phase: {:open, %{opened | misses: 0}}}
        {watch, {:sample, sample(watch, opened, words, io)}, state}

      {{:error, reason}, state} ->
        {%{watch | phase: after_miss(opened, reason)}, missed(reason, io), state}
    end
  end

  defp after_miss(%{misses: n} = opened, {:exception, _code}) when n + 1 < @reopen_after,
    do: {:open, %{opened | misses: n + 1}}

  defp after_miss(_opened, _reason), do: :opening

  defp missed(reason, io), do: {:missed, reason, io.clock.()}

  defp open(%{live: live} = watch, state, io) do
    with {{:ok, seen}, state} <- identity(watch, state, io),
         {:ok, state} <- power_unit(watch, state, io),
         {{:ok, software}, state} <- software(watch, state, io),
         {{:ok, setup}, state} <- setup(watch, state, io),
         do:
           {{:ok, %{seen: seen, setup: setup, blocks: Live.blocks(live, software), misses: 0}},
            state}
  end

  defp identity(watch, state, io) do
    case io.identify.(watch.meter, state) do
      {{:ok, seen}, state} -> {{:ok, seen}, state}
      {{:missed, {:profile_mismatch, detail}, _n, _serial}, state} -> {{:ended, detail}, state}
      {{:missed, reason, _n, _serial}, state} -> {{:error, reason}, state}
    end
  end

  defp power_unit(%{live: %{power_unit: unit} = live} = watch, state, io) do
    {result, state} = io.read.(state, {watch.meter.unit_id, unit.table, unit.address, 1})

    case Live.power_unit(live, answered(result)) do
      :ok -> {:ok, state}
      {:mismatch, detail} -> {{:ended, detail}, state}
      {:error, _reason} = error -> {error, state}
    end
  end

  defp software(%{live: live, meter: %{unit_id: unit, profile: profile}}, state, io) do
    if Live.software?(live) and profile.firmware != nil do
      %{table: table, address: address, count: count} = entry = profile.firmware.software

      optional(io.read.(state, {unit, table, address, count}), &software_name(entry, &1))
    else
      {{:ok, nil}, state}
    end
  end

  defp software_name(entry, words) do
    case Firmware.decode(entry, words) do
      {:ok, name} -> name
      {:error, _reason} -> nil
    end
  end

  defp setup(%{live: live, meter: %{unit_id: unit}}, state, io) do
    Enum.reduce_while(live.setup, {{:ok, %{}}, state}, fn entry, {{:ok, setup}, state} ->
      count = if entry.type == :u16, do: 1, else: 2
      read = io.read.(state, {unit, entry.table, entry.address, count})

      case optional(read, &Live.setup_value(entry, &1)) do
        {{:ok, value}, state} -> {:cont, {{:ok, Map.put(setup, entry.key, value)}, state}}
        {{:error, _reason}, _state} = error -> {:halt, error}
      end
    end)
  end

  # A register the meter refuses is one it does not have: no value.
  defp optional({{:ok, words}, state}, decode), do: {{:ok, decode.(words)}, state}
  defp optional({{:refused, _reason}, state}, _decode), do: {{:ok, nil}, state}
  defp optional({{:error, _reason}, _state} = error, _decode), do: error

  defp answered({:refused, reason}), do: {:error, reason}
  defp answered(result), do: result

  defp blocks(%{meter: %{unit_id: unit}}, blocks, state, io) do
    Enum.reduce_while(blocks, {{:ok, %{}}, state}, fn block, {{:ok, acc}, state} ->
      {result, state} = io.read.(state, {unit, block.table, block.address, block.count})

      case answered(result) do
        {:ok, words} -> {:cont, {{:ok, Map.merge(acc, by_address(words, block))}, state}}
        {:error, _reason} = error -> {:halt, {error, state}}
      end
    end)
  end

  defp by_address(words, %{address: first}),
    do: words |> Enum.with_index(first) |> Map.new(fn {word, address} -> {address, word} end)

  defp sample(watch, %{seen: seen, setup: setup}, words, io) do
    %Sample{
      serial: seen.serial,
      product_code: seen.product_code,
      setup: setup,
      at: io.clock.(),
      meter_time: meter_time(watch.meter.profile.meter_clock, words),
      values: Live.values(watch.live, words)
    }
  end

  defp meter_time(%{address: address} = clock, words)
       when is_map_key(words, address) and is_map_key(words, address + 1) do
    {:ok, at} = Decode.Stored.stamp(clock, [words[address], words[address + 1]])
    at
  end

  defp meter_time(_clock, _words), do: nil
end
