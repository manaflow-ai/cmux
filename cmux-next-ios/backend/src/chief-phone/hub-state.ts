// What a user's hub (TeamHub, one per user and build space) keeps for Chief phone: the number, its owner and
// verify code, the call log, voicemail. SQLite tables made on first use; nothing here is in the database.

import {
  CALL_ID,
  DAY_MS,
  HOUR_MS,
  LIVE_CALL_MAX_MS,
  MAX_VOICEMAILS,
  PROVISIONS_PER_DAY,
  RECENT_CALLS,
  REFUSED_LINES_PER_DAY,
  VERIFY_STARTS_PER_HOUR,
  VERIFY_TRIES,
  VERIFY_TTL_MS,
  VOICEMAIL_TTL_MS,
  maskNumber,
  newCallId,
  newCode,
  sameString,
  type LineState
} from "./rules.ts"

export type CallKind = "answered" | "voicemail" | "refused" | "missed"

export interface LineRow {
  state: LineState
  number: string | null
  ref: string | null
  owner: string | null
  ownerVerified: boolean
  code: string | null
  codeExpires: number | null
  codeTries: number
}

export interface Recent {
  id: string
  at: string
  kind: CallKind
  seconds: number
}

export interface Voicemail {
  id: string
  at: string
  seconds: number
  from_masked: string
}

/** Voicemail audio is stored in pieces under SQLite's 2 MB value limit. */
const CHUNK = 512 * 1024

export class ChiefPhoneStore {
  constructor(private readonly sql: SqlStorage) {
    sql.exec(`CREATE TABLE IF NOT EXISTS chief_phone (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL, number TEXT, ref TEXT, owner TEXT,
      owner_verified INTEGER NOT NULL DEFAULT 0, code TEXT, code_expires INTEGER, code_tries INTEGER NOT NULL DEFAULT 0)`)
    // Counted events: `provision`, `verify_start`, `refused:<E.164 caller>`; rows older than a day go.
    sql.exec(`CREATE TABLE IF NOT EXISTS chief_phone_events (kind TEXT NOT NULL, at INTEGER NOT NULL)`)
    sql.exec(`CREATE TABLE IF NOT EXISTS chief_calls (id TEXT PRIMARY KEY, call_sid TEXT, at INTEGER NOT NULL, kind TEXT NOT NULL, seconds INTEGER NOT NULL DEFAULT 0,
      from_masked TEXT NOT NULL, live INTEGER NOT NULL DEFAULT 0, mac TEXT)`)
    sql.exec(`CREATE TABLE IF NOT EXISTS chief_voicemails (id TEXT PRIMARY KEY, at INTEGER NOT NULL, seconds INTEGER NOT NULL, from_masked TEXT NOT NULL, bytes INTEGER NOT NULL)`)
    sql.exec(`CREATE TABLE IF NOT EXISTS chief_voicemail_chunks (id TEXT NOT NULL, n INTEGER NOT NULL, data BLOB NOT NULL, PRIMARY KEY (id, n))`)
  }

  line(): LineRow {
    const r = this.sql
      .exec<{ state: string; number: string | null; ref: string | null; owner: string | null; owner_verified: number; code: string | null; code_expires: number | null; code_tries: number }>(
        `SELECT state, number, ref, owner, owner_verified, code, code_expires, code_tries FROM chief_phone WHERE id = 1`
      )
      .toArray()[0]
    if (!r) return { state: "off", number: null, ref: null, owner: null, ownerVerified: false, code: null, codeExpires: null, codeTries: 0 }
    return { state: r.state as LineState, number: r.number, ref: r.ref, owner: r.owner, ownerVerified: r.owner_verified === 1, code: r.code, codeExpires: r.code_expires, codeTries: r.code_tries }
  }

  private put(l: LineRow) {
    this.sql.exec(
      `INSERT INTO chief_phone (id, state, number, ref, owner, owner_verified, code, code_expires, code_tries) VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(id) DO UPDATE SET state = excluded.state, number = excluded.number, ref = excluded.ref, owner = excluded.owner, owner_verified = excluded.owner_verified,
         code = excluded.code, code_expires = excluded.code_expires, code_tries = excluded.code_tries`,
      l.state,
      l.number,
      l.ref,
      l.owner,
      l.ownerVerified ? 1 : 0,
      l.code,
      l.codeExpires,
      l.codeTries
    )
  }

