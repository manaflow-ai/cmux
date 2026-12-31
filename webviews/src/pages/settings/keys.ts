// Settings > Keys (design/settings-keys.md): the rows the card draws from `cmux.settings.keys.list`,
// which is `cmux keys ls --json` (cmux-tui cli/key_broker.rs) plus the key requests waiting for the
// person. Records never carry a value. Older records lack the newer fields (label, hosts, uses), so
// every field is read defensively here and the card only draws.
import type { KeyRecordWire, KeyRequestWire, KeysState } from "./ops";
import { intl } from "../../ui/intl";

export type KeyState = "live" | "expired" | "revoked";

/** One key's row. */
export type KeyRow = {
  id: string;
  label: string;
  /** The name agents use (`cmux keys use NAME`), when it differs from the label. */
  name: string | null;
  /** `local` keys keep a value on this Mac; a provider key (`cloudflare`) lives at the provider. */
  provider: string;
  purpose: string | null;
  /** The sites it may be sent to; empty: any. */
  hosts: string[];
  /** Where it was written or used: each store, then each use's target with its count. */
  places: string[];
  /** Who stored or minted it, and who asked for it, shortened for a person (``actorLabel``). */
  by: string | null;
  askedBy: string | null;
  createdAt: number | null;
  expiresAt: number | null;
  state: KeyState;
};

/** One waiting request's row. */
export type KeyRequestRow = {
  id: string;
  name: string;
  purpose: string;
  hosts: string[];
  requester: string;
  askedAt: number | null;
};

const stateOrder: Record<KeyState, number> = { live: 0, expired: 1, revoked: 2 };

function addUniquePlace(places: string[], seen: Set<string> | undefined, place: string): Set<string> | undefined {
  if (places.length === 0) {
    places.push(place);
    return seen;
  }
  if (!seen) seen = new Set(places);
  if (seen.has(place)) return seen;
  seen.add(place);
  places.push(place);
  return seen;
}

const PARSED_TIME_CACHE_LIMIT = 256;
const parsedTimeCache = new Map<string, number | null>();

function time(value: string | null | undefined): number | null {
  if (!value) return null;
  const cached = parsedTimeCache.get(value);
  if (cached !== undefined) return cached;
  const at = Date.parse(value);
  const parsed = Number.isFinite(at) ? at : null;
  if (parsedTimeCache.size >= PARSED_TIME_CACHE_LIMIT) {
    const oldest = parsedTimeCache.keys().next().value;
    if (oldest !== undefined) parsedTimeCache.delete(oldest);
  }
  parsedTimeCache.set(value, parsed);
  return parsed;
}

function strings(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const item = value[i];
    if (typeof item === "string" && item !== "") out.push(item);
  }
  return out;
}

/** A record's state: the CLI's, else from its expiry (an older CLI that did not say). */
export function keyState(record: KeyRecordWire, now: number): KeyState {
  if (record.state === "revoked" || record.state === "expired" || record.state === "live") return record.state;
  const expires = time(record.expires_at);
  return expires !== null && expires <= now ? "expired" : "live";
}

/** Who the CLI says did something (`CLAUDE_CODE_SESSION_ID=…`, `user=leo`), for a person: the
 * agent's product and the start of its session id, or the user's name. */
export function actorLabel(by: string | null | undefined): string | null {
  const text = by?.trim();
  if (!text) return null;
  const at = text.indexOf("=");
  if (at < 0) return text;
  const variable = text.slice(0, at);
  const value = text.slice(at + 1);
  const short = value.length > 8 ? value.slice(0, 8) : value;
  switch (variable) {
    case "user":
      return value;
    case "CLAUDE_CODE_SESSION_ID":
      return `Claude Code · ${short}`;
    case "CODEX_SESSION_ID":
      return `Codex · ${short}`;
    case "CMUX_SESSION_ID":
      return `cmux · ${short}`;
    case "ACPMUX_SESSION":
      return `acpmux · ${short}`;
    default:
      return value || text;
  }
}

/** The card's key rows: live first, then expired, then revoked; newest first within each (ties by
 * id, so the order never flickers). */
