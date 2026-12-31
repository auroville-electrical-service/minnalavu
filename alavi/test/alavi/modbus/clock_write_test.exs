defmodule Alavi.Modbus.ClockWriteTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Alavi.Decode.Stored, as: Decode
  alias Alavi.Modbus.ClockWrite
  alias Alavi.Profile

  @contract Path.expand("../../../../contract", __DIR__)

  # The whole allowlist, written out: a change to any address, word order,
  # epoch or frame must change this table too.
  @allowlist [
    {"elite_440", :adjust, 173, :low_first, ~N[1988-01-01 00:00:00], :local, "elite_440-a"},
    {"elite_440", :set, 73, :low_first, ~N[1988-01-01 00:00:00], :local, "elite_440-a"},
    {"elite_500", :adjust, 173, :high_first, ~N[2000-01-01 00:00:00], :utc, "elite_500-a"},
    {"elite_500", :small_set, 1871, :high_first, ~N[2000-01-01 00:00:00], :utc, "elite_500-a"},
    {"elite_500", :set, 1871, :high_first, ~N[2000-01-01 00:00:00], :utc, "elite_500-a"}
  ]

  @noon ~N[2026-12-06 12:00:00]
  # Midway between two quarter hours.
  @clear ~N[2026-12-06 12:07:30]
  @ist 19_800

  describe "allowlist/0" do
    test "is exactly the pinned table" do
      entries =
        for e <- ClockWrite.allowlist(),
            do: {e.model, e.kind, e.address, e.word_order, e.epoch, e.frame, e.source}

      assert entries == @allowlist
    end

    test "each adjust writes the register its profile reads the meter clock from, as it reads it" do
      for %{kind: :adjust} = e <- ClockWrite.allowlist() do
        {:ok, profile} = Profile.load(Path.join(@contract, "profiles/#{e.model}.json"))

        assert Map.take(profile.meter_clock, [:address, :word_order, :epoch]) ==
                 Map.take(e, [:address, :word_order, :epoch])
      end
    end
  end

  describe "adjust/4" do
    test "each model writes its clock register's two words with code 16, in its own word order" do
      # 2026-12-06 12:07:30 is 1,228,565,250 s after 1988 (0x493A_6B02) and
      # 849,874,050 s after 2000 (0x32A8_0C82).
      assert {:ok, w440} = ClockWrite.adjust("elite_440", ~N[2026-12-06 12:08:30], @clear, 0)
      assert ClockWrite.bytes(w440) == <<16, 173::16, 2::16, 4, 0x6B02::16, 0x493A::16>>

      assert {:ok, w500} = ClockWrite.adjust("elite_500", ~N[2026-12-06 12:06:30], @clear, 0)
      assert ClockWrite.bytes(w500) == <<16, 173::16, 2::16, 4, 0x32A8::16, 0x0C82::16>>
      assert ClockWrite.kind(w500) == :adjust
    end

    test "the 440 is sent its local time; the 500, UTC, the meter's offset taken off" do
      # 12:07:30 IST is 06:37:30 UTC: 849,850,650 s after 2000 (0x32A7_BF2A).
      assert {:ok, w440} = ClockWrite.adjust("elite_440", @clear, @clear, @ist)
      assert ClockWrite.bytes(w440) == <<16, 173::16, 2::16, 4, 0x6B02::16, 0x493A::16>>

      assert {:ok, w500} = ClockWrite.adjust("elite_500", @clear, @clear, @ist)
      assert ClockWrite.bytes(w500) == <<16, 173::16, 2::16, 4, 0x32A7::16, 0xBF2A::16>>
      assert ClockWrite.time(w500) == @clear
      assert ClockWrite.written(w440) == @clear
      assert ClockWrite.written(w500) == ~N[2026-12-06 06:37:30]
    end

    test "carries the time to the second, dropping any fraction" do
      to = ~N[2026-12-06 12:07:30.750]
      assert {:ok, w} = ClockWrite.adjust("elite_500", @clear, to, @ist)
      assert ClockWrite.time(w) == @clear
    end

    test "no other model, and no time before the epoch or past the u32" do
      assert {:error, :not_allowed} = ClockWrite.adjust("elite_443", @clear, @clear, 0)
      t = ~N[1987-12-31 23:52:30]
      assert {:error, :out_of_range} = ClockWrite.adjust("elite_440", t, t, 0)
      t = ~N[2136-02-07 06:37:30]
      assert {:error, :out_of_range} = ClockWrite.adjust("elite_500", t, t, 0)
      # In range as UTC, the offset taken off, though not as local time.
      t = ~N[2000-01-01 05:22:30]
      assert {:error, :out_of_range} = ClockWrite.adjust("elite_500", t, t, @ist)
    end
  end

  describe "small_set/4" do
    test "writes the 500's MtrTimeSet, in UTC, and no other model's" do
      assert {:ok, w} = ClockWrite.small_set("elite_500", @clear, @clear, @ist)
      assert ClockWrite.bytes(w) == <<16, 1871::16, 2::16, 4, 0x32A7::16, 0xBF2A::16>>
      assert {ClockWrite.kind(w), ClockWrite.time(w)} == {:small_set, @clear}

      assert {:error, :not_allowed} = ClockWrite.small_set("elite_440", @clear, @clear, @ist)
    end
  end

  for {name, model} <- [adjust: "elite_440", adjust: "elite_500", small_set: "elite_500"] do
    describe "#{name}/4 on an #{model}" do
      @write {name, model}

      test "steps at most 120 s either way from the meter's time" do
        for step <- [-120, 120] do
          assert {:ok, _} = bounded(@write, @clear, NaiveDateTime.add(@clear, step))
        end

        for step_ms <- [-120_001, 120_001] do
          to = NaiveDateTime.add(@clear, step_ms, :millisecond)
          assert {:error, :step_too_large} = bounded(@write, @clear, to)
        end
      end

      test "is refused within the step and 10 s of a quarter hour, saying how long to wait" do
        # A 60 s step keeps 70 s off 12:00 and 12:15, both ways.
        for {time, wait_ms} <- [
              {~N[2026-12-06 12:00:00.000], 70_000},
              {~N[2026-12-06 12:01:09.999], 1},
              {~N[2026-12-06 12:13:50.001], 139_999},
              {~N[2026-12-06 23:59:59.000], 71_000}
            ],
            step <- [-60, 60] do
          to = NaiveDateTime.add(time, step)
          assert {:error, {:near_boundary, ^wait_ms}} = bounded(@write, time, to)
        end

        for time <- [~N[2026-12-06 12:01:10.000], ~N[2026-12-06 12:13:50.000]],
            step <- [-60, 60] do
          assert {:ok, _} = bounded(@write, time, NaiveDateTime.add(time, step))
        end
      end

      property "what is built keeps the clock in one quarter hour, 10 s clear; what is refused is built after the wait" do
        check all at_ms <- integer(0..(86_400_000 - 1)),
                  step_ms <- integer(-120_000..120_000),
                  max_runs: 1_000 do
          shifted = fn ms ->
            time = NaiveDateTime.add(~N[2026-12-31 00:00:00.000], at_ms + ms, :millisecond)
            {time, NaiveDateTime.add(time, step_ms, :millisecond)}
          end

          {time, to} = shifted.(0)

          case bounded(@write, time, to) do
            {:ok, _} ->
              ends = [at_ms, at_ms + step_ms]
              first = Enum.min(ends) - 10_000
              last = Enum.max(ends) + 10_000 - 1
              assert Integer.floor_div(first, 900_000) == Integer.floor_div(last, 900_000)

            {:error, {:near_boundary, wait_ms}} ->
              {time, to} = shifted.(wait_ms)
              assert {:ok, _} = bounded(@write, time, to)
          end
        end
      end
    end
  end

  defp bounded({:adjust, model}, time, to), do: ClockWrite.adjust(model, time, to, @ist)
  defp bounded({:small_set, model}, time, to), do: ClockWrite.small_set(model, time, to, @ist)

  describe "set/3" do
    test "writes each model's MtrTimeSet, any distance from the meter's time" do
      assert {:ok, w440} = ClockWrite.set("elite_440", @noon, 0)
      assert ClockWrite.bytes(w440) == <<16, 73::16, 2::16, 4, 0x6940::16, 0x493A::16>>
      assert ClockWrite.kind(w440) == :set

      assert {:ok, w500} = ClockWrite.set("elite_500", @noon, 0)
      assert ClockWrite.bytes(w500) == <<16, 1871::16, 2::16, 4, 0x32A8::16, 0x0AC0::16>>

      assert {:ok, w500} = ClockWrite.set("elite_500", @noon, @ist)
      assert ClockWrite.bytes(w500) == <<16, 1871::16, 2::16, 4, 0x32A7::16, 0xBD68::16>>
    end

    test "no other model" do
      assert {:error, :not_allowed} = ClockWrite.set("elite_443", @noon, 0)
    end
  end

  property "every write is code 16 of two registers at an allowlisted address, its words its time in the model's frame" do
    check all e <- member_of(ClockWrite.allowlist()),
              zone <- integer((-12 * 3600)..(14 * 3600)),
              seconds <- seconds(e.kind, if(e.frame == :utc, do: zone, else: 0)),
              max_runs: 1_000 do
      sent = NaiveDateTime.add(e.epoch, seconds)
      to = if e.frame == :utc, do: NaiveDateTime.add(sent, zone), else: sent

      {:ok, w} =
        case e.kind do
          :adjust -> ClockWrite.adjust(e.model, to, to, zone)
          :small_set -> ClockWrite.small_set(e.model, to, to, zone)
          :set -> ClockWrite.set(e.model, to, zone)
        end

      assert <<16, address::16, 2::16, 4, first::16, second::16>> = ClockWrite.bytes(w)
      assert address == e.address
      assert {:ok, ^sent} = Decode.stamp(e, [first, second])
      assert ClockWrite.time(w) == to
    end
  end

  # Seconds since the epoch a write may carry: any for a set; for the bounded
  # kinds, clear of a quarter hour of the meter's clock, `ahead` of them.
  defp seconds(:set, _ahead), do: integer(0..0xFFFF_FFFF)

  defp seconds(_bounded, ahead) do
    map({integer(100..4_772_000), integer(10..890)}, fn {quarter, into} ->
      quarter * 900 + into - ahead
    end)
  end

  describe "parse_reply/2" do
    setup do
      {:ok, w} = ClockWrite.set("elite_500", @noon, @ist)
      %{w: w}
    end

    test "the echo of address and count is success", %{w: w} do
      assert :ok = ClockWrite.parse_reply(w, <<16, 1871::16, 2::16>>)
    end

    test "an exception is the meter's refusal", %{w: w} do
      assert {:error, {:exception, 3}} = ClockWrite.parse_reply(w, <<0x90, 3>>)
    end

    test "anything else is a mismatch", %{w: w} do
      for reply <- [<<16, 173::16, 2::16>>, <<16, 1871::16, 1::16>>, <<6, 1871::16, 2::16>>, <<>>] do
        assert {:error, :echo_mismatch} = ClockWrite.parse_reply(w, reply)
      end
    end
  end
end
