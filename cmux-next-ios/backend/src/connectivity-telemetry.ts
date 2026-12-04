/**
 * Per-account connection health telemetry stored inside the owner's own TeamHub Durable Object SQLite
 * (PROTOCOL.md "Connection telemetry"). Never mixes users, auto-purged on `DELETE /v1/me`, and strictly
 * bounded in row count and age so a long-lived account never bloats its hub.
 */

export type ConnectivityWindow = "1h" | "24h" | "7d" | "14d"

export const CONNECTIVITY_WINDOWS: Record<ConnectivityWindow, { ms: number; bucketMs: number }> = {
  "1h": { ms: 3_600_000, bucketMs: 5 * 60_000 },
  "24h": { ms: 24 * 3_600_000, bucketMs: 30 * 60_000 },
  "7d": { ms: 7 * 86_400_000, bucketMs: 4 * 3_600_000 },
  "14d": { ms: 14 * 86_400_000, bucketMs: 6 * 3_600_000 }
}

export const CONN_RETENTION_MS = 14 * 86_400_000
export const CONN_MAX_SAMPLES = 5_000
export const CONN_MAX_EVENTS = 2_000
export const CONN_MAX_BATCH = 32
const CONN_MAX_DETAIL = 128
const CONN_MAX_MS = 600_000
const SHORT_LIVED_MAX_S = 5
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const SAFE_DETAIL = /^[A-Za-z0-9._:/+-][A-Za-z0-9._:/+ -]{0,127}$/

export const CLIENT_EVENT_KINDS = new Set([
  "dial_start",
  "dial_ok",
  "dial_fail",
  "dial_cancel",
  "link_up",
  "link_drop",
  "short_lived_drop",
  "path_switch",
  "roam",
  "signaling_open",
  "signaling_drop",
  "signaling_keepalive_timeout",
  "probe_timeout",
  "standby_keep",
  "standby_promote",
  "token_refresh_ok",
  "token_refresh_fail",
  "auth_refused",
  "input_lane_degraded",
  "acpmux_recover"
])

export const HUB_EVENT_KINDS = new Set([
  "mac_connect",
  "mac_replace",
  "mac_disconnect",
  "mac_silent_closed",
  "signal_offline",
  "relay_session_ended"
])

const VALID_PATHS = new Set(["direct", "turn", "turn-tls", "hop", "https-relay", "none"])

export interface ConnSampleInput {
  at: number
  phoneId: string
  macId: string | null
  sessionId: string | null
  transport: string
  path: string
  reason: string
  endReason: string | null
  setupMs: number | null
  rttP50: number | null
  rttP95: number | null
  rttMax: number | null
  pings: number
  lost: number
  switches: number
  upS: number | null
  net: string | null
  egress: string | null
  echoP50: number | null
  echoP95: number | null
  spikeCount: number | null
  ingressColo: string | null
  hubColo: string | null
}

export interface ConnEventInput {
  at?: number
  macId?: string | null
  sessionId?: string | null
  kind: string
  detail?: string | null
  durationMs?: number | null
  path?: string | null
  rttMs?: number | null
}

export interface SanitizedConnEvent {
  at: number
  source: "hub" | "phone" | "mac"
  deviceId: string
  macId: string | null
  sessionId: string | null
  kind: string
  detail: string | null
  durationMs: number | null
  path: string | null
  rttMs: number | null
}

export interface ConnectivitySummary {
  window: ConnectivityWindow
  since: string
  now: string
  macId: string | null
  kpis: {
    samplesCount: number
    connectCount: number
    connectFailures: number
    connectSuccessRate: number | null
    endCount: number
    shortLivedDrops: number
    shortLivedDropRate: number | null
    setupP50Ms: number | null
    setupP95Ms: number | null
    rttP50Ms: number | null
    rttP95Ms: number | null
    lossRate: number | null
    pathSwitches: number
    signalingDrops: number
    silentReaps: number
    roamCount: number
    probeTimeouts: number
  }
  pathMix: Record<string, number>
  endReasons: Record<string, number>
  macs: Array<{
    deviceId: string
    name: string
    online: boolean
    quietMs: number | null
    lastSeenAt: string | null
    lastConnectAt: string | null
    connectsInWindow: number
    silentReaps: number
    lastPath: string | null
    rttP50Ms: number | null
    shortLivedDrops: number
  }>
}

