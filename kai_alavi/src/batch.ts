import { type DecodeError, type Decoding, decodeValue } from "./decode";
import type { FirmwareName } from "./profile";
import { err, ok, type Result } from "./result";

// A `batch.v1`, shaped as `alavi`'s `Alavi.Wire` shapes it. It carries no collector id: the
// server knows the collector from the token.

export interface Endpoint {
  readonly host: string;
  readonly port: number;
}

/** A meter as the collector observes it in one round. */
export interface Meter {
  readonly endpoint: Endpoint;
  readonly unitId: number;
  /** The serial the meter reported this round, never one configured; null when none was read. */
  readonly serial: string | null;
  readonly profile: string;
  /** The version of `profile` its registers are read and decoded under. */
  readonly profileVersion: number;
}

/** A meter whose identity was read and passed this round: only such a meter has readings. */
export interface IdentifiedMeter extends Meter {
  readonly serial: string;
  /** The product code the meter reported this round. */
  readonly productCode: string;
}

export interface Reading {
  readonly meter: IdentifiedMeter;
  readonly registerKey: string;
  /** The collector's clock when the reply arrived. */
  readonly at: Date;
  /** A decimal string, never a number; its unit and kind are the profile version's entry's. */
  readonly value: string;
}

export type MissReason =
  | { readonly kind: "exception"; readonly code: number }
  | {
      readonly kind:
        | "timeout"
        | "closed"
        | "invalid_request"
        | "unexpected_response"
        | "malformed_response"
        | "bad_crc"
        | "malformed_frame";
    }
  | { readonly kind: "socket" | "unreachable" | "profile_mismatch"; readonly detail: string }
  | { readonly kind: "decode"; readonly error: DecodeError; readonly rawWords: readonly number[] };

export interface MissedRead {
  readonly meter: Meter;
  readonly registerKey: string;
  readonly at: Date;
  readonly reason: MissReason;
  /** 0 means the read was not tried: the meter or endpoint was already known unreachable. */
  readonly attempts: number;
}

/**
 * A meter's software and firmware names, read in a visit that also read its serial and product
 * code. A name is null where the meter did not give it: it answered blank or with text that is not
 * printable, or with exception 02 (no such register). A handheld reads the names on every visit.
 */
export interface FirmwareRead {
  readonly meter: IdentifiedMeter;
  /** The collector's clock when the names were read. */
  readonly at: Date;
  readonly names: { readonly [name in FirmwareName]: string | null };
}

interface CopiedEntry {
  readonly meter: IdentifiedMeter;
  /** The quantity's key in the store's section of the profile version, which holds its unit and kind. */
  readonly registerKey: string;
  /** The entry's stamp as the profile version decodes it: the meter's local time, with no zone. */
  readonly meterTime: string;
  /** A decimal string, never a number. */
  readonly value: string;
  /** The collector's clock when the reply arrived. */
  readonly copiedAt: Date;
}

interface SelectedEntry extends CopiedEntry {
  /** The selector value the entry was read at: evidence only, never the entry's identity. */
  readonly slot: number;
}

interface DatedEntry extends SelectedEntry {
  readonly store: "history" | "snapshot";
}

interface IntervalEntry extends SelectedEntry {
  readonly store: "load_survey";
  /** The interval's length; `meterTime` is its start. */
  readonly intervalS: number;
}

/** A maximum demand: `meterTime` is the time of that maximum. A current one has no selector, so no slot. */
interface DemandEntry extends CopiedEntry {
  readonly store: "max_demand";
  readonly slot?: number;
}

/** One quantity of one entry a meter stores, as copied. */
export type StoredEntry = DatedEntry | IntervalEntry | DemandEntry;

/** A read of a meter's own clock, beside the collector's. */
export interface MeterClockRead {
  readonly meter: IdentifiedMeter;
  /** The meter's local time as the profile version's `meter_clock` decodes it, with no zone. */
  readonly meterTime: string;
  /** The collector's clock when the reply arrived. */
  readonly at: Date;
}

/** The collector's clock status when every event in the batch was recorded. */
export interface Clock {
  readonly source: "ntp" | "rtc" | "unsynced";
  readonly lastSyncAt: Date | null;
}

/** The collector's buffer when the batch was sent, this batch included. */
export interface Backlog {
  readonly events: number;
  readonly bytes: number;
  readonly batches: number;
  readonly oldest: Date | null;
  readonly maxBytes: number;
  readonly refused: number;
  readonly discardedFiles: number;
  readonly quarantined: number;
}

export interface Batch {
  readonly id: string;
  readonly sentAt: Date;
  readonly clock: Clock;
  readonly backlog: Backlog;
  readonly readings: readonly Reading[];
  readonly missedReads: readonly MissedRead[];
  /** Each of these is left out of the batch when empty, as `alavi` leaves it out. */
  readonly firmwareReads?: readonly FirmwareRead[];
  readonly storedEntries?: readonly StoredEntry[];
  readonly meterClockReads?: readonly MeterClockRead[];
}

