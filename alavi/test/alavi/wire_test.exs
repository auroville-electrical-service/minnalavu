defmodule Alavi.WireTest do
  use ExUnit.Case, async: true

  alias Alavi.Buffer.Batch
  alias Alavi.{Clock, ClockCheck, ClockCheckFixture, FirmwareRead, LatencyDay, LatencyDayFixture}
  alias Alavi.{FillResult, MeterClockRead, MeterClockWrite, MissedRead, ProbeRead, Reading}
  alias Alavi.{MeterUtcOffsetRead, StoredEntry, Wire}

  doctest Alavi.Clock
  doctest Alavi.Wire

  @endpoint %{host: "10.0.0.21", port: 502}
  @contract Path.expand("../../../contract", __DIR__)

  defp names do
    %FirmwareRead{
      endpoint: @endpoint,
      unit_id: 9,
      meter_serial: "SIM-9",
      product_code: "ELITE440-445",
      timestamp: ~U[2026-11-01 00:00:00Z],
      software: "SIM-SW",
      firmware_1: nil,
      firmware_2: "SIM-F2",
      modbus_version: "0B03"
    }
  end

  defp reading do
    %Reading{
      endpoint: @endpoint,
      unit_id: 9,
      meter_serial: "SIM-9",
      product_code: "ELITE440-445",
      profile: "elite_440",
      profile_version: 1,
      register_key: "active_energy_import",
      timestamp: ~U[2026-11-01 00:00:00Z],
      value: Decimal.new("1234.500")
    }
  end

  defp backlog do
    %{
      events: 2,
      bytes: 100,
      batches: 1,
      oldest: ~U[2026-11-01 00:00:00Z],
      max_bytes: 1_000,
      refused: 0,
      discarded_files: 0,
      quarantined: 0
    }
  end

  defp wire(events) do
    batch = %Batch{
      id: "0b6f8d2e-5c1a-4e7b-9a3d-2f4c6e8a0b1c",
      clock: Clock.unsynced(),
      events: events
    }

    Wire.batch(batch, ~U[2026-11-01 00:05:00Z], backlog(), :none)
  end

  defp valid?(wire) do
    schema =
      @contract |> Path.join("schema/batch.v1.schema.json") |> File.read!() |> JSON.decode!()

    match?({:ok, _}, JSV.validate(wire, JSV.build!(schema, formats: true)))
  end

  describe "batch/4" do
    test "firmware reads go in firmware_reads, in the schema's shape, beside the readings" do
      wire = wire([reading(), names()])
      assert valid?(wire)
      assert [%{"value" => "1234.500"}] = wire["readings"]
      assert wire["missed_reads"] == []

      assert [%{"software" => "SIM-SW", "firmware_1" => nil, "meter_serial" => "SIM-9"}] =
               wire["firmware_reads"]
    end

    test "a batch with no firmware reads or clock checks has neither field" do
      wire = wire([reading()])
      assert valid?(wire)
      refute Map.has_key?(wire, "firmware_reads")
      refute Map.has_key?(wire, "clock_checks")
    end

    test "clock checks of every outcome go in clock_checks, valid in the schema" do
      checks = clock_checks()
      wire = wire([reading() | checks])
      assert valid?(wire)
      assert wire["clock_checks"] == Enum.map(checks, &ClockCheck.to_wire/1)
      assert [%{"value" => "1234.500"}] = wire["readings"]
    end

    test "latency days go in latency, valid in the schema; none, and there is no latency" do
      days = [LatencyDayFixture.answered(), LatencyDayFixture.timeouts_only()]
      wire = wire([reading() | days])
      assert valid?(wire)
      assert wire["latency"] == Enum.map(days, &LatencyDay.to_wire/1)
      refute Map.has_key?(wire([reading()]), "latency")
    end

    test "stored entries and meter-clock reads go in their arrays, valid in the schema; none, and neither is sent" do
      history = %StoredEntry{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        product_code: "ELITE440-445",
        profile: "elite_440",
        profile_version: 2,
        store: :history,
        meter_time: ~N[2026-11-01 00:00:00],
        interval_s: nil,
        register_key: "active_energy_import",
        value: Decimal.new("47208.1"),
        slot: 1,
        copied_at: ~U[2026-11-14 02:00:01.5Z],
        request_id: nil
      }

      survey = %{
        history
        | store: :load_survey,
          meter_time: ~N[2026-11-13 23:30:00],
          interval_s: 1800,
          value: Decimal.new("0.25"),
          slot: 1
      }

      clock = %MeterClockRead{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        profile: "elite_440",
        profile_version: 2,
        meter_time: ~N[2026-11-14 02:28:49],
        collector_at: ~U[2026-11-14 02:00:00Z]
      }

      wire = wire([reading(), history, survey, clock])
      assert valid?(wire)

      assert [
               %{
                 "store" => "history",
                 "meter_time" => "2026-11-01T00:00:00",
                 "value" => "47208.1"
               } = h,
               %{"store" => "load_survey", "interval_s" => 1800, "slot" => 1}
             ] = wire["stored_entries"]

      refute Map.has_key?(h, "interval_s")
      refute Enum.any?(wire["stored_entries"], &Map.has_key?(&1, "request_id"))

      assert wire["meter_clock_reads"] == [
               %{
                 "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
                 "unit_id" => 9,
                 "meter_serial" => "SIM-9",
                 "profile" => "elite_440",
                 "profile_version" => 2,
                 "meter_time" => "2026-11-14T02:28:49",
                 "collector_at" => "2026-11-14T02:00:00Z"
               }
             ]

      refute Map.has_key?(wire([reading()]), "stored_entries")
      refute Map.has_key?(wire([reading()]), "meter_clock_reads")
    end

    test "a fill's entries carry its request id, and its results go in fill_results, valid in the schema; none, and none is sent" do
      id = "7d2c1f0e-4b3a-4c5d-8e6f-1a2b3c4d5e6f"

      entry = %StoredEntry{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        product_code: "ELITE440-445",
        profile: "elite_440",
        profile_version: 2,
        store: :history,
        meter_time: ~N[2026-10-01 00:00:00],
        interval_s: nil,
        register_key: "active_energy_import",
        value: Decimal.new("47208.1"),
        slot: 2,
        copied_at: ~U[2026-11-14 02:00:01.5Z],
        request_id: id
      }

      gone = %FillResult{
        request_id: id,
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        store: :load_survey,
        gone_before: ~N[2026-10-17 00:00:00],
        finished_at: ~U[2026-11-14 02:10:00.25Z]
      }

      held = %{gone | store: :history, gone_before: nil}

      wire = wire([reading(), entry, gone, held])
      assert valid?(wire)
      assert [%{"request_id" => ^id}] = wire["stored_entries"]

      assert wire["fill_results"] == [
               %{
                 "request_id" => id,
                 "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
                 "unit_id" => 9,
                 "meter_serial" => "SIM-9",
                 "store" => "load_survey",
                 "gone_before" => "2026-10-17T00:00:00",
                 "finished_at" => "2026-11-14T02:10:00.25Z"
               },
               %{
                 "request_id" => id,
                 "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
                 "unit_id" => 9,
                 "meter_serial" => "SIM-9",
                 "store" => "history",
                 "gone_before" => nil,
                 "finished_at" => "2026-11-14T02:10:00.25Z"
               }
             ]

      refute Map.has_key?(wire([reading()]), "fill_results")
    end

    test "a current maximum demand is sent with no slot, valid in the schema" do
      demand = %StoredEntry{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        product_code: "ELITE440-445",
        profile: "elite_440",
        profile_version: 3,
        store: :max_demand,
        meter_time: ~N[2026-11-08 19:15:00],
        interval_s: nil,
        register_key: "active_demand_import",
        value: Decimal.new("12.48"),
        slot: nil,
        copied_at: ~U[2026-11-14 02:00:01.5Z],
        request_id: nil
      }

      wire = wire([reading(), demand])
      assert valid?(wire)
      assert [%{"store" => "max_demand", "value" => "12.48"} = sent] = wire["stored_entries"]
      refute Map.has_key?(sent, "slot")
    end

    test "a heartbeat, a batch with no events, still carries the clock and backlog" do
      wire = wire([])
      assert valid?(wire)

      assert %{"readings" => [], "missed_reads" => [], "clock" => %{"source" => "unsynced"}} =
               wire

      assert wire["backlog"]["events"] == 2
    end

    test "readings and missed reads of a request carry its id, valid in the schema" do
      id = "7d2c1f0e-4b3a-4c5d-8e6f-1a2b3c4d5e6f"
      wire = wire([%{reading() | request_id: id}, %{missed(:timeout) | request_id: id}, names()])
      assert valid?(wire)
      assert [%{"request_id" => ^id}] = wire["readings"]
      assert [%{"request_id" => ^id}] = wire["missed_reads"]
      refute Map.has_key?(hd(wire["firmware_reads"]), "request_id")
    end
  end

  defp clock_checks do
    [ClockCheckFixture.answered(), ClockCheckFixture.kiss_of_death()] ++
      Enum.map([:timeout, :unreachable, :invalid], &ClockCheckFixture.failed/1)
  end

  describe "batch/4, with a config report" do
    @applied String.duplicate("a", 64)
    @refused String.duplicate("b", 64)

    defp with_config(report) do
      batch = %Batch{
        id: "0b6f8d2e-5c1a-4e7b-9a3d-2f4c6e8a0b1c",
        clock: Clock.unsynced(),
        events: []
      }

      Wire.batch(batch, ~U[2026-11-01 00:05:00Z], backlog(), report)
    end

    test "none refused: all three keys, the refusal's null, valid in the schema" do
      wire = with_config(%{digest: @applied, refused: nil})
      assert valid?(wire)

      assert wire["backlog"]["config"] ==
               %{"digest" => @applied, "refused_digest" => nil, "reason" => nil}
    end

    test "a refusal with its reason, valid in the schema" do
      wire =
        with_config(%{digest: @applied, refused: %{digest: @refused, reason: "no endpoints"}})

      assert valid?(wire)

      assert wire["backlog"]["config"] ==
               %{"digest" => @applied, "refused_digest" => @refused, "reason" => "no endpoints"}
    end

    test "a collector that does not fetch its config sends none" do
      refute Map.has_key?(wire([reading()])["backlog"], "config")
    end
  end

  describe "config/1" do
    test "gives each of the contract's valid config reports from the report it encodes" do
      cases =
        @contract
        |> Path.join("fixtures/batch.v1.cases.json")
        |> File.read!()
        |> JSON.decode!()
        |> Map.fetch!("valid")
        |> Enum.flat_map(& &1["changes"])
        |> Enum.filter(&(&1["path"] == ["backlog", "config"]))

      assert length(cases) >= 3

      for %{"value" => value} <- cases do
        refused =
          value["refused_digest"] && %{digest: value["refused_digest"], reason: value["reason"]}

        assert Wire.config(%{digest: value["digest"], refused: refused}) == value
      end
    end

    test "a reason is cut to the 1000 characters the schema allows, counted as code points" do
      reason = String.duplicate("é", 999) <> "e\u0301" <> "more"

      %{"reason" => cut} =
        Wire.config(%{digest: @applied, refused: %{digest: @refused, reason: reason}})

      assert cut == String.duplicate("é", 999) <> "e"

      assert valid?(
               with_config(%{digest: @applied, refused: %{digest: @refused, reason: reason}})
             )
    end
  end

  describe "ClockCheck.to_wire/1" do
    test "an answer: the four times as measured, server times at nanoseconds, and its fields" do
      assert ClockCheck.to_wire(ClockCheckFixture.answered()) == %{
               "trigger" => "daily",
               "server" => "pool.ntp.org",
               "outcome" => "answered",
               "t1" => "2026-11-01T00:00:04.000123Z",
               "t2" => "2026-11-01T00:00:08.215003051Z",
               "t3" => "2026-11-01T00:00:08.215047312Z",
               "t4" => "2026-11-01T00:00:04.031877Z",
               "address" => "192.0.2.123",
               "stratum" => 2,
               "leap" => 0,
               "reference_id" => 3_221_226_115
             }
    end

    test "a kiss-o'-death carries only the address and its code; other failures neither" do
      assert %{
               "outcome" => "kiss_of_death",
               "address" => "2001:db8::7b",
               "reference_id" => 0x52415445
             } =
               kiss = ClockCheck.to_wire(ClockCheckFixture.kiss_of_death())

      refute Enum.any?(["t2", "t3", "stratum", "leap"], &Map.has_key?(kiss, &1))

      for outcome <- [:timeout, :unreachable, :invalid] do
        wire = ClockCheck.to_wire(ClockCheckFixture.failed(outcome))
        assert Map.keys(wire) |> Enum.sort() == ~w(outcome server t1 t4 trigger)
        assert wire["outcome"] == Atom.to_string(outcome)
      end
    end

    test "no offset is sent" do
      for check <- clock_checks(), key <- Map.keys(ClockCheck.to_wire(check)) do
        refute key =~ "offset"
      end
    end
  end

  describe "LatencyDay.to_wire/1" do
    test "every bucket's count in order, the max exact, under the poller's start and bucket version" do
      buckets = List.duplicate(0, 44) |> List.replace_at(2, 1) |> List.replace_at(13, 2)
      buckets = buckets |> List.replace_at(14, 2) |> List.replace_at(43, 1)

      assert LatencyDay.to_wire(LatencyDayFixture.answered()) == %{
               "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
               "unit_id" => 1,
               "date" => "2026-11-14",
               "poller_started_at" => "2026-11-13T18:30:00.250000Z",
               "buckets_version" => 1,
               "retries" => 1,
               "timeouts" => 1,
               "max_ms" => 75_000,
               "buckets" => buckets,
               "late" => %{"data" => 2, "exceptions" => %{"11" => 1}},
               "crc_trimmed" => 3
             }
    end

    test "a day of timeouts only has a null max and every bucket empty" do
      wire = LatencyDay.to_wire(LatencyDayFixture.timeouts_only())
      assert %{"max_ms" => nil, "timeouts" => 1, "retries" => 0} = wire
      assert wire["late"] == %{"data" => 0, "exceptions" => %{}}
      assert wire["crc_trimmed"] == 0
      assert wire["buckets"] == List.duplicate(0, 44)
    end

    test "no percentile and no answered count is sent" do
      keys = Map.keys(LatencyDay.to_wire(LatencyDayFixture.answered()))
      refute Enum.any?(keys, &(&1 =~ ~r/^p\d|answered/))
    end
  end

  describe "FirmwareRead.to_wire/1" do
    test "a name the meter did not give is null, and the timestamp ISO 8601" do
      assert %{
               "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
               "unit_id" => 9,
               "product_code" => "ELITE440-445",
               "timestamp" => "2026-11-01T00:00:00Z",
               "firmware_1" => nil,
               "modbus_version" => "0B03"
             } = FirmwareRead.to_wire(names())
    end
  end

  describe "Reading.to_wire/1" do
    test "the value is a decimal string, never a number" do
      reading = %Reading{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        product_code: "ELITE440-445",
        profile: "elite_440",
        profile_version: 1,
        register_key: "active_energy_import",
        timestamp: ~U[2026-11-01 00:00:00Z],
        value: Decimal.new("1.234500E+3")
      }

      assert %{"value" => "1234.500"} = Reading.to_wire(reading)
      assert %{"value" => "1000"} = Reading.to_wire(%{reading | value: Decimal.new("1E+3")})

      assert %{"meter_serial" => "SIM-9", "product_code" => "ELITE440-445"} =
               Reading.to_wire(reading)
    end

    test "the profile version is cited; the words and unit are not sent" do
      wire = Reading.to_wire(%{reading() | profile_version: 7})
      assert %{"profile" => "elite_440", "profile_version" => 7} = wire
      refute Map.has_key?(wire, "raw_words") or Map.has_key?(wire, "unit")
    end

    test "a request id only when there is one: the schema refuses null" do
      refute Map.has_key?(Reading.to_wire(reading()), "request_id")

      assert %{"request_id" => "7d2c1f0e-4b3a-4c5d-8e6f-1a2b3c4d5e6f"} =
               Reading.to_wire(%{reading() | request_id: "7d2c1f0e-4b3a-4c5d-8e6f-1a2b3c4d5e6f"})
    end
  end

  describe "MissedRead.to_wire/1" do
    defp missed(reason, raw_words \\ nil) do
      %MissedRead{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        profile: "elite_440",
        profile_version: 1,
        register_key: "active_energy_import",
        timestamp: ~U[2026-11-01 00:00:00Z],
        reason: reason,
        attempts: 3,
        raw_words: raw_words
      }
    end

    defp reason_of(reason) do
      missed(reason) |> MissedRead.to_wire() |> Map.take(["reason", "exception_code", "detail"])
    end

    test "a request id only when there is one" do
      refute Map.has_key?(MissedRead.to_wire(missed(:timeout)), "request_id")
      id = "7d2c1f0e-4b3a-4c5d-8e6f-1a2b3c4d5e6f"
      assert %{"request_id" => ^id} = MissedRead.to_wire(%{missed(:timeout) | request_id: id})
    end

    test "a missed read with no serial read carries null, and never a product code" do
      wire = %{missed(:timeout) | meter_serial: nil} |> MissedRead.to_wire()
      assert %{"meter_serial" => nil} = wire
      refute Map.has_key?(wire, "product_code")
    end

    test "a Modbus exception is named, with its code beside it" do
      assert reason_of({:exception, 0x0B}) ==
               %{"reason" => "exception", "exception_code" => 11, "detail" => nil}
    end

    test "a plain failure is named, with no code or detail" do
      assert reason_of(:timeout) == %{
               "reason" => "timeout",
               "exception_code" => nil,
               "detail" => nil
             }
    end

    test "a socket failure keeps its reason as the detail" do
      assert reason_of({:socket, :econnreset}) ==
               %{"reason" => "socket", "exception_code" => nil, "detail" => "econnreset"}

      assert reason_of({:unreachable, {:socket, :econnrefused}}) ==
               %{"reason" => "unreachable", "exception_code" => nil, "detail" => "econnrefused"}
    end

    test "a decode failure keeps its raw words" do
      wire = missed({:decode, :not_finite}, [0x7FC0, 0]) |> MissedRead.to_wire()
      assert %{"reason" => "decode", "detail" => "not_finite", "raw_words" => [0x7FC0, 0]} = wire
    end

    test "a detail is cut to the schema's 200 characters" do
      long = String.duplicate("x", 300)

      assert %{"detail" => detail} = reason_of({:profile_mismatch, long})
      assert String.length(detail) == 200

      assert %{"detail" => detail} = reason_of({:socket, {:tls_alert, long}})
      assert String.length(detail) == 200
    end
  end

  describe "MeterClockWrite.to_wire/1" do
    defp clock_write(outcome) do
      %MeterClockWrite{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        kind: :adjust,
        written: ~N[2026-11-14 07:29:00],
        sent_at: ~U[2026-11-14 02:00:00.25Z],
        outcome: outcome,
        read_before_at: ~U[2026-11-14 02:00:00Z],
        read_after_at: ~U[2026-11-14 02:00:01Z]
      }
    end

    test "a confirmed write has no reason, and one not read after a null; valid in the schema, and none, none sent" do
      confirmed = clock_write(:ok)
      wire = wire([reading(), confirmed, %{confirmed | kind: :small_set, read_after_at: nil}])
      assert valid?(wire)

      sent = %{
        "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
        "unit_id" => 9,
        "meter_serial" => "SIM-9",
        "kind" => "adjust",
        "written" => "2026-11-14T07:29:00",
        "sent_at" => "2026-11-14T02:00:00.25Z",
        "reason" => nil,
        "exception_code" => nil,
        "detail" => nil,
        "read_before_at" => "2026-11-14T02:00:00Z",
        "read_after_at" => "2026-11-14T02:00:01Z"
      }

      assert wire["clock_writes"] == [
               sent,
               %{sent | "kind" => "small_set", "read_after_at" => nil}
             ]

      refute Map.has_key?(wire([reading()]), "clock_writes")
    end

    test "every way a write can fail is named, valid in the schema" do
      named = [
        {{:exception, 3}, {"exception", 3, nil}},
        {:echo_mismatch, {"unexpected_response", nil, "echo_mismatch"}},
        {:closed, {"closed", nil, nil}},
        {:outcome_not_kept, {"closed", nil, "outcome_not_kept"}},
        {:timeout, {"timeout", nil, nil}},
        {:unexpected_response, {"unexpected_response", nil, nil}},
        {:malformed_response, {"malformed_response", nil, nil}},
        {:bad_crc, {"bad_crc", nil, nil}},
        {:malformed_frame, {"malformed_frame", nil, nil}},
        {{:socket, :econnreset}, {"socket", nil, "econnreset"}}
      ]

      wire = wire([reading() | Enum.map(named, fn {why, _} -> clock_write({:error, why}) end)])
      assert valid?(wire)

      assert Enum.map(wire["clock_writes"], &{&1["reason"], &1["exception_code"], &1["detail"]}) ==
               Enum.map(named, &elem(&1, 1))
    end
  end

  describe "MeterUtcOffsetRead.to_wire/1" do
    test "an offset, or why there is none, each valid in the schema, and no read, none sent" do
      read = %MeterUtcOffsetRead{
        endpoint: @endpoint,
        unit_id: 9,
        meter_serial: "SIM-9",
        read_at: ~U[2026-11-14 02:00:00.25Z],
        outcome: {:ok, 19_800}
      }

      named = [
        {{:exception, 1}, {"exception", 1, nil}},
        {{:rejected, 2}, {"unexpected_response", nil, "rejected with code 2"}},
        {:timeout, {"timeout", nil, nil}},
        {:closed, {"closed", nil, nil}},
        {:unexpected_response, {"unexpected_response", nil, nil}},
        {:malformed_response, {"malformed_response", nil, nil}},
        {:malformed_frame, {"malformed_frame", nil, nil}},
        {:bad_crc, {"bad_crc", nil, nil}},
        {{:socket, :econnreset}, {"socket", nil, "econnreset"}}
      ]

      failed = Enum.map(named, fn {why, _} -> %{read | outcome: {:error, why}} end)
      wire = wire([reading(), read | failed])
      assert valid?(wire)
      assert [sent | unanswered] = wire["utc_offset_reads"]

      assert sent == %{
               "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
               "unit_id" => 9,
               "meter_serial" => "SIM-9",
               "read_at" => "2026-11-14T02:00:00.25Z",
               "utc_offset_s" => 19_800,
               "reason" => nil,
               "exception_code" => nil,
               "detail" => nil
             }

      assert Enum.all?(unanswered, &(&1["utc_offset_s"] == nil))

      assert Enum.map(unanswered, &{&1["reason"], &1["exception_code"], &1["detail"]}) ==
               Enum.map(named, &elem(&1, 1))

      refute Map.has_key?(wire([reading()]), "utc_offset_reads")
    end
  end

  describe "ProbeRead.to_wire/1" do
    defp probe(check, outcome) do
      %ProbeRead{
        endpoint: @endpoint,
        unit_id: 4,
        probed_at: ~U[2026-12-02 05:00:00.5Z],
        profile: "elite_500",
        profile_version: 2,
        check: check,
        outcome: outcome
      }
    end

    test "words with no failure, a failure with no words; both valid in the schema, and none, none sent" do
      answered = probe(:product_code, {:ok, [0x4535, 0x3030]})
      refused = probe(:serial, {:error, {:exception, 0x0B}})
      wire = wire([reading(), answered, refused])
      assert valid?(wire)

      assert wire["probe_reads"] == [
               %{
                 "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
                 "unit_id" => 4,
                 "probed_at" => "2026-12-02T05:00:00.5Z",
                 "profile" => "elite_500",
                 "profile_version" => 2,
                 "check" => "product_code",
                 "words" => [0x4535, 0x3030],
                 "reason" => nil,
                 "exception_code" => nil,
                 "detail" => nil
               },
               %{
                 "endpoint" => %{"host" => "10.0.0.21", "port" => 502},
                 "unit_id" => 4,
                 "probed_at" => "2026-12-02T05:00:00.5Z",
                 "profile" => "elite_500",
                 "profile_version" => 2,
                 "check" => "serial",
                 "words" => nil,
                 "reason" => "exception",
                 "exception_code" => 11,
                 "detail" => nil
               }
             ]

      refute Map.has_key?(wire([reading()]), "probe_reads")
    end

    test "an endpoint down in the probe is unreachable, its socket reason the detail" do
      wire =
        ProbeRead.to_wire(probe(:energy_unit, {:error, {:unreachable, {:socket, :econnrefused}}}))

      assert %{"reason" => "unreachable", "detail" => "econnrefused", "words" => nil} = wire
    end
  end
end
