defmodule Alavi.LiveTest do
  use ExUnit.Case, async: true

  alias Alavi.{Live, Profile}
  alias Alavi.Live.Maps

  @contract Path.expand("../../../contract", __DIR__)

  defp json(name \\ "elite_440"),
    do: @contract |> Path.join("live/#{name}.json") |> File.read!() |> JSON.decode!()

  defp live!(name) do
    {:ok, live} = Maps.fetch(name)
    live
  end

  defp entry(live, key), do: Enum.find(live.setup, &(&1.key == key))

  describe "Maps.fetch/1" do
    test "every contract profile has a live map, whose blocks hold its meter clock" do
      {:ok, profiles} = Profile.load_dir(Path.join(@contract, "profiles"))
      assert map_size(profiles) == 2

      for {name, profile} <- profiles do
        clock = profile.meter_clock.address
        first_block = name |> live!() |> Live.blocks(nil) |> hd()
        assert first_block.table == :holding
        assert clock >= first_block.address, name
        assert clock + 2 <= first_block.address + first_block.count, name
      end
    end

    test "a profile without one is refused" do
      assert Maps.fetch("elite_999") == {:error, :no_live_map}
    end
  end

  describe "parse/1" do
    test "a register outside every block, or across the edge of one, is refused" do
      for address <- [98, 194, 199] do
        bad = put_in(json(), ["registers", Access.at(0), "address"], address)
        assert Live.parse(bad) == {:error, "register voltage_l1 is not within one block"}
      end
    end

    test "each malformed entry is refused, saying where" do
      for {path, value, message} <- [
            {["schema_version"], 2, "schema_version 1"},
            {["registers", Access.at(1), "key"], "voltage_l1", "appears more than once"},
            {["registers", Access.at(0), "unit"], "mV", "registers[0]: unit"},
            {["registers", Access.at(0), "type"], "u16", "registers[0]: type"},
            {["registers", Access.at(0), "source"], "other", ~s("other" is not in sources)},
            {["registers", Access.at(0), "verified_on_device"], true, "verified_on_device"},
            {["setup", Access.at(0), "table"], "coil", "setup[0]: table"},
            {["setup", Access.at(0), "word_order"], "low_first", "a u16 has none"},
            {["setup", Access.at(0), "unit"], "V", "not both"},
            {["setup", Access.at(0), "names"], %{"x" => "HT"}, "integer code"},
            {["setup", Access.at(0), "names"], %{}, "non-empty"},
            {["blocks", Access.at(0), "count"], 126, "blocks[0]: count"},
            {["power_unit", "part"], "high_byte", "part must be one of"},
            {["power_unit"], nil, "power_unit must be an object"},
            {["extra"], 1, "unknown field(s) extra"}
          ] do
        assert {:error, reason} = json() |> put_in(path, value) |> Live.parse()
        assert reason =~ message
      end
    end
  end

  describe "power_unit/2" do
    test "a 440's is the low byte, whatever the energy unit beside it, and may be absent" do
      live = live!("elite_440")
      assert Live.power_unit(live, {:ok, [0x0101]}) == :ok
      assert Live.power_unit(live, {:ok, [0x0001]}) == :ok
      assert {:mismatch, "power unit code 2" <> _} = Live.power_unit(live, {:ok, [0x0102]})
      assert Live.power_unit(live, {:error, {:exception, 2}}) == :ok
      assert Live.power_unit(live, {:error, {:exception, 3}}) == {:error, {:exception, 3}}
    end

    test "a 500's is a whole word, and must be there" do
      live = live!("elite_500")
      assert Live.power_unit(live, {:ok, [3]}) == :ok
      assert {:mismatch, _} = Live.power_unit(live, {:ok, [0x0103]})
      assert Live.power_unit(live, {:error, {:exception, 2}}) == {:error, {:exception, 2}}
    end
  end

  describe "blocks/2" do
    test "a 440's averages are read only from software M3X2G07 on" do
      live = live!("elite_440")
      addresses = fn software -> live |> Live.blocks(software) |> Enum.map(& &1.address) end
      assert addresses.("M3X2G07") == [99, 195]
      assert addresses.("M3X2G09") == [99, 195]
      assert addresses.("M3X2G05") == [99]
      assert addresses.(nil) == [99]
    end
  end

  describe "setup_value/2" do
    test "a code comes with its name, or none if the map has none for it" do
      wiring = "elite_440" |> live!() |> entry("wiring")
      assert Live.setup_value(wiring, [3]) == {3, "LT 3-phase 4-wire"}
      assert Live.setup_value(wiring, [9]) == {9, nil}
      wiring = "elite_500" |> live!() |> entry("wiring")
      assert Live.setup_value(wiring, [0, 5]) == {5, "LV 3 CT"}
    end

    test "a ratio is a number in its own type and word order" do
      # 11000 = 0x2AF8; 11000.0 as an f32 is 0x462BE000.
      voltage = "elite_440" |> live!() |> entry("primary_voltage")
      assert Live.setup_value(voltage, [0, 0x2AF8]) == Decimal.new(11_000)
      voltage = "elite_500" |> live!() |> entry("primary_voltage")
      assert Decimal.equal?(Live.setup_value(voltage, [0xE000, 0x462B]), 11_000)
      assert Live.setup_value(voltage, [0, 0x7FC0]) == nil
    end
  end

  describe "values/2" do
    test "each value comes from its own address; a NaN, or a block not read, has none" do
      # 231.5 is 0x43678000, -0.5 is 0xBF000000.
      words = %{99 => 0x8000, 100 => 0x4367, 101 => 0, 102 => 0x7FC0, 103 => 0, 104 => 0xBF00}
      values = Live.values(live!("elite_440"), words)
      assert map_size(values) == 49
      assert values["voltage_l1"] == Decimal.new("231.5")
      assert values["voltage_l2"] == nil
      assert values["voltage_l3"] == Decimal.new("-0.5")
      assert values["voltage_line_average"] == nil
    end
  end
end
