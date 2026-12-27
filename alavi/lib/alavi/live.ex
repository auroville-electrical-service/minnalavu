defmodule Alavi.Live do
  @moduledoc """
  What a live view reads of a meter now, parsed from `contract/live/*.json`:
  shown, never stored or sent. Pure: `Alavi.Live.Watch` does the reads.
  """

  alias Alavi.Config.Fields
  alias Alavi.Decode
  alias Alavi.Profile.Register

  @enforce_keys [:profile, :sources, :power_unit, :setup, :blocks, :registers]
  defstruct @enforce_keys

  @type address :: 0..0xFFFF
  @type words :: [0..0xFFFF]
  @type power_unit :: %{
          table: :holding | :input,
          address: address(),
          part: :low_byte | :word,
          expect: 0..0xFFFF,
          absent_ok: boolean(),
          source: Register.source(),
          verified_on_device: Date.t() | nil
        }
  @typedoc "`software_from`: read only on a meter whose software name is that or later, as text."
  @type block :: %{
          table: :holding | :input,
          address: address(),
          count: 1..125,
          software_from: String.t() | nil,
          source: Register.source(),
          verified_on_device: Date.t() | nil
        }
  @typedoc "A live value, in the block that holds it."
  @type register :: %{
          key: String.t(),
          address: address(),
          type: :f32,
          word_order: Register.word_order(),
          unit: String.t(),
          source: Register.source(),
          verified_on_device: Date.t() | nil
        }
  @typedoc "Read once: a quantity with a `unit`, or a code with the `names` of its values."
  @type setup :: %{
          key: String.t(),
          table: :holding | :input,
          address: address(),
          type: :u16 | :u32 | :f32,
          word_order: Register.word_order(),
          unit: String.t() | nil,
          names: %{non_neg_integer() => String.t()} | nil,
          source: Register.source(),
          verified_on_device: Date.t() | nil
        }
  @typedoc "A code read, and its name, nil when the map has none for it."
  @type code :: {non_neg_integer(), String.t() | nil}
  @type t :: %__MODULE__{
          profile: String.t(),
          sources: [Register.source(), ...],
          power_unit: power_unit(),
          setup: [setup(), ...],
          blocks: [block(), ...],
          registers: [register(), ...]
        }

  @fields ~w(schema_version profile sources power_unit setup blocks registers)
  @cited ~w(source verified_on_device)
  @tables %{"holding" => :holding, "input" => :input}
  @parts %{"low_byte" => :low_byte, "word" => :word}
  @word_orders %{"high_first" => :high_first, "low_first" => :low_first}
  @setup_types %{"u16" => :u16, "u32" => :u32, "f32" => :f32}
  @units Map.new(~w(V A kW kvar kVA 1 Hz % deg degC rpm), &{&1, &1})
  @illegal_address {:exception, 2}

  # contract: test/alavi/live_test.exs "parse/1"
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(%{"schema_version" => 1} = json) do
    with :ok <- Fields.only(json, @fields),
         {:ok, profile} <- Fields.string(json, "profile"),
         {:ok, sources} <- Fields.each(json, "sources", &Register.parse_source/1),
         {:ok, power_unit} <- power_unit_entry(json["power_unit"]),
         {:ok, setup} <- Fields.each(json, "setup", &setup/1),
         {:ok, blocks} <- Fields.each(json, "blocks", &block/1),
         {:ok, registers} <- Fields.each(json, "registers", &register/1),
         :ok <- Fields.unique(setup ++ registers, & &1.key, "key"),
         :ok <- covered(registers, blocks),
         :ok <- known_sources(sources, [power_unit | setup] ++ blocks ++ registers) do
      {:ok,
       %__MODULE__{
         profile: profile,
         sources: sources,
         power_unit: power_unit,
         setup: setup,
         blocks: blocks,
         registers: registers
       }}
    end
  end

  def parse(_json), do: {:error, "expected a live map with schema_version 1"}

  # contract: test/alavi/live_test.exs "power_unit/2"
  @doc "Whether a meter that answered so to the power unit read gives its powers in the map's units."
  @spec power_unit(t(), {:ok, words()} | {:error, term()}) ::
          :ok | {:mismatch, String.t()} | {:error, term()}
  def power_unit(%__MODULE__{power_unit: %{absent_ok: true}}, {:error, @illegal_address}), do: :ok
  def power_unit(_live, {:error, _reason} = error), do: error

  def power_unit(%__MODULE__{power_unit: unit}, {:ok, [word]}) do
    code = if unit.part == :low_byte, do: Bitwise.band(word, 0xFF), else: word

    if code == unit.expect,
      do: :ok,
      else:
        {:mismatch,
         "power unit code #{code} at #{unit.table} #{unit.address}, expected #{unit.expect}"}
  end

  @doc "Whether which blocks to read depends on the meter's software name."
  @spec software?(t()) :: boolean()
  def software?(%__MODULE__{blocks: blocks}), do: Enum.any?(blocks, & &1.software_from)

  # contract: test/alavi/live_test.exs "blocks/2"
  @doc "The blocks to read on a meter with this software name, nil when it gave none."
  @spec blocks(t(), String.t() | nil) :: [block()]
  def blocks(%__MODULE__{blocks: blocks}, software) do
    Enum.filter(blocks, fn %{software_from: from} ->
      from == nil or (software != nil and software >= from)
    end)
  end

  # contract: test/alavi/live_test.exs "setup_value/2"
  @doc "A setup register's value: a number, a code, or nil for a NaN."
  @spec setup_value(setup(), words()) :: Decimal.t() | code() | nil
  def setup_value(%{names: nil} = entry, words), do: value(entry, words)

  def setup_value(%{names: names} = entry, words) do
    code = entry |> value(words) |> Decimal.to_integer()
    {code, Map.get(names, code)}
  end

  # contract: test/alavi/live_test.exs "values/2"
  @doc """
  Every register's value from the words read, by address; nil for one that
  reads as not a number, or in a block that was not read.
  """
  @spec values(t(), %{address() => 0..0xFFFF}) :: %{String.t() => Decimal.t() | nil}
  def values(%__MODULE__{registers: registers}, words) do
    Map.new(registers, fn %{key: key, address: address} = register ->
      {key, if(words[address], do: value(register, [words[address], words[address + 1]]))}
    end)
  end

  defp value(%{type: type, word_order: order}, words) do
    case Decode.words(type, order, if(type != :f32, do: 0), words) do
      {:ok, value} -> value
      {:error, :not_finite} -> nil
    end
  end

  defp power_unit_entry(%{} = json) do
    with :ok <- Fields.only(json, ~w(table address part expect absent_ok) ++ @cited),
         {:ok, table} <- Fields.lookup(json, "table", @tables),
         {:ok, part} <- Fields.lookup(json, "part", @parts),
         {:ok, expect} <- Fields.integer(json, "expect", 0..0xFFFF),
         {:ok, absent_ok} <- Fields.boolean(json, "absent_ok") do
      located(json, %{table: table, part: part, expect: expect, absent_ok: absent_ok})
    end
  end

  defp power_unit_entry(_json), do: {:error, "power_unit must be an object"}

  defp setup(%{} = json) do
    with :ok <- Fields.only(json, ~w(key table address type word_order unit names) ++ @cited),
         {:ok, key} <- Fields.string(json, "key"),
         {:ok, table} <- Fields.lookup(json, "table", @tables),
         {:ok, type} <- Fields.lookup(json, "type", @setup_types),
         {:ok, order} <- word_order(json, type),
         {:ok, meaning} <- meaning(json, type) do
      located(json, Map.merge(meaning, %{key: key, table: table, type: type, word_order: order}))
    end
  end

  defp setup(_json), do: {:error, "is not an object"}

  defp block(%{} = json) do
    with :ok <- Fields.only(json, ~w(table address count software_from) ++ @cited),
         {:ok, table} <- Fields.lookup(json, "table", @tables),
         {:ok, count} <- Fields.integer(json, "count", 1..125),
         {:ok, from} <- software_from(json) do
      located(json, %{table: table, count: count, software_from: from})
    end
  end

  defp block(_json), do: {:error, "is not an object"}

  defp register(%{} = json) do
    with :ok <- Fields.only(json, ~w(key address type word_order unit) ++ @cited),
         {:ok, key} <- Fields.string(json, "key"),
         {:ok, type} <- Fields.lookup(json, "type", %{"f32" => :f32}),
         {:ok, order} <- word_order(json, type),
         {:ok, unit} <- Fields.lookup(json, "unit", @units) do
      located(json, %{key: key, type: type, word_order: order, unit: unit})
    end
  end

  defp register(_json), do: {:error, "is not an object"}

  defp located(json, entry) do
    with {:ok, address} <- Fields.integer(json, "address", 0..0xFFFF),
         {:ok, source} <- Register.parse_source(json["source"]),
         {:ok, verified} <- Register.parse_verified(json),
         do:
           {:ok,
            Map.merge(entry, %{address: address, source: source, verified_on_device: verified})}
  end

  defp word_order(json, :u16) do
    if Map.has_key?(json, "word_order"),
      do: {:error, "word_order is for entries of two words: a u16 has none"},
      else: {:ok, :high_first}
  end

  defp word_order(json, _type), do: Fields.lookup(json, "word_order", @word_orders)

  defp meaning(%{"unit" => _, "names" => _}, _type),
    do: {:error, "an entry has a unit or names, not both"}

  defp meaning(%{"names" => %{} = names}, type)
       when type in [:u16, :u32] and map_size(names) > 0 do
    codes = for {code, name} <- names, is_binary(name), do: {Integer.parse(code), name}

    if length(codes) == map_size(names) and Enum.all?(codes, &match?({{_, ""}, _}, &1)),
      do: {:ok, %{unit: nil, names: Map.new(codes, fn {{code, ""}, name} -> {code, name} end)}},
      else: {:error, "names must give a text for each integer code"}
  end

  defp meaning(%{"names" => _}, _type),
    do: {:error, "names must be a non-empty object, on an integer entry"}

  defp meaning(json, _type) do
    with {:ok, unit} <- Fields.lookup(json, "unit", @units), do: {:ok, %{unit: unit, names: nil}}
  end

  defp software_from(json) when is_map_key(json, "software_from"),
    do: Fields.string(json, "software_from")

  defp software_from(_json), do: {:ok, nil}

  defp covered(registers, blocks) do
    case Enum.reject(registers, fn r -> Enum.any?(blocks, &holds?(&1, r.address)) end) do
      [] -> :ok
      [%{key: key} | _] -> {:error, "register #{key} is not within one block"}
    end
  end

  defp holds?(%{address: first, count: count}, address),
    do: address >= first and address + 2 <= first + count

  defp known_sources(sources, entries) do
    case Enum.find(entries, &(&1.source not in sources)) do
      nil -> :ok
      %{source: id} -> {:error, "source #{inspect(id)} is not in sources"}
    end
  end
end
