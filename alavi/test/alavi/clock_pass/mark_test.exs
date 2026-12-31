defmodule Alavi.ClockPass.MarkTest do
  use ExUnit.Case, async: true

  alias Alavi.ClockPass.Mark

  @moduletag :tmp_dir

  @mark %Mark{serial: "X 1/2", day: ~D[2027-01-02], stopped: nil}

  describe "load/2" do
    test "none kept; then what was last saved, under a name any file system holds", %{
      tmp_dir: dir
    } do
      assert Mark.load(dir, "X 1/2") == :none
      assert Mark.save(dir, @mark) == :ok
      assert File.ls!(dir) == ["X_1_2.clock"]
      assert Mark.load(dir, "X 1/2") == {:ok, @mark}

      stopped = %{@mark | stopped: "it refused a write, exception 3"}
      assert Mark.save(dir, stopped) == :ok
      assert Mark.load(dir, "X 1/2") == {:ok, stopped}
    end

    test "a file that does not read whole, or is another meter's, is an error", %{tmp_dir: dir} do
      :ok = Mark.save(dir, @mark)
      path = Mark.path(dir, @mark.serial)
      whole = File.read!(path)

      assert {:error, {:unreadable, ^path, why}} = Mark.load(dir, "X_1_2")
      assert why =~ "names another meter"

      for {text, why} <- [
            {"nope", "not JSON"},
            {"{}", "not an alavi-clock-mark.v1 record"},
            {String.replace(whole, "2027-01-02", "2027-13-02"), "is not a date"},
            {String.replace(whole, "stopped", "stop"), "no day and stopped"}
          ] do
        File.write!(path, text)
        assert {:error, {:unreadable, ^path, got}} = Mark.load(dir, @mark.serial)
        assert got =~ why
      end
    end
  end
end
