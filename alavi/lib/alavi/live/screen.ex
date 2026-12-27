defmodule Alavi.Live.Screen do
  @decimals 4

  @moduledoc """
  A `Alavi.Live.Sample` laid out as ConfigView's Instantaneous Values screen
  shows it, so that an operator can hold the two side by side: its rows and
  labels, signs as read, #{@decimals} decimals, its default, and `-` for a
  value the meter gave as not a number.

  Where ConfigView puts an average in a small table of its own (the 440),
  it is a column here, as on the 500. Values of the map that ConfigView's
  screen does not show are not shown.
  """

  alias Alavi.Live.Sample

  @typedoc "A text to show; nil for a cell the model has no value for."
  @type cell :: String.t() | nil
  @type table :: %{title: String.t(), columns: [String.t()], rows: [{String.t(), [cell()]}]}
  @type t :: %{meter: [{String.t(), String.t()}], tables: [table()]}

  @layout [
    {"Voltage", ["L1-L2", "L2-L3", "L3-L1", "V(Avg)"],
     [
       {"Line Voltage (V)",
        ~w(voltage_l1_l2 voltage_l2_l3 voltage_l3_l1) ++ ["voltage_line_average"]},
       {"Phase Angle (°)", ~w(phase_angle_l1_l2 phase_angle_l2_l3 phase_angle_l3_l1)}
     ]},
    {"Voltage", ["L1", "L2", "L3", "V(Avg)"],
     [
       {"Phase Voltage (V)", ~w(voltage_l1 voltage_l2 voltage_l3 voltage_average)},
       {"Power Factor", ~w(power_factor_l1 power_factor_l2 power_factor_l3 power_factor_average)},
       {"Angle between Vph-Iph (°)",
        ~w(voltage_current_angle_l1 voltage_current_angle_l2 voltage_current_angle_l3)}
     ]},
    {"Current", ["L1", "L2", "L3", "L(Avg)", "L(N)"],
     [
       {"Line Current (A)", ~w(current_l1 current_l2 current_l3 current_average current_neutral)},
       {"Active Current (A)",
        ~w(active_current_l1 active_current_l2 active_current_l3 active_current_average)},
       {"Reactive Current (A)",
        ~w(reactive_current_l1 reactive_current_l2 reactive_current_l3 reactive_current_average)}
     ]},
    {"Power", ["L1", "L2", "L3", "L(Total)"],
     [
       {"Active Power (kW)",
        ~w(active_power_l1 active_power_l2 active_power_l3 active_power_total)},
       {"Reactive Power (kVAr)",
        ~w(reactive_power_l1 reactive_power_l2 reactive_power_l3 reactive_power_total)},
       {"Apparent Power (kVA)",
        ~w(apparent_power_l1 apparent_power_l2 apparent_power_l3 apparent_power_total)}
     ]},
    {"THD", ["L1", "L2", "L3"],
     [
       {"Voltage THD (%)", ~w(thd_voltage_l1 thd_voltage_l2 thd_voltage_l3)},
       {"Current THD (%)", ~w(thd_current_l1 thd_current_l2 thd_current_l3)},
       {"Power THD (%)", ~w(thd_power_l1 thd_power_l2 thd_power_l3)}
     ]},
    {"Power factors", ["L1", "L2", "L3", "L(Avg)"],
     [
       {"Displacement Power Factor",
        ~w(displacement_power_factor_l1 displacement_power_factor_l2) ++
          ~w(displacement_power_factor_l3 displacement_power_factor_average)},
       {"Distortion Power Factor",
        ~w(distortion_power_factor_l1 distortion_power_factor_l2) ++
          ~w(distortion_power_factor_l3 distortion_power_factor_average)}
     ]}
  ]

  # A meter on low voltage has no voltage transformer: only its secondary
  # voltage means anything.
  @low_voltage %{"elite_440" => 3, "elite_500" => 5}

  # What ConfigView blanks on a 440 wired 3-phase 3-wire: there is no phase
  # voltage or neutral to measure, and no L2 element. Its 500 app blanks nothing.
  @three_wire {"elite_440", 2}
  @unmeasured ~w(voltage_l1 voltage_l2 voltage_l3 voltage_average current_neutral
                 power_factor_l2 current_l2 active_current_l2 reactive_current_l2
                 active_power_l2 reactive_power_l2 apparent_power_l2
                 thd_voltage_l2 thd_current_l2 thd_power_l2)

  # contract: test/alavi/live/screen_test.exs "new/2"
  @doc "`profile` is the name of the meter's profile."
  @spec new(String.t(), Sample.t()) :: t()
  def new(profile, %Sample{setup: setup} = sample) do
    wiring = with {code, _name} <- setup["wiring"], do: code
    values = sample.values |> measured({profile, wiring}) |> with_angles()

    %{
      meter: meter(sample, values, @low_voltage[profile] == wiring),
      tables: @layout |> Enum.map(&table(&1, values)) |> Enum.reject(&(&1.rows == []))
    }
  end

  defp measured(values, @three_wire),
    do: Map.merge(values, Map.new(@unmeasured, &{&1, nil}))

  defp measured(values, _wiring), do: values

  # The 440 has no register for these; ConfigView computes them so.
  defp with_angles(%{"voltage_current_angle_l1" => _} = values), do: values

  defp with_angles(values) do
    Enum.reduce(~w(l1 l2 l3), values, fn phase, values ->
      angle = angle(values["power_factor_#{phase}"], values["active_current_#{phase}"])
      Map.put(values, "voltage_current_angle_#{phase}", angle)
    end)
  end

  defp angle(nil, _active_current), do: nil

  defp angle(power_factor, active_current) do
    if Decimal.gt?(Decimal.abs(power_factor), 1) do
      nil
    else
      cosine = power_factor |> Decimal.abs() |> Decimal.to_float()
      acute = :math.acos(cosine) * 180 / :math.pi()
      turned = if negative?(active_current), do: acute + 180, else: acute
      if negative?(power_factor), do: 360 - turned, else: turned
    end
  end

  defp negative?(nil), do: false
  defp negative?(value), do: Decimal.lt?(value, 0)

  defp meter(sample, values, low_voltage?) do
    [
      {"Serial Number", sample.serial},
      {"Meter Type", wiring(sample.setup["wiring"])},
      {"Date and Time", meter_time(sample.meter_time)},
      {"Frequency (Hz)", number(values["frequency"])},
      {"PT", voltage_ratio(sample.setup, low_voltage?)},
      {"CT", ratio(sample.setup, "primary_current", "secondary_current", "A")},
      last(values)
    ]
  end

  defp last(%{"rotation_speed" => speed}), do: {"RPM", number(speed)}
  defp last(values), do: {"Meter Temperature (°C)", number(values["temperature"])}

  defp wiring(nil), do: "-"
  defp wiring({code, nil}), do: "unknown (#{code})"
  defp wiring({_code, name}), do: name

  defp meter_time(nil), do: "-"
  defp meter_time(at), do: at |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_string()

  defp voltage_ratio(setup, true), do: plain(setup["secondary_voltage"]) <> "V"
  defp voltage_ratio(setup, false), do: ratio(setup, "primary_voltage", "secondary_voltage", "V")

  defp ratio(setup, primary, secondary, unit),
    do: "#{plain(setup[primary])}/#{plain(setup[secondary])}#{unit}"

  defp plain(nil), do: "-"
  defp plain(value), do: value |> Decimal.normalize() |> Decimal.to_string(:normal)

  # A row, or a table, of which the model has nothing is left out.
  defp table({title, columns, rows}, values) do
    rows =
      for {label, keys} <- rows, Enum.any?(keys, &is_map_key(values, &1)) do
        cells = Enum.map(keys, &cell(values, &1))
        {label(label, values), cells ++ List.duplicate(nil, length(columns) - length(keys))}
      end

    %{title: title, columns: columns, rows: rows}
  end

  # The 500 has two more power factors, and calls this one true.
  defp label("Power Factor", %{"displacement_power_factor_l1" => _}), do: "True Power Factor"
  defp label(label, _values), do: label

  defp cell(values, key) when is_map_key(values, key), do: number(values[key])
  defp cell(_values, _key), do: nil

  defp number(nil), do: "-"
  defp number(%Decimal{} = value), do: value |> as_f32() |> number()

  defp number(value) when is_float(value) do
    case :erlang.float_to_binary(value, decimals: @decimals) do
      "-0.0000" -> "0.0000"
      text -> text
    end
  end

  # The number the meter's 32 bits hold, whose decimals ConfigView prints; the
  # sample's is the shortest that reads back as it.
  defp as_f32(value) do
    <<exact::float-32>> = <<Decimal.to_float(value)::float-32>>
    exact
  end
end
