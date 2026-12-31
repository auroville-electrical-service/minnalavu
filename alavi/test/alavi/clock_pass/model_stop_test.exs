defmodule Alavi.ClockPass.ModelStopTest do
  use ExUnit.Case, async: true

  alias Alavi.ClockPass.ModelStop

  @moduletag :tmp_dir

  describe "load/2" do
    test "gives back why, for that model alone, until the file is deleted", %{tmp_dir: dir} do
      assert ModelStop.save(dir, "elite_500", "SIM-1: astray") == :ok
      assert ModelStop.load(dir, "elite_500") == {:ok, "SIM-1: astray"}
      assert ModelStop.load(dir, "elite_440") == :none
      File.rm!(ModelStop.path(dir, "elite_500"))
      assert ModelStop.load(dir, "elite_500") == :none
    end

    test "a file that is not one is an error, not no stop", %{tmp_dir: dir} do
      for text <- [
            "",
            "{}",
            ~s({"format": "alavi-clock-stop.v1", "model": "elite_440", "stopped": "x"})
          ] do
        File.write!(ModelStop.path(dir, "elite_500"), text)
        assert {:error, {:unreadable, _, _}} = ModelStop.load(dir, "elite_500")
      end
    end
  end
end
