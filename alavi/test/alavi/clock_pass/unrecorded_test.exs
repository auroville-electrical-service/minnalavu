defmodule Alavi.ClockPass.UnrecordedTest do
  use ExUnit.Case, async: true

  alias Alavi.ClockPass.Unrecorded
  alias Alavi.{MeterClockRead, MeterClockWrite}

  @moduletag :tmp_dir

  @endpoint %{host: "fe80::1", port: 502}
  @before %MeterClockRead{
    endpoint: @endpoint,
    unit_id: 4,
    meter_serial: "X1",
    profile: "elite_440",
    profile_version: 3,
    meter_time: ~N[2027-01-02 10:06:00],
    collector_at: ~U[2027-01-02 04:35:00.123456Z]
  }
  @write %MeterClockWrite{
    endpoint: @endpoint,
    unit_id: 4,
    meter_serial: "X1",
    kind: :adjust,
    written: ~N[2027-01-02 10:05:01],
    sent_at: ~U[2027-01-02 04:35:00.200000Z],
    outcome: {:error, :outcome_not_kept},
    read_before_at: @before.collector_at,
    read_after_at: nil
  }

  describe "load/2" do
    test "the write and its read before, until cleared; none of another endpoint's", %{
      tmp_dir: dir
    } do
      assert Unrecorded.load(dir, @endpoint) == :none
      assert Unrecorded.save(dir, @before, @write) == :ok
      assert Unrecorded.load(dir, @endpoint) == {:ok, {@before, @write}}
      assert Unrecorded.load(dir, %{@endpoint | port: 503}) == :none

      assert Unrecorded.clear(dir, @endpoint) == :ok
      assert Unrecorded.load(dir, @endpoint) == :none
      assert Unrecorded.clear(dir, @endpoint) == :ok
    end

    test "a file that does not read whole is an error", %{tmp_dir: dir} do
      :ok = Unrecorded.save(dir, @before, @write)
      path = Path.join(dir, "fe80__1_502.write")
      whole = File.read!(path)

      for {text, why} <- [
            {"nope", "not JSON"},
            {String.replace(whole, "adjust", "set"), "not an alavi-clock-write.v1 record"},
            {String.replace(whole, "\"port\":502", "\"port\":503"), "record of fe80::1:502"},
            {String.replace(whole, "10:05:01", "10:65:01"), "is not a time"},
            {String.replace(whole, "00.200000Z", "00.200000"), "is not a UTC time"},
            {String.replace(whole, "unit_id", "unit"), "its read before the write is not whole"}
          ] do
        File.write!(path, text)
        assert {:error, {:unreadable, ^path, got}} = Unrecorded.load(dir, @endpoint)
        assert got =~ why
      end
    end
  end
end