export function keyRows(state: KeysState | null | undefined, now: number): KeyRow[] {
  const keys = state?.keys;
  if (!keys || keys.length === 0) return [];
  const rows: KeyRow[] = [];
  for (let i = 0; i < keys.length; i += 1) {
    const record = keys[i];
    if (!record || typeof record.id !== "string" || record.id === "") continue;
    const name = record.name?.trim() || null;
    const label = record.label?.trim() || name || record.bucket?.trim() || record.id;
    const places: string[] = [];
    let seenPlaces: Set<string> | undefined;
    const stores = record.stores;
    if (Array.isArray(stores)) {
      for (let s = 0; s < stores.length; s += 1) {
        const item = stores[s];
        if (typeof item === "string" && item !== "") seenPlaces = addUniquePlace(places, seenPlaces, item);
      }
    }
    const rawUses = record.uses;
    if (Array.isArray(rawUses)) {
      for (let u = 0; u < rawUses.length; u += 1) {
        const use = rawUses[u];
        if (!use || typeof use.target !== "string" || use.target === "") continue;
        seenPlaces = addUniquePlace(
          places,
          seenPlaces,
          typeof use.count === "number" && use.count > 1 ? `${use.target} ×${use.count}` : use.target,
        );
      }
    }
    const expiresAt = time(record.expires_at);
    const state: KeyState =
      record.state === "revoked" || record.state === "expired" || record.state === "live"
        ? record.state
        : expiresAt !== null && expiresAt <= now
          ? "expired"
          : "live";
    rows.push({
      id: record.id,
      label,
      name: name && name !== label ? name : null,
      provider: record.provider || "local",
      purpose: record.purpose?.trim() || null,
      hosts: strings(record.hosts),
      places,
      by: actorLabel(record.by),
      askedBy: actorLabel(record.asked_by),
      createdAt: time(record.created_at),
      expiresAt,
      state,
    });
  }
  if (rows.length > 1) {
    const compareIds = intl.Collator().compare;
    const compareKeyRows = (a: KeyRow, b: KeyRow) =>
      stateOrder[a.state] - stateOrder[b.state] || (b.createdAt ?? 0) - (a.createdAt ?? 0) || compareIds(a.id, b.id);
    let ordered = true;
    for (let i = 1; i < rows.length; i += 1) {
      if (compareKeyRows(rows[i - 1]!, rows[i]!) > 0) {
        ordered = false;
        break;
      }
    }
    if (!ordered) rows.sort(compareKeyRows);
  }
  return rows;
}

/** `next` with each row equal to the one `previous` had for its id replaced by that one, so a memo
 * row whose key did not change skips a new read of the list. */
export function keepUnchangedKeys(previous: readonly KeyRow[], next: KeyRow[]): KeyRow[] {
  if (previous.length === 0 || next.length === 0) return next.slice();
  let held: Map<string, KeyRow> | undefined;
  const out: KeyRow[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const row = next[i]!;
    let old: KeyRow | undefined = previous[i];
    if (!old || old.id !== row.id) {
      if (!held) {
        held = new Map<string, KeyRow>();
        for (let j = 0; j < previous.length; j += 1) {
          const prev = previous[j]!;
          held.set(prev.id, prev);
        }
      }
      old = held.get(row.id);
    }
    out.push(old && sameKey(old, row) ? old : row);
  }
  return out;
}

function sameList(a: readonly string[], b: readonly string[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function sameKey(a: KeyRow, b: KeyRow): boolean {
  return (
    a.label === b.label &&
    a.name === b.name &&
    a.provider === b.provider &&
    a.purpose === b.purpose &&
    a.by === b.by &&
    a.askedBy === b.askedBy &&
    a.createdAt === b.createdAt &&
    a.expiresAt === b.expiresAt &&
    a.state === b.state &&
    sameList(a.hosts, b.hosts) &&
    sameList(a.places, b.places)
  );
}

/** The waiting requests, oldest first (the one asked first is answered first). */
export function keyRequestRows(state: KeysState | null | undefined): KeyRequestRow[] {
  const requests = state?.requests;
  if (!requests || requests.length === 0) return [];
  const rows: KeyRequestRow[] = [];
  for (let i = 0; i < requests.length; i += 1) {
    const request: KeyRequestWire | undefined = requests[i];
    if (!request || typeof request.id !== "string" || typeof request.name !== "string") continue;
    rows.push({
      id: request.id,
      name: request.name,
      purpose: request.purpose?.trim() ?? "",
      hosts: strings(request.hosts),
      requester: actorLabel(request.requester) ?? request.requester ?? "",
      askedAt: time(request.asked_at),
    });
  }
  if (rows.length > 1) {
    const compareIds = intl.Collator().compare;
    const compareKeyRequestRows = (a: KeyRequestRow, b: KeyRequestRow) =>
      (a.askedAt ?? 0) - (b.askedAt ?? 0) || compareIds(a.id, b.id);
    let ordered = true;
    for (let i = 1; i < rows.length; i += 1) {
      if (compareKeyRequestRows(rows[i - 1]!, rows[i]!) > 0) {
        ordered = false;
        break;
      }
    }
    if (!ordered) rows.sort(compareKeyRequestRows);
  }
  return rows;
}

const KEY_TIME_OPTS: Intl.DateTimeFormatOptions = { hour: "numeric", minute: "2-digit" };
const KEY_DATE_OPTS: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" };

/** A date in the page's locale: the day, and the time when it is today. */
export function keyDate(at: number, now: number, locale: string): string {
  const date = new Date(at);
  const nowDate = new Date(now);
  const sameDay =
    date.getFullYear() === nowDate.getFullYear() &&
    date.getMonth() === nowDate.getMonth() &&
    date.getDate() === nowDate.getDate();
  return intl.DateTimeFormat(locale, sameDay ? KEY_TIME_OPTS : KEY_DATE_OPTS).format(date);
}
