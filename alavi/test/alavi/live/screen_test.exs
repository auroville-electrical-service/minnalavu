defmodule Alavi.Live.ScreenTest do
  use ExUnit.Case, async: true

  alias Alavi.Live.{Maps, Sample, Screen}

  # A sample with every value of the profile's map 1, but for `changes`.
  defp screen(profile, changes \\ %{}, setup \\ %{}) do
    {:ok, live} = Maps.fetch(profile)
    ones = Map.new(live.registers, &{&1.key, Decimal.new(1)})

    ratios = %{
      "wiring" => {1, "4-wire"},
      "primary_voltage" => Decimal.new("11000.0"),
      "secondary_voltage" => Decimal.new(110),
      "primary_current" => Decimal.new(200),
      "secondary_current" => Decimal.new(5)
    }

    Screen.new(profile, %Sample{
      serial: "SIM-1",
      product_code: "CODE",
      setup: Map.merge(ratios, setup),
      at: ~U[2026-12-27 06:00:00Z],
      meter_time: ~N[2026-12-27 11:29:58],
      values: Map.merge(ones, decimals(changes))
    })
  end

  defp decimals(changes), do: Map.new(changes, fn {k, v} -> {k, if(v, do: Decimal.new(v))} end)

  defp row(screen, label) do
    Enum.find_value(screen.tables, fn table ->
      with {_label, cells} <- List.keyfind(table.rows, label, 0), do: cells
    end)
  end

  defp labels(screen), do: for(t <- screen.tables, {label, _cells} <- t.rows, do: label)

  @shared ["Phase Voltage (V)", "Angle between Vph-Iph (°)"] ++
            ["Line Voltage (V)", "Phase Angle (°)", "Line Current (A)", "Active Current (A)"] ++
            ["Reactive Current (A)", "Active Power (kW)", "Reactive Power (kVAr)"] ++
            ["Apparent Power (kVA)", "Voltage THD (%)", "Current THD (%)", "Power THD (%)"]

  describe "new/2" do
    test "has the rows of ConfigView's screen for each model" do
      assert Enum.sort(labels(screen("elite_440"))) == Enum.sort(["Power Factor" | @shared])

      assert Enum.sort(labels(screen("elite_500"))) ==
               Enum.sort(
                 ["True Power Factor", "Displacement Power Factor", "Distortion Power Factor"] ++
                   @shared
               )
    end

    test "every row has a cell for each column" do
      for profile <- ["elite_440", "elite_500"], table <- screen(profile).tables do
        for {label, cells} <- table.rows,
            do: assert(length(cells) == length(table.columns), "#{profile} #{label}")
      end
    end

    test "a model without an average leaves its cell empty; one read as not a number is -" do
      assert row(screen("elite_440"), "Active Current (A)") ==
               ["1.0000", "1.0000", "1.0000", nil, nil]

      s = screen("elite_500", %{"active_current_average" => nil})
      assert row(s, "Active Current (A)") == ["1.0000", "1.0000", "1.0000", "-", nil]
    end

    test "every value of the maps has its place, but the 500's temperature" do
      for {profile, left_out} <- [{"elite_440", []}, {"elite_500", ["temperature"]}] do
        {:ok, live} = Maps.fetch(profile)

        unseen =
          for %{key: key} <- live.registers,
              screen(profile, %{key => "0.5"}) == screen(profile),
              do: key

        assert unseen == left_out
      end
    end

    test "numbers have four decimals of what the meter's 32 bits hold, signs kept" do
      s = screen("elite_440", %{"active_power_l1" => "-12.34567", "active_power_l2" => "2.4E+2"})
      assert ["-12.3457", "240.0000" | _] = row(s, "Active Power (kW)")
      # The f32 nearest 123456.78 is 123456.78125.
      s =
        screen("elite_440", %{"active_power_l1" => "123456.78", "active_power_l2" => "-0.00001"})

      assert ["123456.7813", "0.0000" | _] = row(s, "Active Power (kW)")
    end

    test "the 440's voltage-current angle is computed from the power factor and active current" do
      angle = fn pf, current ->
        "elite_440"
        |> screen(%{"power_factor_l1" => pf, "active_current_l1" => current})
        |> row("Angle between Vph-Iph (°)")
        |> hd()
      end

      assert angle.("0.5", "1") == "60.0000"
      assert angle.("0.5", "-1") == "240.0000"
      assert angle.("-0.5", "1") == "300.0000"
      assert angle.("-0.5", "-1") == "120.0000"
      assert angle.(nil, "1") == "-"
      assert angle.("1.001", "1") == "-"
      assert angle.("0.5", nil) == "60.0000"

      read =
        screen("elite_500", %{"voltage_current_angle_l1" => "33", "power_factor_l1" => "0.5"})

      assert hd(row(read, "Angle between Vph-Iph (°)")) == "33.0000"
    end

    test "a 440 wired 3-wire has no phase voltages, neutral or L2; a 500 so wired shows them" do
      s = screen("elite_440", %{}, %{"wiring" => {2, "3-wire"}})
      assert row(s, "Phase Voltage (V)") == ["-", "-", "-", "-"]
      assert row(s, "Line Current (A)") == ["1.0000", "-", "1.0000", "1.0000", "-"]
      assert row(s, "Angle between Vph-Iph (°)") == ["0.0000", "-", "0.0000", nil]
      assert row(s, "Line Voltage (V)") == ["1.0000", "1.0000", "1.0000", "1.0000"]

      for label <- ["Power Factor", "Active Power (kW)", "Voltage THD (%)"],
          do: assert(["1.0000", "-", "1.0000" | _] = row(s, label))

      s = screen("elite_500", %{}, %{"wiring" => {2, "3-wire"}})
      refute "-" in row(s, "Phase Voltage (V)")
    end

    test "the meter's own line: its ratios, clock and wiring" do
      assert screen("elite_440").meter == [
               {"Serial Number", "SIM-1"},
               {"Meter Type", "4-wire"},
               {"Date and Time", "2026-12-27 11:29:58"},
               {"Frequency (Hz)", "1.0000"},
               {"PT", "11000/110V"},
               {"CT", "200/5A"},
               {"Meter Temperature (°C)", "1.0000"}
             ]

      assert {"RPM", "1.0000"} in screen("elite_500").meter
    end

    test "a meter on low voltage shows its secondary voltage alone, by its model's code" do
      for {profile, code, pt} <- [
            {"elite_440", 3, "110V"},
            {"elite_440", 5, "11000/110V"},
            {"elite_500", 5, "110V"},
            {"elite_500", 3, "11000/110V"}
          ] do
        assert {"PT", pt} in screen(profile, %{}, %{"wiring" => {code, "x"}}).meter
      end
    end

    test "setup the meter does not have is -, and an unnamed wiring code is shown" do
      s = screen("elite_440", %{}, %{"wiring" => nil, "primary_current" => nil})
      assert {"Meter Type", "-"} in s.meter
      assert {"CT", "-/5A"} in s.meter

      assert {"Meter Type", "unknown (9)"} in screen("elite_440", %{}, %{"wiring" => {9, nil}}).meter
    end
  end
end
