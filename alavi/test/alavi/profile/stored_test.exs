defmodule Alavi.Profile.StoredTest do
  use ExUnit.Case, async: true

  alias Alavi.Profile
  alias Alavi.Profile.Stored

  @profiles Path.expand("../../../../contract/profiles", __DIR__)

  defp json(name), do: @profiles |> Path.join("#{name}.json") |> File.read!() |> JSON.decode!()

  defp change(json, path, value), do: put_in(json, Enum.map(path, &access/1), value)

  defp access(i) when is_integer(i), do: Access.at(i)
  defp access(key), do: key

  describe "parse/1" do
    test "each contract profile's stored section and meter clock parse, at PDU addresses" do
      {:ok, p440} = Profile.parse(json("elite_440"))
      {:ok, p500} = Profile.parse(json("elite_500"))

      assert %{address: 173, word_order: :low_first, epoch: ~N[1988-01-01 00:00:00]} =
               p440.meter_clock

      assert %{address: 173, word_order: :high_first, epoch: ~N[2000-01-01 00:00:00]} =
               p500.meter_clock

      assert %{selector: :history, available: 519, mask: %{address: 523, type: :u16}} =
               p440.stored.history

      assert %{mask: nil, available: 899} = p500.stored.history
      assert length(p440.stored.history.registers) == 10
      assert Enum.all?(p440.stored.history.registers, &is_integer(&1.mask_bit))

      assert %{day: :load_survey_day, parameter: :load_survey_parameter, interval: 57} =
               p440.stored.load_survey

      assert %{mask: %{type: :u64, word_order: :high_first}, values: %{per_request: 60}} =
               p500.stored.load_survey

      refute Enum.any?(p500.stored.load_survey.parameters, &(&1.number == 6))

      assert p440.stored.load_survey.requires == []

      assert [
               %{key: "logger_type", address: 5001, value: 2},
               %{key: "energy_storage_type", address: 1844, value: 0}
             ] = p500.stored.load_survey.requires

      assert %{
               stamp: %{word_order: :low_first, epoch: ~N[1988-01-01 00:00:00]},
               mask: %{address: 51, type: :u16},
               registers: [
                 %{key: "active_demand_import", address: 239, stamp_address: 241, mask_bit: 0}
                 | _
               ]
             } = p440.stored.max_demand

      assert %{stamp: %{word_order: :high_first}, mask: nil} = p500.stored.max_demand

      assert Enum.map(p500.stored.max_demand.registers, &{&1.key, &1.unit, &1.kind}) == [
               {"active_demand_import", "kW", :demand},
               {"active_demand_export", "kW", :demand},
               {"apparent_demand_import", "kVA", :demand},
               {"apparent_demand_export", "kVA", :demand}
             ]
    end

    test "a load-survey requirement is a cited u16 with a value, its key used once" do
      path = ["stored", "load_survey", "requires", 0]

      wide = change(json("elite_500"), path ++ ["type"], "u32")
      assert {:error, message} = Profile.parse(wide)
      assert message =~ ~s(type must be "u16")

      large = change(json("elite_500"), path ++ ["value"], 0x10000)
      assert {:error, message} = Profile.parse(large)
      assert message =~ "value"

      twice =
        change(json("elite_500"), ["stored", "load_survey", "requires", 1, "key"], "logger_type")

      assert {:error, message} = Profile.parse(twice)
      assert message =~ "requires key"
    end

    test "a load-survey quantity is never cumulative, and no other store's is per interval" do
      survey =
        change(
          json("elite_440"),
          ["stored", "load_survey", "parameters", 0, "kind"],
          "cumulative"
        )

      assert {:error, message} = Profile.parse(survey)
      assert message =~ "cannot be cumulative"

      history =
        change(json("elite_440"), ["stored", "history", "registers", 0, "kind"], "interval")

      assert {:error, message} = Profile.parse(history)
      assert message =~ "only the load survey is per interval"
    end

    test "a demand is in max_demand and only there, and each names its stamp's address" do
      history =
        change(json("elite_440"), ["stored", "history", "registers", 0, "kind"], "demand")

      assert {:error, message} = Profile.parse(history)
      assert message =~ "only max_demand holds a demand"

      cumulative =
        change(json("elite_500"), ["stored", "max_demand", "registers", 0, "kind"], "cumulative")

      assert {:error, message} = Profile.parse(cumulative)
      assert message =~ "a max_demand quantity must be a demand"

      {_, bare} =
        pop_in(json("elite_500"), [
          "stored",
          "max_demand",
          "registers",
          Access.at(0),
          "stamp_address"
        ])

      assert {:error, message} = Profile.parse(bare)
      assert message =~ "stamp_address"

      placed = change(json("elite_440"), ["stored", "max_demand", "stamp", "address"], 241)
      assert {:error, message} = Profile.parse(placed)
      assert message =~ "unknown field(s) address"
    end

    test "every register has a mask bit exactly when its block has a mask" do
      json = json("elite_440")
      {_, bare} = pop_in(json, ["stored", "history", "mask"])
      assert {:error, message} = Profile.parse(bare)
      assert message =~ "mask_bit exactly when there is a mask"
    end

    test "a selector must be the allowlisted one for its store, and a field must be known" do
      wrong = change(json("elite_440"), ["stored", "snapshot", "selector"], "history")
      assert {:error, message} = Profile.parse(wrong)
      assert message =~ ~s(selector must be "snapshot")

      extra = change(json("elite_500"), ["stored", "history", "reason"], %{})
      assert {:error, message} = Profile.parse(extra)
      assert message =~ "unknown field(s) reason"
    end

    test "a unit outside the vocabulary, or a source not in sources, is refused" do
      unit = change(json("elite_500"), ["stored", "snapshot", "registers", 0, "unit"], "MWh")
      assert {:error, message} = Profile.parse(unit)
      assert message =~ "unit must be one of"

      source =
        change(json("elite_500"), ["stored", "load_survey", "stamp", "source"], "elite_500-z")

      assert {:error, ~s(source "elite_500-z" is not in sources)} = Profile.parse(source)
    end

    test "a values read longer than one request allows is refused" do
      long = change(json("elite_440"), ["stored", "load_survey", "values", "per_request"], 63)
      assert {:error, message} = Profile.parse(long)
      assert message =~ "per_request must be an integer in 1..62"
    end

    test "section/2 gives a store's section" do
      {:ok, %{stored: stored}} = Profile.parse(json("elite_440"))
      assert Stored.section(stored, :snapshot).selector == :snapshot
      assert Stored.section(stored, :load_survey).day == :load_survey_day
      assert Stored.section(stored, :max_demand).mask.address == 51
    end
  end
end
