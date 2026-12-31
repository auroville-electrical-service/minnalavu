defmodule Alavi.ClockPass.UtcOffsetTest do
  use ExUnit.Case, async: true

  alias Alavi.ClockPass.UtcOffset

  @moduletag :tmp_dir

  describe "load/2" do
    test "gives back the answer saved for that serial, and none for another", %{tmp_dir: dir} do
      for answer <- [{:offset, 19_800}, {:offset, -18_000}, {:refused, "exception 1"}] do
        assert UtcOffset.save(dir, "SIM-1", answer) == :ok
        assert UtcOffset.load(dir, "SIM-1") == {:ok, answer}
      end

      assert UtcOffset.load(dir, "SIM-2") == :none
    end

    test "a file of another serial, or with no one answer, does not read", %{tmp_dir: dir} do
      :ok = UtcOffset.save(dir, "SIM-1", {:offset, 19_800})
      File.cp!(UtcOffset.path(dir, "SIM-1"), UtcOffset.path(dir, "SIM-2"))
      assert {:error, {:unreadable, _, _}} = UtcOffset.load(dir, "SIM-2")

      record = %{"format" => "alavi-utc-offset.v1", "meter_serial" => "SIM-1"}

      for fields <- [
            %{},
            %{"utc_offset_s" => nil, "refused" => nil},
            %{"utc_offset_s" => 19_800, "refused" => "x"},
            %{"utc_offset_s" => "19800", "refused" => nil}
          ] do
        File.write!(UtcOffset.path(dir, "SIM-1"), JSON.encode!(Map.merge(record, fields)))
        assert {:error, {:unreadable, _, _}} = UtcOffset.load(dir, "SIM-1")
      end
    end
  end
end