export interface ConnectivitySeriesPoint {
  at: string
  samples: number
  rttP50Ms: number | null
  rttP95Ms: number | null
  setupP50Ms: number | null
  lossRate: number | null
  directCount: number
  turnCount: number
  relayCount: number
  switches: number
  drops: number
  shortLivedDrops: number
  signalingDrops: number
  roams: number
}

export interface ConnectivitySeries {
  window: ConnectivityWindow
  bucketMs: number
  since: string
  now: string
  macId: string | null
  buckets: Array<ConnectivitySeriesPoint>
}

export interface ConnectivityEventRecord {
  id: number
  at: string
  source: string
  deviceId: string
  macId: string | null
  macName: string | null
  sessionId: string | null
  kind: string
  detail: string | null
  durationMs: number | null
  path: string | null
  rttMs: number | null
}

export function parseConnectivityWindow(raw: string | null | undefined): ConnectivityWindow {
  if (raw === "1h" || raw === "24h" || raw === "7d" || raw === "14d") return raw
  return "24h"
}

export function initConnectivitySchema(sql: SqlStorage) {
  sql.exec(
    `CREATE TABLE IF NOT EXISTS conn_samples (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      at INTEGER NOT NULL,
      phone_id TEXT NOT NULL,
      mac_id TEXT,
      session_id TEXT,
      transport TEXT NOT NULL,
      path TEXT NOT NULL,
      reason TEXT NOT NULL,
      end_reason TEXT,
      setup_ms INTEGER,
      rtt_p50 INTEGER,
      rtt_p95 INTEGER,
      rtt_max INTEGER,
      pings INTEGER NOT NULL,
      lost INTEGER NOT NULL,
      switches INTEGER NOT NULL,
      up_s INTEGER,
      net TEXT,
      egress TEXT,
      echo_p50 INTEGER,
      echo_p95 INTEGER,
      spike_count INTEGER,
      ingress_colo TEXT,
      hub_colo TEXT
    )`
  )
  sql.exec(`CREATE INDEX IF NOT EXISTS conn_samples_at ON conn_samples (at DESC)`)
  sql.exec(
    `CREATE TABLE IF NOT EXISTS conn_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      at INTEGER NOT NULL,
      source TEXT NOT NULL,
      device_id TEXT NOT NULL,
      mac_id TEXT,
      session_id TEXT,
      kind TEXT NOT NULL,
      detail TEXT,
      duration_ms INTEGER,
      path TEXT,
      rtt_ms INTEGER
    )`
  )
  sql.exec(`CREATE INDEX IF NOT EXISTS conn_events_at ON conn_events (at DESC)`)
}

export function optUuid(v: unknown): string | null {
  if (typeof v !== "string") return null
  const lower = v.toLowerCase()
  return UUID.test(lower) ? lower : null
}

const optClampedInt = (v: unknown, max: number): number | null =>
  typeof v === "number" && Number.isFinite(v) && v >= 0 ? Math.min(Math.round(v), max) : null

export function sanitizeDetail(v: unknown): string | null {
  if (typeof v !== "string") return null
  const trimmed = v.trim().slice(0, CONN_MAX_DETAIL)
  if (!trimmed || !SAFE_DETAIL.test(trimmed)) return null
  return trimmed
}

export function parseClientEvents(raw: unknown, deviceId: string, source: "phone" | "mac", now: number): Array<SanitizedConnEvent> | null {
  if (!Array.isArray(raw) || raw.length === 0 || raw.length > CONN_MAX_BATCH) return null
  const out: Array<SanitizedConnEvent> = []
  const minAt = now - CONN_RETENTION_MS
  const maxAt = now + 60_000
  for (const item of raw) {
    if (typeof item !== "object" || item === null || Array.isArray(item)) continue
    const e = item as Record<string, unknown>
    if (typeof e.kind !== "string" || !CLIENT_EVENT_KINDS.has(e.kind)) continue
    const rawAt = typeof e.at === "number" && Number.isFinite(e.at) ? Math.round(e.at) : now
    const at = rawAt >= minAt && rawAt <= maxAt ? rawAt : now
    const macId = optUuid(e.macId) ?? (source === "mac" ? deviceId : null)
    const sessionId = optUuid(e.sessionId)
    const path = typeof e.path === "string" && VALID_PATHS.has(e.path) ? e.path : null
    out.push({
      at,
      source,
      deviceId,
      macId,
      sessionId,
      kind: e.kind,
      detail: sanitizeDetail(e.detail),
      durationMs: optClampedInt(e.durationMs, 30 * 86_400_000),
      path,
      rttMs: optClampedInt(e.rttMs, CONN_MAX_MS)
    })
  }
  return out
}

