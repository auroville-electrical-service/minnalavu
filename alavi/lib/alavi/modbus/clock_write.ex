defmodule Alavi.Modbus.ClockWrite do
  @moduledoc """
  The only code that can build a write to a meter's clock, the second of the
  two writes this system makes (the other is `Alavi.Modbus.Selector`). One
  function code 16 write of the two registers of a u32, seconds since the
  model's epoch, in the frame the model takes a written time in, which is
  not always the frame its clock reads in:

  - the 440 reads and takes its local time;
  - the 500 reads its local time but takes a written time as UTC, and adds
    its own UTC offset: a local time written to one read back that offset
    ahead (`.92` unit 10, 2026-12-11). Its writes carry `to` less the
    meter's offset.


  - `adjust/4` writes the clock register the collector reads (`MtrRT`),
    by at most 120 s from the meter's time read just before. The bound is
    ours (ADR 0107): ConfigView says the meter refuses more, but a 500 took
    a 5.5 h step there.
  - `set/3` writes `MtrTimeSet`, a forced set of any size.

  Only the addresses in `allowlist/0`. Each entry's address, word order and
  epoch for `:adjust` are the profile's `meter_clock`, which a test holds
  them to.
  """

  @enforce_keys [:kind, :address, :words, :time]
  defstruct @enforce_keys

  @typedoc "A clock write request, built only by `adjust/3` or `set/2`."
  @opaque t :: %__MODULE__{
            kind: kind(),
            address: 0..0xFFFF,
            words: [0..0xFFFF],
            time: NaiveDateTime.t()
          }

  @typedoc "A profile name, as in `contract/profiles/`."
  @type model :: String.t()
  @type kind :: :adjust | :set
  @type word_order :: :low_first | :high_first
  @typedoc "The frame a model takes a written time in."
  @type frame :: :local | :utc
  @type entry :: %{
          model: model(),
          kind: kind(),
          address: 0..0xFFFF,
          word_order: word_order(),
          epoch: NaiveDateTime.t(),
          frame: frame(),
          source: String.t()
        }
  @type error :: :not_allowed | :out_of_range | :step_too_large
  @type reply_error :: {:exception, 1..255} | :echo_mismatch

  @max_step_s 120

  # PDU address = register number − 40001: `MtrRT` 40174 on both; `MtrTimeSet`
  # 40074 on the 440 and 41872 on the 500.
  @allowlist [
    %{
      model: "elite_440",
      kind: :adjust,
      address: 173,
      word_order: :low_first,
      epoch: ~N[1988-01-01 00:00:00],
      frame: :local,
      source: "elite_440-a"
    },
    %{
      model: "elite_440",
      kind: :set,
      address: 73,
      word_order: :low_first,
      epoch: ~N[1988-01-01 00:00:00],
      frame: :local,
      source: "elite_440-a"
    },
    %{
      model: "elite_500",
      kind: :adjust,
      address: 173,
      word_order: :high_first,
      epoch: ~N[2000-01-01 00:00:00],
      frame: :utc,
      source: "elite_500-a"
    },
    %{
      model: "elite_500",
      kind: :set,
      address: 1871,
      word_order: :high_first,
      epoch: ~N[2000-01-01 00:00:00],
      frame: :utc,
      source: "elite_500-a"
    }
  ]

  # contract: test/alavi/modbus/clock_write_test.exs "allowlist/0"
  @spec allowlist() :: [entry()]
  def allowlist, do: @allowlist

  @doc "The largest step `adjust/3` builds, in seconds."
  @spec max_step_s() :: pos_integer()
  def max_step_s, do: @max_step_s

  # contract: test/alavi/modbus/clock_write_test.exs "adjust/4"
  @doc """
  A write of `to` to the clock a meter of `model` read as `meter_time`, both
  in the meter's own frame, local time `zone_offset_s` ahead of UTC.
  Fractions of a second in `to` are dropped.
  """
  @spec adjust(model(), NaiveDateTime.t(), NaiveDateTime.t(), integer()) ::
          {:ok, t()} | {:error, error()}
  def adjust(model, meter_time, to, zone_offset_s) do
    with {:ok, entry} <- entry(model, :adjust),
         :ok <- within_step(meter_time, to),
         do: build(entry, to, zone_offset_s)
  end

  # contract: test/alavi/modbus/clock_write_test.exs "set/3"
  @doc """
  A forced set of a `model` meter's clock to `to`, in the meter's own frame,
  local time `zone_offset_s` ahead of UTC.
  """
  @spec set(model(), NaiveDateTime.t(), integer()) :: {:ok, t()} | {:error, error()}
  def set(model, to, zone_offset_s) do
    with {:ok, entry} <- entry(model, :set), do: build(entry, to, zone_offset_s)
  end

  defp entry(model, kind) do
    case Enum.find(@allowlist, &(&1.model == model and &1.kind == kind)) do
      nil -> {:error, :not_allowed}
      entry -> {:ok, entry}
    end
  end

  defp within_step(meter_time, to) do
    if abs(NaiveDateTime.diff(to, meter_time, :millisecond)) <= @max_step_s * 1000,
      do: :ok,
      else: {:error, :step_too_large}
  end

  defp build(entry, to, zone_offset_s) do
    to = NaiveDateTime.truncate(to, :second)
    seconds = NaiveDateTime.diff(written(entry.frame, to, zone_offset_s), entry.epoch, :second)

    if seconds in 0..0xFFFF_FFFF do
      high = div(seconds, 0x10000)
      low = rem(seconds, 0x10000)

      {:ok,
       %__MODULE__{
         kind: entry.kind,
         address: entry.address,
         words: if(entry.word_order == :low_first, do: [low, high], else: [high, low]),
         time: to
       }}
    else
      {:error, :out_of_range}
    end
  end

  defp written(:local, to, _zone_offset_s), do: to
  defp written(:utc, to, zone_offset_s), do: NaiveDateTime.add(to, -zone_offset_s)

  @spec kind(t()) :: kind()
  def kind(%__MODULE__{kind: kind}), do: kind

  @doc "The time the write carries, to the second, in the meter's frame."
  @spec time(t()) :: NaiveDateTime.t()
  def time(%__MODULE__{time: time}), do: time

  @spec function_code(t()) :: 16
  def function_code(%__MODULE__{}), do: 16

  @spec bytes(t()) :: binary()
  def bytes(%__MODULE__{address: address, words: [first, second]}),
    do: <<16, address::16, 2::16, 4, first::16, second::16>>

  # contract: test/alavi/modbus/clock_write_test.exs "parse_reply/2"
  @spec parse_reply(t(), binary()) :: :ok | {:error, reply_error()}
  def parse_reply(%__MODULE__{address: address}, reply) do
    case reply do
      <<0x90, code>> when code > 0 -> {:error, {:exception, code}}
      <<16, ^address::16, 2::16>> -> :ok
      _ -> {:error, :echo_mismatch}
    end
  end
end
