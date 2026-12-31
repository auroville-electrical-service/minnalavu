defmodule Alavi.Buffer.Codec do
  @moduledoc false
  # The on-disk format of a buffer segment, version 8. Pure: binaries in and out.
  #
  #     segment = magic, header frame, record frame*
  #     magic   = "ALAVIBUF", format version (1 byte)
  #     frame   = payload size (u32, big-endian), CRC-32 of payload (u32), payload
  #
  # The header payload is `{id, clock}`; each record payload is the events of
  # one `Alavi.Buffer.record/2` call. Payloads are plain tuples, not structs, so
  # a struct's change does not silently change the format. Only this version is
  # read: a segment in any other is set aside, not decoded. An event kind added
  # within a version is read by this release, not by an older one.

  alias Alavi.{
    Clock,
    ClockCheck,
    FillResult,
    FirmwareRead,
    LatencyDay,
    MeterClockRead,
    MeterClockWrite,
    MeterUtcOffsetRead,
    MissedRead,
    ProbeRead,
    Reading,
    Sink,
    StoredEntry
  }

  @version 8
  @magic <<"ALAVIBUF", @version>>

  @typedoc "`size` is the length of the longest valid prefix."
  @type parsed :: %{
          id: <<_::128>>,
          clock: Clock.status(),
          records: [[Sink.event(), ...]],
          size: non_neg_integer()
        }

  @spec header(<<_::128>>, Clock.status()) :: binary()
  def header(<<_::128>> = id, clock),
    do: @magic <> frame({id, encode_clock(clock)})

  @spec record([Sink.event(), ...]) :: binary()
  def record([_ | _] = events), do: events |> Enum.map(&encode_event/1) |> frame()

  # contract: test/alavi/buffer_test.exs "start_link/1"
  @spec parse(binary()) :: {:ok, parsed()} | :error
  def parse(<<"ALAVIBUF", @version, rest::binary>> = segment) do
    with {:ok, {id, clock}, rest} <- next_frame(rest) do
      {records, tail} = frames(rest, [])

      {:ok,
       %{
         id: id,
         clock: decode_clock(clock),
         records: Enum.map(records, fn events -> Enum.map(events, &decode_event/1) end),
         size: byte_size(segment) - tail
       }}
    end
  end

  def parse(_binary), do: :error

  @spec uuid(<<_::128>>) :: String.t()
  def uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>),
    do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  @spec uuid_v4(<<_::128>>) :: <<_::128>>
  def uuid_v4(<<a::48, _::4, b::12, _::2, c::62>>), do: <<a::48, 4::4, b::12, 2::2, c::62>>

  defp frames(binary, acc) do
    case next_frame(binary) do
      {:ok, term, rest} -> frames(rest, [term | acc])
      :error -> {Enum.reverse(acc), byte_size(binary)}
    end
  end

  defp next_frame(<<size::32, crc::32, payload::binary-size(size), rest::binary>>)
       when size > 0 do
    if :erlang.crc32(payload) == crc, do: {:ok, decode_term(payload), rest}, else: :error
  end

  defp next_frame(_binary), do: :error

  # A payload whose CRC matches is ours: a decode failure is a bug, so it raises.
  defp decode_term(payload), do: :erlang.binary_to_term(payload, [:safe])

  defp frame(term) do
    payload = :erlang.term_to_binary(term, [:compressed])
    <<byte_size(payload)::32, :erlang.crc32(payload)::32, payload::binary>>
  end

  defp encode_clock(%{source: source, last_sync_at: at}), do: {source, at && iso(at)}

  defp decode_clock({source, at}) when source in [:ntp, :rtc, :unsynced],
    do: %{source: source, last_sync_at: at && datetime(at)}

  defp encode_event(%Reading{} = r) do
    %Decimal{sign: sign, coef: coef, exp: exp} = r.value

    {:reading, r.endpoint.host, r.endpoint.port, r.unit_id, r.meter_serial, r.product_code,
     r.profile, r.profile_version, r.register_key, iso(r.timestamp), {sign, coef, exp},
     r.request_id}
  end

  defp encode_event(%MissedRead{} = m) do
    {:missed, m.endpoint.host, m.endpoint.port, m.unit_id, m.meter_serial, m.profile,
     m.profile_version, m.register_key, iso(m.timestamp), m.reason, m.attempts, m.raw_words,
     m.request_id}
  end

  defp encode_event(%FirmwareRead{} = f) do
    {:firmware, f.endpoint.host, f.endpoint.port, f.unit_id, f.meter_serial, f.product_code,
     iso(f.timestamp), f.software, f.firmware_1, f.firmware_2, f.modbus_version}
  end

  defp encode_event(%ClockCheck{} = c),
    do: {:clock_check, c.trigger, c.server, iso(c.t1), iso(c.t4), c.outcome}

  defp encode_event(%LatencyDay{} = l) do
    {:latency_day, l.endpoint.host, l.endpoint.port, l.unit_id, Date.to_iso8601(l.date),
     iso(l.poller_started_at), l.buckets_version, l.retries, l.timeouts, l.max_ms, l.buckets,
     {l.late.data, l.late.exceptions}, l.crc_trimmed}
  end

  defp encode_event(%StoredEntry{} = e) do
    %Decimal{sign: sign, coef: coef, exp: exp} = e.value

    {:stored_entry, e.endpoint.host, e.endpoint.port, e.unit_id, e.meter_serial, e.product_code,
     e.profile, e.profile_version, e.store, naive(e.meter_time), e.interval_s, e.register_key,
     {sign, coef, exp}, e.slot, iso(e.copied_at), e.request_id}
  end

  defp encode_event(%FillResult{} = r) do
    {:fill_result, r.request_id, r.endpoint.host, r.endpoint.port, r.unit_id, r.meter_serial,
     r.store, r.gone_before && naive(r.gone_before), iso(r.finished_at)}
  end

  defp encode_event(%MeterClockRead{} = r) do
    {:meter_clock_read, r.endpoint.host, r.endpoint.port, r.unit_id, r.meter_serial, r.profile,
     r.profile_version, naive(r.meter_time), iso(r.collector_at)}
  end

  defp encode_event(%MeterClockWrite{} = w) do
    {:meter_clock_write, w.endpoint.host, w.endpoint.port, w.unit_id, w.meter_serial, w.kind,
     naive(w.written), iso(w.sent_at), w.outcome, iso(w.read_before_at),
     w.read_after_at && iso(w.read_after_at)}
  end

  defp encode_event(%MeterUtcOffsetRead{} = r) do
    {:meter_utc_offset_read, r.endpoint.host, r.endpoint.port, r.unit_id, r.meter_serial,
     iso(r.read_at), r.outcome}
  end

  defp encode_event(%ProbeRead{} = p) do
    {:probe_read, p.endpoint.host, p.endpoint.port, p.unit_id, iso(p.probed_at), p.profile,
     p.profile_version, p.check, p.outcome}
  end

  defp decode_event(
         {:reading, host, port, unit_id, serial, product_code, profile, version, key, ts,
          {sign, coef, exp}, request_id}
       ) do
    %Reading{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      product_code: product_code,
      profile: profile,
      profile_version: version,
      register_key: key,
      timestamp: datetime(ts),
      value: %Decimal{sign: sign, coef: coef, exp: exp},
      request_id: request_id
    }
  end

  defp decode_event(
         {:missed, host, port, unit_id, serial, profile, version, key, ts, reason, attempts,
          words, request_id}
       ) do
    %MissedRead{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      profile: profile,
      profile_version: version,
      register_key: key,
      timestamp: datetime(ts),
      reason: reason,
      attempts: attempts,
      raw_words: words,
      request_id: request_id
    }
  end

  defp decode_event(
         {:firmware, host, port, unit_id, serial, product_code, ts, software, firmware_1,
          firmware_2, modbus_version}
       ) do
    %FirmwareRead{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      product_code: product_code,
      timestamp: datetime(ts),
      software: software,
      firmware_1: firmware_1,
      firmware_2: firmware_2,
      modbus_version: modbus_version
    }
  end

  # An outcome is atoms, an address tuple and integers (`ClockCheck.outcome/0`), already plain.
  defp decode_event({:clock_check, trigger, server, t1, t4, outcome}),
    do: %ClockCheck{
      trigger: trigger,
      server: server,
      t1: datetime(t1),
      t4: datetime(t4),
      outcome: outcome
    }

  defp decode_event(
         {:latency_day, host, port, unit_id, date, started, version, retries, timeouts, max_ms,
          buckets, {late_data, late_exceptions}, crc_trimmed}
       ) do
    %LatencyDay{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      date: Date.from_iso8601!(date),
      poller_started_at: datetime(started),
      buckets_version: version,
      retries: retries,
      timeouts: timeouts,
      max_ms: max_ms,
      buckets: buckets,
      late: %{data: late_data, exceptions: late_exceptions},
      crc_trimmed: crc_trimmed
    }
  end

  defp decode_event(
         {:stored_entry, host, port, unit_id, serial, product_code, profile, version, store,
          meter_time, interval_s, key, {sign, coef, exp}, slot, copied_at, request_id}
       )
       when store in [:history, :snapshot, :load_survey, :max_demand] do
    %StoredEntry{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      product_code: product_code,
      profile: profile,
      profile_version: version,
      store: store,
      meter_time: NaiveDateTime.from_iso8601!(meter_time),
      interval_s: interval_s,
      register_key: key,
      value: %Decimal{sign: sign, coef: coef, exp: exp},
      slot: slot,
      copied_at: datetime(copied_at),
      request_id: request_id
    }
  end

  defp decode_event(
         {:fill_result, request_id, host, port, unit_id, serial, store, gone_before, finished_at}
       )
       when store in [:history, :snapshot, :load_survey] do
    %FillResult{
      request_id: request_id,
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      store: store,
      gone_before: gone_before && NaiveDateTime.from_iso8601!(gone_before),
      finished_at: datetime(finished_at)
    }
  end

  defp decode_event(
         {:meter_clock_read, host, port, unit_id, serial, profile, version, meter_time,
          collector_at}
       ) do
    %MeterClockRead{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      profile: profile,
      profile_version: version,
      meter_time: NaiveDateTime.from_iso8601!(meter_time),
      collector_at: datetime(collector_at)
    }
  end

  defp decode_event(
         {:meter_clock_write, host, port, unit_id, serial, kind, written, sent_at, outcome,
          read_before_at, read_after_at}
       )
       when kind in [:adjust, :small_set] do
    %MeterClockWrite{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      kind: kind,
      written: NaiveDateTime.from_iso8601!(written),
      sent_at: datetime(sent_at),
      outcome: outcome,
      read_before_at: datetime(read_before_at),
      read_after_at: read_after_at && datetime(read_after_at)
    }
  end

  defp decode_event({:meter_utc_offset_read, host, port, unit_id, serial, read_at, outcome}) do
    %MeterUtcOffsetRead{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      meter_serial: serial,
      read_at: datetime(read_at),
      outcome: outcome
    }
  end

  defp decode_event(
         {:probe_read, host, port, unit_id, probed_at, profile, version, check, outcome}
       )
       when check in [:product_code, :serial, :energy_unit] do
    %ProbeRead{
      endpoint: %{host: host, port: port},
      unit_id: unit_id,
      probed_at: datetime(probed_at),
      profile: profile,
      profile_version: version,
      check: check,
      outcome: outcome
    }
  end

  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp naive(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)

  defp datetime(text) do
    {:ok, dt, 0} = DateTime.from_iso8601(text)
    dt
  end
end