export function insertConnSample(sql: SqlStorage, s: ConnSampleInput) {
  sql.exec(
    `INSERT INTO conn_samples (
      at, phone_id, mac_id, session_id, transport, path, reason, end_reason,
      setup_ms, rtt_p50, rtt_p95, rtt_max, pings, lost, switches, up_s,
      net, egress, echo_p50, echo_p95, spike_count, ingress_colo, hub_colo
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    s.at,
    s.phoneId,
    s.macId,
    s.sessionId,
    s.transport,
    s.path,
    s.reason,
    s.endReason,
    s.setupMs,
    s.rttP50,
    s.rttP95,
    s.rttMax,
    s.pings,
    s.lost,
    s.switches,
    s.upS,
    s.net,
    s.egress,
    s.echoP50,
    s.echoP95,
    s.spikeCount,
    s.ingressColo,
    s.hubColo
  )
  pruneConnTable(sql, "conn_samples", s.at - CONN_RETENTION_MS, CONN_MAX_SAMPLES)
}

export function insertConnEvent(sql: SqlStorage, e: SanitizedConnEvent) {
  sql.exec(
    `INSERT INTO conn_events (at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    e.at,
    e.source,
    e.deviceId,
    e.macId,
    e.sessionId,
    e.kind,
    e.detail,
    e.durationMs,
    e.path,
    e.rttMs
  )
  pruneConnTable(sql, "conn_events", e.at - CONN_RETENTION_MS, CONN_MAX_EVENTS)
}

function pruneConnTable(sql: SqlStorage, table: "conn_samples" | "conn_events", cutoff: number, maxRows: number) {
  sql.exec(`DELETE FROM ${table} WHERE at < ?`, cutoff)
  const count = sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM ${table}`).toArray()[0]?.n ?? 0
  if (count > maxRows) {
    const excess = count - maxRows
    sql.exec(`DELETE FROM ${table} WHERE id IN (SELECT id FROM ${table} ORDER BY at ASC, id ASC LIMIT ?)`, excess)
  }
}

function percentile(values: Array<number>, p: number): number | null {
  if (values.length === 0) return null
  const sorted = [...values].sort((a, b) => a - b)
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))
  return sorted[idx]!
}

type SampleRow = {
  at: number
  mac_id: string | null
  path: string
  reason: string
  end_reason: string | null
  setup_ms: number | null
  rtt_p50: number | null
  rtt_p95: number | null
  pings: number
  lost: number
  switches: number
  up_s: number | null
}

type EventRow = {
  id: number
  at: number
  source: string
  device_id: string
  mac_id: string | null
  session_id: string | null
  kind: string
  detail: string | null
  duration_ms: number | null
  path: string | null
  rtt_ms: number | null
}

export interface LiveMacInfo {
  deviceId: string
  name: string
  online: boolean
  quietMs?: number
  lastSeenAt: string | null
  connects: ReadonlyArray<number>
}

export function buildConnectivitySummary(
  sql: SqlStorage,
  window: ConnectivityWindow,
  now: number,
  macId: string | null,
  liveMacs: ReadonlyArray<LiveMacInfo>
): ConnectivitySummary {
  const { ms } = CONNECTIVITY_WINDOWS[window]
  const since = now - ms
  const samples = (
    macId
      ? sql.exec<SampleRow>(
          `SELECT at, mac_id, path, reason, end_reason, setup_ms, rtt_p50, rtt_p95, pings, lost, switches, up_s
           FROM conn_samples WHERE at >= ? AND mac_id = ? ORDER BY at ASC`,
          since,
          macId
        )
      : sql.exec<SampleRow>(
          `SELECT at, mac_id, path, reason, end_reason, setup_ms, rtt_p50, rtt_p95, pings, lost, switches, up_s
           FROM conn_samples WHERE at >= ? ORDER BY at ASC`,
          since
        )
  ).toArray()

  const events = (
    macId
      ? sql.exec<EventRow>(
          `SELECT id, at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms
           FROM conn_events WHERE at >= ? AND (mac_id = ? OR device_id = ?) ORDER BY at ASC`,
          since,
          macId,
          macId
        )
      : sql.exec<EventRow>(
          `SELECT id, at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms
           FROM conn_events WHERE at >= ? ORDER BY at ASC`,
          since
        )
  ).toArray()

  const pathMix: Record<string, number> = { direct: 0, turn: 0, "turn-tls": 0, "https-relay": 0, hop: 0, none: 0 }
  const endReasons: Record<string, number> = { app: 0, keepalive: 0, transport: 0, other: 0 }
  const setupValues: number[] = []
  const rttP50Values: number[] = []
  const rttP95Values: number[] = []
  let firstSamples = 0
  let endCount = 0
  let shortLivedDrops = 0
  let totalPings = 0
  let totalLost = 0
  let pathSwitches = 0

  const perMacSamples = new Map<string, SampleRow[]>()

  for (const s of samples) {
    pathMix[s.path] = (pathMix[s.path] ?? 0) + 1
    if (s.reason === "first") {
      firstSamples++
      if (s.setup_ms !== null) setupValues.push(s.setup_ms)
    }
    if (s.reason === "end") {
      endCount++
      if (s.end_reason) endReasons[s.end_reason] = (endReasons[s.end_reason] ?? 0) + 1
      if (s.up_s !== null && s.up_s < SHORT_LIVED_MAX_S && s.end_reason !== "app") shortLivedDrops++
    }
    if (s.rtt_p50 !== null) rttP50Values.push(s.rtt_p50)
    if (s.rtt_p95 !== null) rttP95Values.push(s.rtt_p95)
    totalPings += s.pings
    totalLost += s.lost
    pathSwitches += s.switches
    if (s.mac_id) {
      let arr = perMacSamples.get(s.mac_id)
      if (!arr) {
        arr = []
        perMacSamples.set(s.mac_id, arr)
      }
      arr.push(s)
    }
  }

  let dialOkEvents = 0
  let dialFailEvents = 0
  let signalingDrops = 0
  let silentReaps = 0
  let roamCount = 0
  let probeTimeouts = 0
  let shortLivedEvents = 0
  const silentReapsByMac = new Map<string, number>()
  const connectsByMac = new Map<string, number>()

  for (const e of events) {
    if (e.kind === "dial_ok" || e.kind === "link_up") dialOkEvents++
    else if (e.kind === "dial_fail") dialFailEvents++
    else if (e.kind === "signaling_drop" || e.kind === "signaling_keepalive_timeout" || e.kind === "mac_disconnect") signalingDrops++
    else if (e.kind === "mac_silent_closed") {
      silentReaps++
      signalingDrops++
      const m = e.mac_id ?? e.device_id
      silentReapsByMac.set(m, (silentReapsByMac.get(m) ?? 0) + 1)
    } else if (e.kind === "roam") roamCount++
    else if (e.kind === "probe_timeout") probeTimeouts++
    else if (e.kind === "short_lived_drop") shortLivedEvents++
    else if (e.kind === "mac_connect" || e.kind === "mac_replace") {
      const m = e.mac_id ?? e.device_id
      connectsByMac.set(m, (connectsByMac.get(m) ?? 0) + 1)
    }
  }

  const connectCount = Math.max(firstSamples, dialOkEvents)
  const connectTotal = connectCount + dialFailEvents
  const totalShortLived = Math.max(shortLivedDrops, shortLivedEvents)

  const macs = liveMacs
    .filter((m) => !macId || m.deviceId === macId)
    .map((m) => {
      const msSamples = perMacSamples.get(m.deviceId) ?? []
      const last = msSamples.at(-1)
      const macRtts = msSamples.flatMap((x) => (x.rtt_p50 !== null ? [x.rtt_p50] : []))
      const macShortLived = msSamples.filter((x) => x.reason === "end" && x.up_s !== null && x.up_s < SHORT_LIVED_MAX_S && x.end_reason !== "app").length
      const lastConn = m.connects.length ? new Date(m.connects[m.connects.length - 1]!).toISOString() : null
      return {
        deviceId: m.deviceId,
        name: m.name,
        online: m.online,
        quietMs: m.online && m.quietMs !== undefined ? m.quietMs : null,
        lastSeenAt: m.lastSeenAt,
        lastConnectAt: lastConn,
        connectsInWindow: connectsByMac.get(m.deviceId) ?? m.connects.filter((t) => t >= since).length,
        silentReaps: silentReapsByMac.get(m.deviceId) ?? 0,
        lastPath: last?.path ?? null,
        rttP50Ms: percentile(macRtts, 50),
        shortLivedDrops: macShortLived
      }
    })

  return {
    window,
    since: new Date(since).toISOString(),
    now: new Date(now).toISOString(),
    macId,
    kpis: {
      samplesCount: samples.length,
      connectCount,
      connectFailures: dialFailEvents,
      connectSuccessRate: connectTotal > 0 ? Math.round((connectCount / connectTotal) * 10_000) / 10_000 : null,
      endCount,
      shortLivedDrops: totalShortLived,
      shortLivedDropRate: endCount > 0 ? Math.round((shortLivedDrops / endCount) * 10_000) / 10_000 : null,
      setupP50Ms: percentile(setupValues, 50),
      setupP95Ms: percentile(setupValues, 95),
      rttP50Ms: percentile(rttP50Values, 50),
      rttP95Ms: percentile(rttP95Values, 95),
      lossRate: totalPings > 0 ? Math.round((totalLost / totalPings) * 10_000) / 10_000 : null,
      pathSwitches,
      signalingDrops,
      silentReaps,
      roamCount,
      probeTimeouts
    },
    pathMix,
    endReasons,
    macs
  }
}

export function buildConnectivitySeries(
  sql: SqlStorage,
  window: ConnectivityWindow,
  now: number,
  macId: string | null
): ConnectivitySeries {
  const { ms, bucketMs } = CONNECTIVITY_WINDOWS[window]
  const since = Math.floor((now - ms) / bucketMs) * bucketMs
  const endBucket = Math.floor(now / bucketMs) * bucketMs

  const samples = (
    macId
      ? sql.exec<SampleRow>(
          `SELECT at, mac_id, path, reason, end_reason, setup_ms, rtt_p50, rtt_p95, pings, lost, switches, up_s
           FROM conn_samples WHERE at >= ? AND mac_id = ? ORDER BY at ASC`,
          since,
          macId
        )
      : sql.exec<SampleRow>(
          `SELECT at, mac_id, path, reason, end_reason, setup_ms, rtt_p50, rtt_p95, pings, lost, switches, up_s
           FROM conn_samples WHERE at >= ? ORDER BY at ASC`,
          since
        )
  ).toArray()

  const events = (
    macId
      ? sql.exec<EventRow>(
          `SELECT id, at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms
           FROM conn_events WHERE at >= ? AND (mac_id = ? OR device_id = ?) ORDER BY at ASC`,
          since,
          macId,
          macId
        )
      : sql.exec<EventRow>(
          `SELECT id, at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms
           FROM conn_events WHERE at >= ? ORDER BY at ASC`,
          since
        )
  ).toArray()

  type Accum = {
    samples: number
    rtts50: number[]
    rtts95: number[]
    setups: number[]
    pings: number
    lost: number
    directCount: number
    turnCount: number
    relayCount: number
    switches: number
    drops: number
    shortLivedDrops: number
    signalingDrops: number
    roams: number
  }
  const map = new Map<number, Accum>()
  const getBucket = (ts: number) => {
    const key = Math.floor(ts / bucketMs) * bucketMs
    let a = map.get(key)
    if (!a) {
      a = {
        samples: 0,
        rtts50: [],
        rtts95: [],
        setups: [],
        pings: 0,
        lost: 0,
        directCount: 0,
        turnCount: 0,
        relayCount: 0,
        switches: 0,
        drops: 0,
        shortLivedDrops: 0,
        signalingDrops: 0,
        roams: 0
      }
      map.set(key, a)
    }
    return a
  }

  for (let t = since; t <= endBucket; t += bucketMs) getBucket(t)

  for (const s of samples) {
    const b = getBucket(s.at)
    b.samples++
    if (s.rtt_p50 !== null) b.rtts50.push(s.rtt_p50)
    if (s.rtt_p95 !== null) b.rtts95.push(s.rtt_p95)
    if (s.reason === "first" && s.setup_ms !== null) b.setups.push(s.setup_ms)
    b.pings += s.pings
    b.lost += s.lost
    if (s.path === "direct") b.directCount++
    else if (s.path === "turn" || s.path === "turn-tls") b.turnCount++
    else if (s.path === "https-relay" || s.path === "hop") b.relayCount++
    b.switches += s.switches
    if (s.reason === "end" && s.end_reason !== "app") {
      b.drops++
      if (s.up_s !== null && s.up_s < SHORT_LIVED_MAX_S) b.shortLivedDrops++
    }
  }

  for (const e of events) {
    const b = getBucket(e.at)
    if (e.kind === "signaling_drop" || e.kind === "signaling_keepalive_timeout" || e.kind === "mac_disconnect" || e.kind === "mac_silent_closed")
      b.signalingDrops++
    else if (e.kind === "roam") b.roams++
    else if (e.kind === "link_drop") b.drops++
    else if (e.kind === "short_lived_drop") b.shortLivedDrops++
  }

  const buckets: ConnectivitySeriesPoint[] = [...map.entries()]
    .sort((a, b) => a[0] - b[0])
    .map(([ts, a]) => ({
      at: new Date(ts).toISOString(),
      samples: a.samples,
      rttP50Ms: percentile(a.rtts50, 50),
      rttP95Ms: percentile(a.rtts95, 95),
      setupP50Ms: percentile(a.setups, 50),
      lossRate: a.pings > 0 ? Math.round((a.lost / a.pings) * 10_000) / 10_000 : null,
      directCount: a.directCount,
      turnCount: a.turnCount,
      relayCount: a.relayCount,
      switches: a.switches,
      drops: a.drops,
      shortLivedDrops: a.shortLivedDrops,
      signalingDrops: a.signalingDrops,
      roams: a.roams
    }))

  return {
    window,
    bucketMs,
    since: new Date(since).toISOString(),
    now: new Date(now).toISOString(),
    macId,
    buckets
  }
}

export function listConnectivityEvents(
  sql: SqlStorage,
  window: ConnectivityWindow,
  now: number,
  macId: string | null,
  limit: number,
  macNames: ReadonlyMap<string, string>
): Array<ConnectivityEventRecord> {
  const { ms } = CONNECTIVITY_WINDOWS[window]
  const since = now - ms
  const cap = Math.min(Math.max(1, Math.round(limit)), 200)
  const rows = (
    macId
      ? sql.exec<EventRow>(
          `SELECT id, at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms
           FROM conn_events WHERE at >= ? AND (mac_id = ? OR device_id = ?) ORDER BY at DESC, id DESC LIMIT ?`,
          since,
          macId,
          macId,
          cap
        )
      : sql.exec<EventRow>(
          `SELECT id, at, source, device_id, mac_id, session_id, kind, detail, duration_ms, path, rtt_ms
           FROM conn_events WHERE at >= ? ORDER BY at DESC, id DESC LIMIT ?`,
          since,
          cap
        )
  ).toArray()

  return rows.map((r) => ({
    id: r.id,
    at: new Date(r.at).toISOString(),
    source: r.source,
    deviceId: r.device_id,
    macId: r.mac_id,
    macName: r.mac_id ? (macNames.get(r.mac_id) ?? null) : null,
    sessionId: r.session_id,
    kind: r.kind,
    detail: r.detail,
    durationMs: r.duration_ms,
    path: r.path,
    rttMs: r.rtt_ms
  }))
}