// contract: test/batch.test.ts "readRegister"
export const readRegister = (
  meter: IdentifiedMeter,
  register: Decoding & { readonly key: string },
  words: readonly number[],
  at: Date,
  attempts: number,
): Result<Reading, MissedRead> => {
  const decoded = decodeValue(register, words);
  const base = { meter, registerKey: register.key, at };
  return decoded.ok
    ? ok({ ...base, value: decoded.value })
    : err({ ...base, reason: { kind: "decode", error: decoded.error, rawWords: words }, attempts });
};

/** Whole seconds are written without a fraction; alavi writes microseconds. Both are date-times. */
const iso = (d: Date): string => d.toISOString().replace(".000Z", "Z");

const maxDetail = 200;

// The schema counts code points; slicing UTF-16 units could leave half a surrogate pair, which
// PostgreSQL's jsonb refuses, holding back the whole batch.
const cut = (detail: string): string => Array.from(detail).slice(0, maxDetail).join("");

const meterJson = (meter: Meter, registerKey: string, at: Date) => ({
  endpoint: { host: meter.endpoint.host, port: meter.endpoint.port },
  unit_id: meter.unitId,
  meter_serial: meter.serial,
  profile: meter.profile,
  profile_version: meter.profileVersion,
  register_key: registerKey,
  timestamp: iso(at),
});

const readingJson = (r: Reading) => ({
  ...meterJson(r.meter, r.registerKey, r.at),
  product_code: r.meter.productCode,
  value: r.value,
});

const reasonJson = (reason: MissReason) => {
  switch (reason.kind) {
    case "exception":
      return { reason: "exception", exception_code: reason.code, detail: null, raw_words: null };
    case "socket":
    case "unreachable":
    case "profile_mismatch":
      return { reason: reason.kind, exception_code: null, detail: cut(reason.detail), raw_words: null };
    case "decode":
      return { reason: "decode", exception_code: null, detail: reason.error, raw_words: [...reason.rawWords] };
    default:
      return { reason: reason.kind, exception_code: null, detail: null, raw_words: null };
  }
};

const missedJson = (m: MissedRead) => {
  const { raw_words, ...reason } = reasonJson(m.reason);
  return { ...meterJson(m.meter, m.registerKey, m.at), ...reason, attempts: m.attempts, raw_words };
};

const firmwareJson = (f: FirmwareRead) => ({
  endpoint: { host: f.meter.endpoint.host, port: f.meter.endpoint.port },
  unit_id: f.meter.unitId,
  meter_serial: f.meter.serial,
  product_code: f.meter.productCode,
  timestamp: iso(f.at),
  software: f.names.software,
  firmware_1: f.names.firmware_1,
  firmware_2: f.names.firmware_2,
  modbus_version: f.names.modbus_version,
});

const storedJson = (e: StoredEntry) => ({
  endpoint: { host: e.meter.endpoint.host, port: e.meter.endpoint.port },
  unit_id: e.meter.unitId,
  meter_serial: e.meter.serial,
  product_code: e.meter.productCode,
  profile: e.meter.profile,
  profile_version: e.meter.profileVersion,
  store: e.store,
  meter_time: e.meterTime,
  ...(e.store === "load_survey" ? { interval_s: e.intervalS } : {}),
  register_key: e.registerKey,
  value: e.value,
  ...(e.slot === undefined ? {} : { slot: e.slot }),
  copied_at: iso(e.copiedAt),
});

const meterClockJson = (r: MeterClockRead) => ({
  endpoint: { host: r.meter.endpoint.host, port: r.meter.endpoint.port },
  unit_id: r.meter.unitId,
  meter_serial: r.meter.serial,
  profile: r.meter.profile,
  profile_version: r.meter.profileVersion,
  meter_time: r.meterTime,
  collector_at: iso(r.at),
});

const firmwareReads = (reads: readonly FirmwareRead[] = []) =>
  reads.length === 0 ? {} : { firmware_reads: reads.map(firmwareJson) };

const storedEntries = (entries: readonly StoredEntry[] = []) =>
  entries.length === 0 ? {} : { stored_entries: entries.map(storedJson) };

const meterClockReads = (reads: readonly MeterClockRead[] = []) =>
  reads.length === 0 ? {} : { meter_clock_reads: reads.map(meterClockJson) };

// contract: test/batch.test.ts "batchJson"
export const batchJson = (b: Batch) => ({
  schema_version: 1,
  batch_id: b.id,
  sent_at: iso(b.sentAt),
  clock: { source: b.clock.source, last_sync_at: b.clock.lastSyncAt && iso(b.clock.lastSyncAt) },
  backlog: {
    events: b.backlog.events,
    bytes: b.backlog.bytes,
    batches: b.backlog.batches,
    oldest: b.backlog.oldest && iso(b.backlog.oldest),
    max_bytes: b.backlog.maxBytes,
    refused: b.backlog.refused,
    discarded_files: b.backlog.discardedFiles,
    quarantined: b.backlog.quarantined,
  },
  readings: b.readings.map(readingJson),
  missed_reads: b.missedReads.map(missedJson),
  ...firmwareReads(b.firmwareReads),
  ...storedEntries(b.storedEntries),
  ...meterClockReads(b.meterClockReads),
});