  private count(kind: string, windowMs: number, now: number): number {
    return this.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM chief_phone_events WHERE kind = ? AND at > ?`, kind, now - windowMs).one().n
  }

  private note(kind: string, now: number) {
    this.sql.exec(`INSERT INTO chief_phone_events (kind, at) VALUES (?, ?)`, kind, now)
  }

  /** Expired voicemail, old events, call rows that can no longer be live. */
  sweep(now: number) {
    this.sql.exec(`DELETE FROM chief_phone_events WHERE at <= ?`, now - DAY_MS)
    this.sql.exec(`UPDATE chief_calls SET live = 0 WHERE live = 1 AND at < ?`, now - LIVE_CALL_MAX_MS)
    for (const r of this.sql.exec<{ id: string }>(`SELECT id FROM chief_voicemails WHERE at <= ?`, now - VOICEMAIL_TTL_MS).toArray()) this.voicemailDelete(r.id)
  }

  // ---- Number -------------------------------------------------------------------------------------------------

  provisionBegin(now: number): "ok" | "has_number" | "rate_limited" {
    const l = this.line()
    if (l.state !== "off") return "has_number"
    if (this.count("provision", DAY_MS, now) >= PROVISIONS_PER_DAY) return "rate_limited"
    this.note("provision", now)
    this.put({ ...l, state: "provisioning" })
    return "ok"
  }

  provisionDone(number: string, ref: string) {
    this.put({ ...this.line(), state: "active", number, ref })
  }

  provisionFailed() {
    if (this.line().state === "provisioning") this.sql.exec(`DELETE FROM chief_phone WHERE id = 1`)
  }

  /** Clears the number, owner, voicemail and call log; answers what the carrier must release. Provision counts stay. */
  release(): { number: string | null; ref: string | null } {
    const l = this.line()
    this.sql.exec(`DELETE FROM chief_phone WHERE id = 1`)
    this.sql.exec(`DELETE FROM chief_calls`)
    this.sql.exec(`DELETE FROM chief_voicemails`)
    this.sql.exec(`DELETE FROM chief_voicemail_chunks`)
    this.sql.exec(`DELETE FROM chief_phone_events WHERE kind <> 'provision'`)
    return { number: l.number, ref: l.ref }
  }

  setEnabled(enabled: boolean): "ok" | "no_number" {
    const l = this.line()
    if (l.state !== "active" && l.state !== "paused") return "no_number"
    this.put({ ...l, state: enabled ? "active" : "paused" })
    return "ok"
  }

  // ---- Owner --------------------------------------------------------------------------------------------------

  ownerStart(number: string, now: number): { code: string; expiresAt: number } | "no_number" | "rate_limited" {
    const l = this.line()
    if (l.state !== "active" && l.state !== "paused") return "no_number"
    if (this.count("verify_start", HOUR_MS, now) >= VERIFY_STARTS_PER_HOUR) return "rate_limited"
    this.note("verify_start", now)
    const code = newCode()
    this.put({ ...l, owner: number, ownerVerified: false, code, codeExpires: now + VERIFY_TTL_MS, codeTries: 0 })
    return { code, expiresAt: now + VERIFY_TTL_MS }
  }

  ownerClear() {
    this.put({ ...this.line(), owner: null, ownerVerified: false, code: null, codeExpires: null, codeTries: 0 })
  }

  /** The number waiting for its code, and whether its code still works. */
  pending(now: number): { number: string; live: boolean } | null {
    const l = this.line()
    if (!l.owner || l.ownerVerified || !l.code) return null
    return { number: l.owner, live: (l.codeExpires ?? 0) > now && l.codeTries < VERIFY_TRIES }
  }

  verifyDigits(from: string, digits: string, now: number): "verified" | "retry" | "give_up" | "not_pending" {
    const p = this.pending(now)
    if (!p || !p.live || p.number !== from) return "not_pending"
    const l = this.line()
    if (/^\d{6}$/.test(digits) && sameString(digits, l.code ?? "")) {
      this.put({ ...l, ownerVerified: true, code: null, codeExpires: null, codeTries: 0 })
      return "verified"
    }
    const tries = l.codeTries + 1
    this.put({ ...l, codeTries: tries })
    return tries >= VERIFY_TRIES ? "give_up" : "retry"
  }

  // ---- Calls ----------------------------------------------------------------------------------------------------

  refusedToday(from: string, now: number): number {
    return this.count(`refused:${from}`, DAY_MS, now)
  }

  noteRefused(from: string, now: number) {
    this.note(`refused:${from}`, now)
  }

  busy(now: number): boolean {
    return this.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM chief_calls WHERE live = 1 AND at > ?`, now - LIVE_CALL_MAX_MS).one().n > 0
  }

  /** A call row; `live` for a call that rings the Mac. */
  addCall(c: { callSid: string; kind: CallKind; fromMasked: string; live: boolean; mac?: string | null }, now: number): string {
    const id = newCallId()
    this.sql.exec(`INSERT INTO chief_calls (id, call_sid, at, kind, seconds, from_masked, live, mac) VALUES (?, ?, ?, ?, 0, ?, ?, ?)`, id, c.callSid, now, c.kind, c.fromMasked, c.live ? 1 : 0, c.mac ?? null)
    this.sql.exec(`DELETE FROM chief_calls WHERE id NOT IN (SELECT id FROM chief_calls ORDER BY at DESC LIMIT ?)`, RECENT_CALLS)
    return id
  }

  callOfSid(callSid: string): { id: string; live: boolean; kind: CallKind; fromMasked: string } | null {
    const r = this.sql.exec<{ id: string; live: number; kind: string; from_masked: string }>(`SELECT id, live, kind, from_masked FROM chief_calls WHERE call_sid = ? ORDER BY at DESC LIMIT 1`, callSid).toArray()[0]
    return r ? { id: r.id, live: r.live === 1, kind: r.kind as CallKind, fromMasked: r.from_masked } : null
  }

  /** The room's report: an answered call keeps its length; one the Mac never answered is missed until a voicemail. */
  callEnded(callId: string, answered: boolean, secs: number) {
    if (!CALL_ID.test(callId)) return
    this.sql.exec(`UPDATE chief_calls SET live = 0, kind = CASE WHEN kind = 'voicemail' THEN kind ELSE ? END, seconds = ? WHERE id = ?`, answered ? "answered" : "missed", Math.max(0, Math.floor(secs)), callId)
  }

  recent(): Array<Recent> {
    return this.sql
      .exec<{ id: string; at: number; kind: string; seconds: number }>(`SELECT id, at, kind, seconds FROM chief_calls ORDER BY at DESC LIMIT ?`, RECENT_CALLS)
      .toArray()
      .map((r) => ({ id: r.id, at: new Date(r.at).toISOString(), kind: r.kind as CallKind, seconds: r.seconds }))
  }

  // ---- Voicemail ------------------------------------------------------------------------------------------------

  /** Keeps a recording for the Mac; the oldest go past MAX_VOICEMAILS. Marks the call `voicemail`. */
  voicemailPut(callSid: string, from: string | null, audio: Uint8Array, secs: number, now: number): string {
    const call = this.callOfSid(callSid)
    const id = newCallId()
    const fromMasked = call?.fromMasked ?? (from ? maskNumber(from) : "unknown")
    this.sql.exec(`INSERT INTO chief_voicemails (id, at, seconds, from_masked, bytes) VALUES (?, ?, ?, ?, ?)`, id, now, Math.max(0, Math.floor(secs)), fromMasked, audio.byteLength)
    for (let i = 0, n = 0; i < audio.byteLength; i += CHUNK, n++) this.sql.exec(`INSERT INTO chief_voicemail_chunks (id, n, data) VALUES (?, ?, ?)`, id, n, audio.subarray(i, i + CHUNK))
    if (call) this.sql.exec(`UPDATE chief_calls SET kind = 'voicemail', live = 0, seconds = ? WHERE id = ?`, Math.max(0, Math.floor(secs)), call.id)
    else this.addCall({ callSid, kind: "voicemail", fromMasked, live: false }, now)
    for (const r of this.sql.exec<{ id: string }>(`SELECT id FROM chief_voicemails ORDER BY at DESC, rowid DESC LIMIT -1 OFFSET ?`, MAX_VOICEMAILS).toArray()) this.voicemailDelete(r.id)
    return id
  }

  waiting(): number {
    return this.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM chief_voicemails`).one().n
  }

  voicemails(): Array<Voicemail> {
    return this.sql
      .exec<{ id: string; at: number; seconds: number; from_masked: string }>(`SELECT id, at, seconds, from_masked FROM chief_voicemails ORDER BY at ASC, rowid ASC`)
      .toArray()
      .map((r) => ({ id: r.id, at: new Date(r.at).toISOString(), seconds: r.seconds, from_masked: r.from_masked }))
  }

  voicemailAudio(id: string): Uint8Array | null {
    const row = this.sql.exec<{ bytes: number }>(`SELECT bytes FROM chief_voicemails WHERE id = ?`, id).toArray()[0]
    if (!row) return null
    const out = new Uint8Array(row.bytes)
    let at = 0
    for (const c of this.sql.exec<{ data: ArrayBuffer }>(`SELECT data FROM chief_voicemail_chunks WHERE id = ? ORDER BY n`, id).toArray()) {
      const part = new Uint8Array(c.data)
      out.set(part.subarray(0, Math.max(0, row.bytes - at)), at)
      at += part.byteLength
    }
    return out
  }

  voicemailDelete(id: string): boolean {
    const had = this.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM chief_voicemails WHERE id = ?`, id).one().n > 0
    this.sql.exec(`DELETE FROM chief_voicemails WHERE id = ?`, id)
    this.sql.exec(`DELETE FROM chief_voicemail_chunks WHERE id = ?`, id)
    return had
  }

  /** Account deletion: every Chief phone row. */
  wipe() {
    for (const t of ["chief_phone", "chief_phone_events", "chief_calls", "chief_voicemails", "chief_voicemail_chunks"]) this.sql.exec(`DELETE FROM ${t}`)
  }
}
