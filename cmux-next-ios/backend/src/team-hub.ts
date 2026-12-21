import { DurableObject } from "cloudflare:workers"
import { primaryProject, type Caller } from "./auth.ts"
import { ALIVE_WITHIN_MS, macVerdict } from "./connectivity-alerts.ts"
import type { CachedIce } from "./ice.ts"
import type { Env } from "./env.ts"
import type { ActivityPlanEntry, LiveActivityTokens } from "./live-activity.ts"
import { MAILBOX_PENDING_LIMIT, MAILBOX_TTL_MS, MAILBOX_PAGE } from "./push.ts"
import { FREE_MAILBOX_LIMITS, type MailboxLimits } from "./mailbox-limits.ts";
import { failureLog, mayServeStale, MEMBER_TTL_MS, NON_MEMBER_TTL_MS } from "./membership.ts"
import { userTeams } from "./stack.ts"
import { locationHintOf, relayPlacement, relayRoomName } from "./placement.ts"
import { RegionLearner } from "./region-pick.ts"
import { FIRST_GRANT, MIB, MibBucket, newTicket, RELAY_CLOSE, ticketsMatch, userMibPerMinute, type BudgetAnswer, type MibBucketState } from "./relay-access.ts"
import { keyFingerprint, MinuteWindow, parseWakeResult, STANDBY_OPENS_PER_MINUTE, STANDBY_SKEW_MS, verifyStandby, WAKE_WAIT_MS, WAKES_PER_MINUTE, type WakeRequest } from "./standby.ts"

/** Per-socket identity, set by the Worker after auth and device checks (never by the client). */
export interface Attachment {
  userId: string
  /** The Stack project of `userId`; identity is the pair. */
  projectId: string
  deviceId: string
  kind: "mac" | "phone"
  modelKind?: string | null
  name: string
  /**
   * The team (or personal space) the socket was opened for: the team its device is registered in. It picks
   * which of the user's Macs this socket hears about (hello, presence); it never widens who can be reached.
   */
  teamId: string
  /** Set before the hub closes a socket that a newer connection of the same device replaced. */
  replaced?: boolean
  /** When the socket was accepted (ms): proof the device was awake then, before its first ping. */
  connectedAt?: number
  /** Where the socket's upgrade entered Cloudflare (set by the Worker from `req.cf`; link_stat log lines). */
  ingress?: Ingress
  /** The peer relay this Mac socket offers (`peer_relay`, PROTOCOL.md "Peer relays"): in its presence while it is open. */
  peerRelay?: { url: string; atMs: number }
  /**
   * The `awake` this Mac socket's team last heard in a `presence` frame (null: unknown), so the hub tells the team
   * when it flips (`announceFlips`) and says nothing otherwise. Absent until a frame was built for the socket.
   */
  announcedAwake?: boolean | null
}

/**
 * A Mac's standby socket (PROTOCOL.md "Starting cmux from a phone"): the helper that holds it while cmux is closed.
 * It has no `kind` and no `teamId`, so no signaling path (open, broadcast, admission, reap of Mac sockets) ever
 * takes it for the Mac's signaling socket; it is tagged `standby:<deviceId>`, never `<deviceId>`.
 */
interface StandbyAttachment {
  standby: true
  deviceId: string
  connectedAt: number
  replaced?: boolean
}

const standbyTag = (deviceId: string) => `standby:${deviceId}`

/** Cloudflare's codes for where a request entered: colo (`SJC`), country (`US`), continent (`NA`). */
export interface Ingress {
  colo: string | null
  country: string | null
  continent: string | null
  /** Cloudflare's geolocation of the client, rounded to 0.1 degree (about 11 km); relay placement only. */
  lat?: number | null
  lon?: number | null
  /** The client's network's AS number (`req.cf.asn`): with `colo`, the hub's central region pick keys on it (region-pick.ts). */
  asn?: number | null
  /** The client's own netcheck, round-trip ms per Durable Object region (`placement.ts` parseNetcheck). */
  rtt?: Partial<Record<string, number>>
}

/** The longest peer relay URL a `peer_relay` frame may name (PROTOCOL.md "Peer relays"). */
export const MAX_PEER_RELAY_URL = 512

const isHttpsUrl = (url: string) => {
  try {
    return new URL(url).protocol === "https:"
  } catch {
    return false
  }
}

/** The most a `link_stat` frame may be (PROTOCOL.md "Link stats"; the phone's are under 768 bytes). */
export const MAX_LINK_STAT_FRAME = 2048
/** A socket's stats closer together than this are dropped silently (the phone sends one a minute). */
export const LINK_STAT_MIN_GAP_MS = 5000
const LINK_STAT_TRANSPORTS = new Set(["wireguard", "webrtc", "tailnet"])
const LINK_STAT_PATHS = new Set(["direct", "turn", "turn-tls", "hop", "https-relay", "none"])
const LINK_STAT_REASONS = new Set(["first", "periodic", "path", "end"])
const LINK_STAT_ENDS = new Set(["app", "keepalive", "transport", "other"])
const LINK_STAT_NETS = new Set(["cellular", "other"])
// How the link left the device: through a proxy, or one that inspects TLS (absent: direct).
const LINK_STAT_EGRESS = new Set(["proxy", "inspected"])
/** Which protocol mapped the Mac's endpoint (PROTOCOL.md "Mapped endpoints"). */
const LINK_STAT_PORTMAP = new Set(["pcp", "nat-pmp", "upnp", "unknown"])
const LINK_STAT_MARKS = new Set([
  "signaling_open",
  "signaling_reused",
  "dial_start",
  "offer_sent",
  "answer_received",
  "wg_init_sent",
  "wg_resp_received",
  "endpoints_gathered",
  "ice_connected",
  "dtls_connected",
  "channel_open",
  "alive",
  "link_ready",
  "first_pong"
])
const LINK_STAT_MAX_MS = 600_000
/** `outboxUs` is in µs: the same 600 s (`cmux-mobile-link` `outbox_wait::MAX_US`). */
const LINK_STAT_MAX_US = 600_000_000
/** The most slow keys a `link_stat` carries (`cmux-mobile-link` `key_echo::MAX_SPIKES`). */
const LINK_STAT_MAX_SPIKES = 6
const LIB_VERSION = /^[0-9A-Za-z.+-]{1,32}$/

/**
 * The one log line of a phone's `link_stat` frame (PROTOCOL.md "Link stats"), or null for a malformed frame.
 * Every field is checked against a fixed set or clamped, so the line has a bounded size and only fixed words
 * and numbers from the client; nothing names a user, device, session or address.
 */
export function linkStatLine(f: Record<string, unknown>, kind: Attachment["kind"], ingress: Ingress | undefined, hubColo: string | null): Record<string, unknown> | null {
  const word = (v: unknown, allowed: Set<string>) => (typeof v === "string" && allowed.has(v) ? v : undefined)
  const num = (v: unknown, max: number) => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? Math.min(Math.round(v), max) : undefined)
  if (f.v !== 1) return null
  const transport = word(f.transport, LINK_STAT_TRANSPORTS)
  const path = word(f.path, LINK_STAT_PATHS)
  const reason = word(f.reason, LINK_STAT_REASONS)
  const pings = num(f.pings, 100_000)
  const lost = num(f.lost, 100_000)
  if (!transport || !path || !reason || pings === undefined || lost === undefined) return null
  const line: Record<string, unknown> = { event: "link_stat", v: 1, kind, transport, path, reason, pings, lost }
  const setupMs = num(f.setupMs, LINK_STAT_MAX_MS)
  if (setupMs !== undefined) line.setupMs = setupMs
  if (typeof f.marks === "object" && f.marks !== null && !Array.isArray(f.marks)) {
    const marks: Record<string, number> = {}
    for (const [name, at] of Object.entries(f.marks as Record<string, unknown>)) {
      const ms = num(at, LINK_STAT_MAX_MS)
      if (LINK_STAT_MARKS.has(name) && ms !== undefined) marks[name] = ms
    }
    if (Object.keys(marks).length) line.marks = marks
  }
  if (typeof f.rtt === "object" && f.rtt !== null) {
    const r = f.rtt as Record<string, unknown>
    const n = num(r.n, 100_000)
    const p50 = num(r.p50, LINK_STAT_MAX_MS)
    const p95 = num(r.p95, LINK_STAT_MAX_MS)
    const max = num(r.max, LINK_STAT_MAX_MS)
    if (n && p50 !== undefined && p95 !== undefined && max !== undefined) Object.assign(line, { rttN: n, rttP50: p50, rttP95: p95, rttMax: max })
  }
  if (typeof f.hop === "object" && f.hop !== null && !Array.isArray(f.hop)) {
    const h = f.hop as Record<string, unknown>
    const srttMs = num(h.srttMs, LINK_STAT_MAX_MS)
    const lossPermille = num(h.lossPermille, 1_000)
    const resent = num(h.resent, 100_000)
    const repaired = num(h.repaired, 100_000)
    if (srttMs !== undefined && lossPermille !== undefined && resent !== undefined && repaired !== undefined) {
      Object.assign(line, { hopSrttMs: srttMs, hopLossPermille: lossPermille, hopResent: resent, hopRepaired: repaired })
    }
  }
  const switches = num(f.switches, 10_000)
  if (switches !== undefined) line.switches = switches
  const net = word(f.net, LINK_STAT_NETS)
  if (net) line.net = net
  const egress = word(f.egress, LINK_STAT_EGRESS)
  if (egress) line.egress = egress
  const upS = num(f.upS, 30 * 86_400)
  if (upS !== undefined) line.upS = upS
  const end = reason === "end" ? word(f.end, LINK_STAT_ENDS) : undefined
  if (end) line.end = end
  if (typeof f.lib === "string" && LIB_VERSION.test(f.lib)) line.lib = f.lib
  if (typeof f.portmap === "object" && f.portmap !== null) {
    const p = f.portmap as Record<string, unknown>
    const by = word(p.by, LINK_STAT_PORTMAP)
    if (by && typeof p.used === "boolean") Object.assign(line, { portmapBy: by, portmapUsed: p.used })
  }
  // Keystroke round trips (PROTOCOL.md "Link stats", `echo`, `ack`, `spikes`) and the phone's outbox wait
  // (`outboxUs`, µs): flattened as `rtt` is.
  for (const [field, prefix, maxN, cap] of [
    ["echo", "echo", 100_000, LINK_STAT_MAX_MS],
    ["ack", "ack", 100_000, LINK_STAT_MAX_MS],
    ["outboxUs", "outboxUs", 100_000_000, LINK_STAT_MAX_US]
  ] as const) {
    const k = f[field]
    if (typeof k !== "object" || k === null || Array.isArray(k)) continue
    const r = k as Record<string, unknown>
    const n = num(r.n, maxN)
    const p50 = num(r.p50, cap)
    const p95 = num(r.p95, cap)
    const p99 = num(r.p99, cap)
    const max = num(r.max, cap)
    if (n && p50 !== undefined && p95 !== undefined && p99 !== undefined && max !== undefined) {
      Object.assign(line, { [`${prefix}N`]: n, [`${prefix}P50`]: p50, [`${prefix}P95`]: p95, [`${prefix}P99`]: p99, [`${prefix}Max`]: max })
    }
  }
  const spikeCount = num(f.spikeCount, 100_000)
  if (spikeCount) line.spikeCount = spikeCount
  if (Array.isArray(f.spikes)) {
    // [seconds since up, ack ms (-1: none yet), echo ms], at most LINK_STAT_MAX_SPIKES.
    const spikes: number[][] = []
    for (const s of f.spikes.slice(0, LINK_STAT_MAX_SPIKES)) {
      if (!Array.isArray(s) || s.length !== 3) continue
      const at = num(s[0], 30 * 86_400)
      const ack = s[1] === -1 ? -1 : num(s[1], LINK_STAT_MAX_MS)
      const echo = num(s[2], LINK_STAT_MAX_MS)
      if (at !== undefined && ack !== undefined && echo !== undefined) spikes.push([at, ack, echo])
    }
    if (spikes.length) line.spikes = spikes
  }
  Object.assign(line, { ingressColo: ingress?.colo ?? null, country: ingress?.country ?? null, continent: ingress?.continent ?? null, hubColo })
  return line
}

/**
 * The application ping a signaling client sends beside its WebSocket pings (PROTOCOL.md "Signaling
 * WebSocket"), answered by the runtime without waking the hub. Its time is how the hub knows a device is
 * awake: a Mac that sleeps keeps its socket half open (and so "online") but stops pinging.
 */
export const APP_PING = "ping"
export const APP_PONG = "pong"

/** Whether a Mac's signaling socket is open, and its last application ping that can speak for a moment. */
export interface MacLiveness {
  readonly connected: boolean
  /**
   * The last application ping (ms) of the socket that was open at the asked moment: the current socket when
   * it connected before that moment, else the last ping recorded when an earlier socket closed or was
   * replaced (a Mac that wakes from sleep reconnects, and its new pings say nothing about the sleep). Null
   * when that socket never pinged.
   */
  readonly lastPingAt: number | null
  /** Whether this Mac's host sends application pings at all (one that predates them never does). */
  readonly pings: boolean
  /** When the Mac's current signaling socket connected (ms), if connected: a host that restarted reconnects. */
  readonly connectedAt?: number | null
  /** The Mac's last signaling connects (ms, oldest first, at most 8): restarts inside a window, judged late. */
  readonly connects?: ReadonlyArray<number>
}

/** A sealed reply for a Mac (PROTOCOL.md "Reply mailbox"): the hub never holds a key that opens it. */
export interface MailboxItem {
  id: string
  mac: string
  from: string
  sealed: string
}

/** `seq` and `expiresAt` (ms) since API 0.18.0 ("Store and forward"): a phone that gets no `seq` talks to an older hub. */
export type MailboxPost = { queued: true; delivered: boolean; seq: number; expiresAt: number } | { error: "conflict" | "full" | "daily" }
type MailboxWhen = { seq?: number; expiresAt?: number }
/** `sig`: the Mac's identity signature over the outcome (PROTOCOL.md), which the phone checks; absent from an older Mac. */
export type MailboxState =
  | ({ state: "queued" | "expired" | "withdrawn" } & MailboxWhen)
  | ({ state: "applied"; sig?: string } & MailboxWhen)
  | ({ state: "rejected"; reason: string; sig?: string } & MailboxWhen)

/** `withdrawn`: taken back before the Mac had it; `delivered`: the Mac has it or may have it (already sent). */
export type MailboxWithdraw = "withdrawn" | "delivered" | "not_found" | "not_sender"

const MAX_ACK_RESULTS = 64
const ACK_REASON = /^[a-z_]{1,32}$/
const ACK_SIG = /^[0-9a-f]{128}$/

export interface MacPresence {
  deviceId: string
  name: string
  teamId: string
  online: boolean
  lastSeenAt: string | null
  ownerUserId: string
  /** Which computer the Mac runs on (PROTOCOL.md "Devices"); null when it never said. */
  machineId: string | null
  /**
   * How long ago (ms) the hub last heard the Mac's open socket: its connect or its last application ping
   * (PROTOCOL.md "Mac freshness"). Only while `online`. A Mac that pings every 15 s is under FRESH_MS; a
   * Mac that slept keeps its socket half open, so it stays `online` while this grows.
   */
  quietMs?: number
  /** The model kind from the device registration, for per-device glyphs. */
  kind?: string | null
  /** The Mac's standby socket is open (PROTOCOL.md "Starting cmux from a phone"): a paired phone may start cmux there. */
  standby?: boolean
  /** The peer relay the Mac offers its owner's other devices (PROTOCOL.md "Peer relays"); only while `online`. */
  peerRelay?: PeerRelayOffer
  /**
   * The hub's verdict on whether the online Mac is awake (PROTOCOL.md "Mac liveness"), by the rule the incident desk
   * uses (`macVerdict`): true when its open socket sent an application ping within ALIVE_WITHIN_MS, false when it
   * pings but went quiet (asleep: the socket is half open), null when it never pinged (a host that predates the
   * pings, or a connect that has not pinged yet). Only while `online`.
   */
  awake?: boolean | null
  /** How long ago (ms, at most LAST_PING_AGE_CAP_MS) the open socket's last application ping was; absent when it never pinged. */
  lastPingAgeMs?: number
  /**
   * Why the Mac went offline, as it said before it let go (PROTOCOL.md "Why a Mac is offline"): only for an offline
   * Mac, and for an online one whose half-open socket said `sleep` (asleep). Absent when it went away without saying.
   */
  offlineReason?: OfflineReason
  /** When the Mac said so (ISO 8601), with `offlineReason`. */
  offlineAt?: string
}

/**
 * Why a Mac said it is going offline (`going_offline`, PROTOCOL.md "Why a Mac is offline"): cmux quit, the Mac going to
 * sleep, iPhone connections turned off on it, or its account signed out. Only these words are ever stored or listed.
 */
export const OFFLINE_REASONS = ["quit", "sleep", "connections_off", "signed_out"] as const
export type OfflineReason = (typeof OFFLINE_REASONS)[number]
const isOfflineReason = (v: unknown): v is OfflineReason => typeof v === "string" && (OFFLINE_REASONS as ReadonlyArray<string>).includes(v)

/** A Mac's peer relay offer as presence carries it (cmux-mobile-link `peer_relay.rs` `PeerRelayOffer`). */
export interface PeerRelayOffer {
  deviceId: string
  userId: string
  url: string
  atMs: number
}

/**
 * A Mac heard within this is awake (PROTOCOL.md "Mac freshness"): one 15 s ping interval plus room for a slow
 * round trip, as the link's own FRESH_WITHIN (cmux-mobile-link `signaling.rs`). The phone decides; the hub
 * only reports `quietMs`.
 */
export const FRESH_MS = 18_000

/**
 * A Mac's socket the hub has not heard for this long is gone (cmux#52200): its network was cut or it slept, and
 * no close reached the hub (a silent drop leaves the socket half open forever). Six missed 15 s pings, and past
 * the Mac's own 40 s give-up (`KEEPALIVE_TIMEOUT` in cmux-mobile-link `signaling.rs`), so a Mac that is alive but
 * overloaded still reads "not responding" (`quietMs`) first. The hub closes the socket and phones hear the Mac
 * offline, last seen when it was last heard.
 */
export const GONE_MS = 90_000

/**
 * How long a Mac whose signaling socket closed without a `going_offline` is still listed online (`holdOffline`):
 * a Mac that reconnects within it is never announced offline. A signaling socket is a TCP connection that resets
 * a few times an hour on an ordinary network while the link beside it (peer to peer, or its own relay) is fine,
 * and the host reconnects at once: of 1,780 such reconnects in the host logs of one Mac (2026-10-21 to
 * 2026-12-10) half took under 1.8 s, 91% under 5 s and 95% under 8 s. Each announced blip made every phone
 * probe its working link with a 1.5 s deadline and close or redial it when a slow path missed that
 * ("Reconnecting" on a link that had not failed). A Mac that is really gone is announced this much later; one
 * that says why it goes (quit, sleep, sign-out) is announced at once, as before.
 */
export const OFFLINE_GRACE_MS = 8_000
/** The most `OFFLINE_GRACE_MS` may be set to: past this a phone would dial a Mac that is long gone. */
export const MAX_OFFLINE_GRACE_MS = 30_000

/** The flip alarm comes this long after the verdict can change, so a ping that was in flight is counted. */
export const FLIP_GRACE_MS = 1_000

/** `lastPingAgeMs` never says more than this: a Mac quiet this long is gone (GONE_MS) or asleep for a good while. */
export const LAST_PING_AGE_CAP_MS = 10 * 60_000

/** A device registration as the Worker hands it to the hub (POST /v1/devices). */
export interface HubDevice {
  deviceId: string
  /** The owner key of src/index.ts (`<sub>` or `<projectId>:<sub>`): must be this hub's owner. */
  ownerKey: string
  /** The build space of the registration ("" for stable): must be this hub's space. */
  space?: string
  kind: "mac" | "phone"
  modelKind?: string | null
  name: string
  teamId: string
  userId: string
  projectId: string
  /** The Mac's machine id after the registration (null: none). */
  machineId?: string | null
  /** Other builds on the same Mac that have its machine id in the database (claimed now or earlier). */
  claimed?: ReadonlyArray<string>
}

/** A Mac from the database, to seed a new hub's presence list (offline until it connects). */
export interface SeedMac {
  deviceId: string
  name: string
  teamId: string
  lastSeenAt: string | null
  machineId?: string | null
  modelKind?: string | null
}

// `wg-relay` (0.17.0): a side joined the session's WebSocket relay and asks its peer to join too (PROTOCOL.md
// "WebSocket relay"); forwarded like any signal of the session, and carrying nothing else.
const SIGNAL_KINDS = new Set(["webrtc-offer", "webrtc-answer", "webrtc-ice", "wg-init", "wg-resp", "wg-endpoints", "wg-relay", "tailnet-init", "tailnet-resp", "bye"])
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const SESSION_TTL_MS = 24 * 3600_000
const MAX_TEXT_FRAME = 64 * 1024
/**
 * The WireGuard relay frames (`[16 sessionId][16 to][datagram]`) are retired (PROTOCOL.md): WireGuard without a
 * UDP path uses TURN over TLS. An older client still sends them until its route is confirmed; each is dropped,
 * and its sender hears `relay_retired` at most once per socket and session in this interval. The error always
 * names the frame's session: a sessionless error would fail every dial that client has in progress.
 */
export const RELAY_ERROR_INTERVAL_MS = 5000

/** At most this many prewarmed session ids are remembered per hub instance; past it the set starts over. */
const PREWARMED_MAX = 1024

/**
 * Token buckets per socket, in memory only: text (signaling), and binary (an older client's retired relay
 * frames), which bounds how often a flood of them costs a refusal check; excess frames are dropped silently.
 */
export const BUCKETS = { text: { rate: 20, burst: 60 }, binary: { rate: 12000, burst: 24000 } } as const

/**
 * The Durable Object name of a user's hub: `user:` and the owner key (src/index.ts), never a client value. In a
 * dev build space (src/index.ts `spaceOf`) the space comes first, `dev:<slug>|user:<owner key>`, so each dev
 * build gets its own hub; stable and nightly (space "") keep the names their hubs always had. A space never
 * contains `|` and an owner key never starts with `dev:`, so two (space, owner) pairs never share a name.
 */
export const userHubName = (ownerKey: string, space = "") => (space ? `${space}|user:${ownerKey}` : `user:${ownerKey}`)

/**
 * Who a hub call is for: the owner key and the build space. A bare string is the owner key in the stable
 * space (""), the only form before build spaces. The hub accepts it only when (space, owner) names this very
 * object, so a call that leaves out a dev space is refused by a dev hub rather than served there.
 */
export type HubOwner = string | { readonly ownerKey: string; readonly space: string }
const ownerOf = (o: HubOwner): { ownerKey: string; space: string } => (typeof o === "string" ? { ownerKey: o, space: "" } : o)

/** A signaling session: its two devices, and each one's relay ticket (null for a session opened before tickets). */
interface SessionRow {
  initiator: string
  responder: string
  initiatorTicket: string | null
  responderTicket: string | null
  /** When the session's first signal was admitted (ms): a session lives `SESSION_TTL_MS`. */
  createdAt: number
}

/** Thrown when a call names a device of another owner than the hub's: a Worker bug, never served. */
export class WrongHubError extends Error {}

export const uuidToBytes = (id: string): Uint8Array => {
  const hex = id.replace(/-/g, "")
  const out = new Uint8Array(16)
  for (let i = 0; i < 16; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16)
  return out
}

export const bytesToUuid = (b: Uint8Array): string => {
  const h = [...b].map((x) => x.toString(16).padStart(2, "0")).join("")
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`
}

/**
 * One per user and build space (idFromName(userHubName(ownerKey, space)), PROTOCOL.md "Signaling WebSocket" and
 * "Build spaces"): signaling (introductions, `wg-endpoints`) and Mac presence among one user's own devices of
 * one build, on hibernating WebSockets.
 * The class keeps its old name so no Durable Object migration is needed; only the name it is reached by
 * changed (it was the team id). A hub only ever holds the devices of its owner: the first call binds the
 * owner key in storage and every later call naming another owner throws `WrongHubError`, so a routing bug
 * cannot mix two users' devices. SQLite holds Mac presence rows, registered devices and link sessions so a
 * hibernation wake keeps the admission state; the membership cache and rate buckets are memory only.
 */
export class TeamHub extends DurableObject<Env> {
  private readonly sql: SqlStorage
  private readonly members = new Map<string, { ok: boolean; at: number }>()
  /** Test only: `setOfflineGraceForTest`. */
  private offlineGraceForTest: number | undefined
  private readonly buckets = new WeakMap<WebSocket, { text: { t: number; at: number }; binary: { t: number; at: number } }>()
  private readonly sessions = new Map<string, SessionRow>()
  /** The owner's relay budget (`relayBudget`), loaded from storage after a wake, so a wake grants no fresh minute. */
  private relayBucket: MibBucket | undefined
  /** Budget requests this instance answered (`relayBudgetCalls`: tests and diagnostics). */
  private relayBudgetAsked = 0
  /** Deserialized attachments: read on every frame, and deserializing each time is the costly part. */
  private readonly attachments = new WeakMap<WebSocket, Attachment>()
  private colo: string | null | undefined
  private readonly relayErrors = new WeakMap<WebSocket, Map<string, number>>()
  /** When each socket's last `link_stat` was logged (memory only; a wake forgets, which costs one extra line). */
  private readonly linkStats = new WeakMap<WebSocket, number>()
  /** The open socket of each device, so a signal needs no socket scan (rebuilt lazily after hibernation). */
  private readonly live = new Map<string, WebSocket>()
  /** Sessions whose relay this instance prewarmed (`prewarmRelay`), in memory only. */
  private readonly prewarmed = new Set<string>()
  private ownerKey: string | null | undefined
  /** The central relay region pick's learner (RFD 0142 O2); its tables are made on first use, only with `LINK_RELAY_CENTRAL_PICK=on`. */
  private regionLearner: RegionLearner | undefined
  /** Standby socket opens per Mac, and wakes of this user (PROTOCOL.md "Starting cmux from a phone"); memory only. */
  private readonly standbyOpens = new MinuteWindow(STANDBY_OPENS_PER_MINUTE)
  private readonly wakeWindow = new MinuteWindow(WAKES_PER_MINUTE)
  /** Wakes sent to a standby socket, waiting for its `wake_result`, by request id. */
  private readonly pendingWakes = new Map<string, (r: { result: string; reason?: string }) => void>()

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env)
    this.sql = ctx.storage.sql
    this.schema()
    // Answered by the runtime, without waking the hub; getWebSocketAutoResponseTimestamp records it.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair(APP_PING, APP_PONG))
  }

  /** The tables (again after `retireTeamHub` deleted them: the constructor does not rerun while the object stays in memory). */
  private schema() {
    this.sql.exec(`CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`)
    this.sql.exec(`CREATE TABLE IF NOT EXISTS macs (device_id TEXT PRIMARY KEY, name TEXT NOT NULL, owner_user_id TEXT NOT NULL, last_seen_at INTEGER)`)
    this.sql.exec(`CREATE TABLE IF NOT EXISTS devices (device_id TEXT PRIMARY KEY, owner_key TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL)`)
    this.sql.exec(`CREATE TABLE IF NOT EXISTS sessions (session_id TEXT PRIMARY KEY, initiator TEXT NOT NULL, responder TEXT NOT NULL, created_at INTEGER NOT NULL)`)
    // Columns added after the tables first shipped (a hub created by older code has the tables without them).
    const addColumn = (table: string, column: string, type: "TEXT" | "INTEGER" = "TEXT") => {
      if (!this.sql.exec<{ name: string }>(`PRAGMA table_info(${table})`).toArray().some((c) => c.name === column)) this.sql.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${type}`)
    }
    addColumn("macs", "owner_project_id")
    addColumn("macs", "team_id")
    addColumn("devices", "team_id")
    addColumn("macs", "machine_id")
    addColumn("macs", "model_kind")
    addColumn("devices", "model_kind")
    // The last application ping of a Mac's closed or replaced socket (connectivity alerts, `macLiveness`).
    addColumn("macs", "last_ping_at")
    // The Mac's last signaling connects, JSON ms (connectivity alerts: a host that restarted).
    addColumn("macs", "connects")
    // Why the Mac said it was going offline and when (ms), until its next socket connects (`goingOffline`).
    addColumn("macs", "offline_reason")
    addColumn("macs", "offline_at", "INTEGER")
    // When a Mac whose socket closed without a word is announced offline (ms), unless it connects first (`holdOffline`).
    addColumn("macs", "offline_due", "INTEGER")
    // Devices deleted here, so a database read that raced the deletion cannot seed them back.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS forgotten (device_id TEXT PRIMARY KEY)`)
    // The last turn-ending push per Mac and session (`turnPushAllowed`); rows older than the window go.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS turn_pushes (key TEXT PRIMARY KEY, at INTEGER NOT NULL)`)
    // Sealed replies for a Mac (`mailboxPost`): queued until the Mac acknowledges one or it expires; a settled
    // row keeps only its state (the blob is cleared) until `keep_until`, so the phone can read the outcome.
    this.sql.exec(
      `CREATE TABLE IF NOT EXISTS mailbox (id TEXT PRIMARY KEY, mac TEXT NOT NULL, from_device TEXT NOT NULL, sealed TEXT NOT NULL,
        at INTEGER NOT NULL, expires_at INTEGER NOT NULL, keep_until INTEGER NOT NULL, state TEXT NOT NULL, reason TEXT)`
    )
    addColumn("mailbox", "sig")
    // Store and forward (PROTOCOL.md, API 0.18.0): the item's place in its (Mac, phone) order, and the Mac socket
    // (its `connectedAt`) it was last sent on, so a page goes once per socket. `mailbox_seq` keeps the last seq of a
    // pair after its items are gone, so a seq is never reused.
    addColumn("mailbox", "seq", "INTEGER")
    addColumn("mailbox", "sent_conn", "INTEGER")
    this.sql.exec(`CREATE TABLE IF NOT EXISTS mailbox_seq (mac TEXT NOT NULL, from_device TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY (mac, from_device))`)
    // Held posts per UTC day (`MailboxLimits.perDay`); only today's row is kept.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS mailbox_day (day TEXT PRIMARY KEY, n INTEGER NOT NULL)`)
    // Each party's relay ticket (PROTOCOL.md "WebSocket relay"), made when the session opens.
    addColumn("sessions", "initiator_ticket")
    addColumn("sessions", "responder_ticket")
    // Sessions whose relay object has had a join: their live relay sockets close when the session ends.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS relay_sessions (session_id TEXT PRIMARY KEY)`)
    // Each Mac's standby key (PROTOCOL.md "Starting cmux from a phone"): its public point and the newest
    // `issuedAtMs` a standby socket was opened with (an older one is a replay). Never in the database.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS standby_keys (device_id TEXT PRIMARY KEY, public_key TEXT NOT NULL, last_issued INTEGER NOT NULL, updated_at INTEGER NOT NULL)`)
    // Each phone's Live Activity push tokens (PROTOCOL.md "Live Activities"): one per Mac whose activity runs, and
    // the phone's push-to-start token under mac ''. Never in the database: they live as long as an activity.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS live_activity_tokens (phone TEXT NOT NULL, mac TEXT NOT NULL, token TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (phone, mac))`)
    // The last push-to-start per phone and Mac (`liveActivityPlan`); rows older than the window go.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS live_activity_starts (phone TEXT NOT NULL, mac TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (phone, mac))`)
  }

  // ---- RPC from the Worker -------------------------------------------------------------------

  // Used only on the reserved TURN cache object. Out-of-order writes from
  // different Worker isolates must keep the newer mint.
  async readIce(): Promise<CachedIce | undefined> {
    const entry = await this.ctx.storage.get<CachedIce>("turn-credentials")
    return entry && Date.now() < entry.usableUntil ? entry : undefined
  }

  async writeIce(entry: CachedIce): Promise<void> {
    await this.ctx.storage.transaction(async (tx) => {
      const current = await tx.get<CachedIce>("turn-credentials")
      if (entry.usableUntil <= Date.now() || (current && current.issuedAt > entry.issuedAt)) return
      await tx.put("turn-credentials", entry)
      await tx.setAlarm(entry.usableUntil)
    })
  }

  async alarm(): Promise<void> {
    let iceUntil: number | undefined
    await this.ctx.storage.transaction(async (tx) => {
      const entry = await tx.get<CachedIce>("turn-credentials")
      if (!entry) return
      if (Date.now() < entry.usableUntil) iceUntil = entry.usableUntil
      else await tx.delete("turn-credentials")
    })
    const reapAt = this.reapSilentMacs(Date.now())
    const flipAt = this.announceFlips(Date.now())
    const standbyAt = this.reapSilentStandby(Date.now())
    const offlineAt = this.announceHeldOffline(Date.now())
    const next = Math.min(iceUntil ?? Infinity, reapAt ?? Infinity, flipAt ?? Infinity, standbyAt ?? Infinity, offlineAt ?? Infinity)
    if (Number.isFinite(next)) await this.ctx.storage.setAlarm(next)
  }

  /**
   * Closes every Mac socket not heard for ``GONE_MS`` as gone (cmux#52200), and returns when the next open Mac
   * socket would be (undefined: none open). Only a socket of a host that pings: one that predates application
   * pings is never heard after its connect, and stays as before.
   */
  private reapSilentMacs(now: number): number | undefined {
    let next: number | undefined
    for (const ws of this.ctx.getWebSockets()) {
      const att = this.attach(ws)
      if (!att || att.kind !== "mac" || att.replaced || ws.readyState !== WebSocket.OPEN) continue
      const pinged = this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime()
      const heard = Math.max(att.connectedAt ?? 0, pinged ?? 0)
      if (!heard) continue
      if (pinged === undefined && this.recordedPing(att.deviceId) === null) {
        // No ping yet, none on record: a new host before its first ping (15 s), or one that predates them. Look again
        // when it would be due, so an alarm that came first does not end the chain and leave it never reaped.
        if (now - heard < GONE_MS) next = Math.min(next ?? Infinity, heard + GONE_MS)
        continue
      }
      if (now - heard < GONE_MS) {
        next = Math.min(next ?? Infinity, heard + GONE_MS)
        continue
      }
      this.recordPing(ws, att.deviceId)
      // Marked replaced first, so its close event (if one ever comes) does not announce it a second time.
      this.setAttach(ws, { ...att, replaced: true })
      try {
        // Never 4002: that is `removed`, and hostd stops for good on it (a quiet Mac only lost its connection).
        ws.close(4005, "silent")
      } catch {}
      if (this.live.get(att.deviceId) === ws) this.live.delete(att.deviceId)
      if (this.open(att.deviceId)) continue
      this.sql.exec(`UPDATE macs SET last_seen_at = ? WHERE device_id = ?`, heard, att.deviceId)
      const mac = this.macRow(att.deviceId)
      console.log(JSON.stringify({ event: "mac_silent_closed", deviceId: att.deviceId, quietMs: now - heard }))
      if (mac) this.broadcast(mac.team_id, JSON.stringify({ type: "presence", mac: this.presenceOf(att.deviceId) }), ws)
    }
    return next
  }

  /**
   * Tells the team when an open Mac socket's verdict changed from what it last heard (PROTOCOL.md "Mac liveness"):
   * awake to asleep (no ping within ALIVE_WITHIN_MS, the socket still half open), or, when the hub happens to be
   * awake, asleep to awake again. The frame is the ordinary `presence` (its `awake` and `lastPingAgeMs`). Returns when
   * the next awake-to-asleep flip could be, for the alarm; undefined when none can or nobody is listening.
   *
   * This adds no wake of its own beyond one alarm chain, and only while a phone socket of the Mac's team is open
   * (a hub with no phone listening schedules exactly what it did before): the alarm that was already armed for the
   * reap, and the ones `armFlip` adds, each compute the verdicts of the open Mac sockets and send nothing when nothing
   * flipped. A Mac that never pinged has no verdict to flip.
   */
  private announceFlips(now: number): number | undefined {
    let next: number | undefined
    for (const ws of this.ctx.getWebSockets()) {
      const att = this.attach(ws)
      if (!att || att.kind !== "mac" || att.replaced || ws.readyState !== WebSocket.OPEN) continue
      const { awake } = this.liveness(ws, now)
      if (awake === null) continue
      if ((awake === false) !== (att.announcedAwake === false)) {
        const mac = this.macRow(att.deviceId)
        if (mac) this.broadcast(mac.team_id, JSON.stringify({ type: "presence", mac: this.presenceOf(att.deviceId, now) }))
      }
      const pinged = this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime()
      if (awake && pinged !== undefined && this.listening(att.teamId)) next = Math.min(next ?? Infinity, pinged + ALIVE_WITHIN_MS + FLIP_GRACE_MS)
    }
    return next
  }

  /** Whether a phone socket of `teamId` is open: someone is there to hear a Mac fall asleep. */
  private listening(teamId: string): boolean {
    return this.ctx.getWebSockets().some((ws) => {
      const att = this.attach(ws)
      return !!att && att.kind === "phone" && !att.replaced && att.teamId === teamId && ws.readyState === WebSocket.OPEN
    })
  }

  /** Arms the alarm that checks the team's Macs for a flip, when a phone is listening (called when a socket joins). */
  private async armFlip(teamId: string) {
    if (!this.listening(teamId)) return
    let at: number | undefined
    for (const ws of this.ctx.getWebSockets()) {
      const att = this.attach(ws)
      if (!att || att.kind !== "mac" || att.replaced || att.teamId !== teamId || ws.readyState !== WebSocket.OPEN) continue
      // The last ping when there is one, else the connect: a Mac that connected and pinged by then is checked then.
      const heard = this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? att.connectedAt
      if (heard) at = Math.min(at ?? Infinity, heard + ALIVE_WITHIN_MS + FLIP_GRACE_MS)
    }
    if (at !== undefined) await this.armReap(Math.max(at, Date.now() + FLIP_GRACE_MS))
  }

  /** Closes every standby socket not heard for ``GONE_MS`` (4005 `silent`), and returns when the next one would be. */
  private reapSilentStandby(now: number): number | undefined {
    let next: number | undefined
    for (const ws of this.ctx.getWebSockets()) {
      const att = this.standbyOf(ws)
      if (!att || att.replaced || ws.readyState !== WebSocket.OPEN) continue
      const heard = Math.max(att.connectedAt, this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? 0)
      if (now - heard < GONE_MS) {
        next = Math.min(next ?? Infinity, heard + GONE_MS)
        continue
      }
      this.closeStandby(ws, 4005, "silent")
    }
    return next
  }

  /** Makes sure an alarm comes by `at` (a Mac socket's reap or flip deadline), keeping an earlier one. */
  private async armReap(at: number) {
    const current = await this.ctx.storage.getAlarm()
    if (current === null || current > at) await this.ctx.storage.setAlarm(at)
  }

  /**
   * Team membership through Stack, cached 60 s (15 s for a refusal) per team. Throws when Stack fails, unless the
   * rule in membership.ts lets this hub's last "member" answer stand in (`MEMBERSHIP_STALE_OK_MS`, 0 by default:
   * never). The cache is this hub's memory: it is the answer Stack gave this same user for this team.
   */
  async isMember(teamId: string, caller: Caller, owner: HubOwner): Promise<boolean> {
    this.bind(owner)
    const hit = this.members.get(teamId)
    const now = Date.now()
    if (hit && now - hit.at < (hit.ok ? MEMBER_TTL_MS : NON_MEMBER_TTL_MS)) return hit.ok
    let ok: boolean
    try {
      ok = (await userTeams(this.env, caller)).includes(teamId)
    } catch (e) {
      if (hit?.ok && mayServeStale(this.env, e, hit.at, Date.now())) {
        console.log(failureLog(e, "stale", Date.now() - hit.at))
        return true
      }
      console.log(failureLog(e, "none"))
      throw e
    }
    this.members.set(teamId, { ok, at: Date.now() })
    return ok
  }

  /**
   * A device registered (POST /v1/devices): admits its signal socket here later without a database round trip.
   * A Mac that changed team has its socket closed with 4001 `moved` (it reconnects for its new team) and the
   * sockets of its old team hear it `removed`. A phone's open socket stays, as with team hubs: its links keep
   * signaling (admission is by user), and it hears its old team's presence until it reconnects. A Mac that is
   * new, renamed or moved is announced to the sockets of its team.
   */
  async register(d: HubDevice): Promise<void> {
    this.bind({ ownerKey: d.ownerKey, space: d.space ?? "" })
    this.sql.exec(`DELETE FROM forgotten WHERE device_id = ?`, d.deviceId)
    const prevTeam = this.sql.exec<{ team_id: string | null }>(`SELECT team_id FROM devices WHERE device_id = ?`, d.deviceId).toArray()[0]?.team_id ?? null
    const prevMac = this.macRow(d.deviceId)
    const oldTeam = prevTeam ?? prevMac?.team_id ?? null
    this.sql.exec(
      `INSERT INTO devices (device_id, owner_key, kind, name, team_id, model_kind) VALUES (?, ?, ?, ?, ?, ?)
       ON CONFLICT(device_id) DO UPDATE SET owner_key = excluded.owner_key, kind = excluded.kind, name = excluded.name, team_id = excluded.team_id, model_kind = COALESCE(excluded.model_kind, devices.model_kind)`,
      d.deviceId,
      d.ownerKey,
      d.kind,
      d.name,
      d.teamId,
      d.modelKind ?? null
    )
    const moved = oldTeam !== null && oldTeam !== d.teamId
    if (moved && d.kind === "mac") {
      for (const ws of this.ctx.getWebSockets(d.deviceId)) {
        this.setAttach(ws, { ...this.attach(ws), replaced: true })
        try {
          ws.close(4001, "moved")
        } catch {}
      }
      this.live.delete(d.deviceId)
      if (prevMac) this.broadcast(oldTeam, JSON.stringify({ type: "presence", mac: { ...this.presenceOf(d.deviceId), removed: true } }))
    }
    if (d.kind !== "mac") {
      // A Mac re-registered as a phone (not a real flow): it no longer appears in presence.
      if (prevMac) this.sql.exec(`DELETE FROM macs WHERE device_id = ?`, d.deviceId)
      return
    }
    const machineId = d.machineId ?? null
    this.sql.exec(
      `INSERT INTO macs (device_id, name, owner_user_id, owner_project_id, team_id, last_seen_at, machine_id, model_kind) VALUES (?, ?, ?, ?, ?, NULL, ?, ?)
       ON CONFLICT(device_id) DO UPDATE SET name = excluded.name, owner_user_id = excluded.owner_user_id, owner_project_id = excluded.owner_project_id, team_id = excluded.team_id, machine_id = excluded.machine_id, model_kind = COALESCE(excluded.model_kind, macs.model_kind)`,
      d.deviceId,
      d.name,
      d.userId,
      d.projectId,
      d.teamId,
      machineId,
      d.modelKind ?? null
    )
    if (!prevMac || prevMac.name !== d.name || moved || prevMac.team_id !== d.teamId || (prevMac.machine_id ?? null) !== machineId || (d.modelKind != null && prevMac.model_kind !== d.modelKind))
      this.broadcast(d.teamId, JSON.stringify({ type: "presence", mac: this.presenceOf(d.deviceId) }))
    // Older builds on the same Mac now listed as that computer's: their sockets' phones hear it.
    for (const id of d.claimed ?? []) {
      const sibling = this.macRow(id)
      // A row that has a machine id keeps it (the database never replaces one either).
      if (!sibling || sibling.machine_id) continue
      this.sql.exec(`UPDATE macs SET machine_id = ? WHERE device_id = ?`, machineId, id)
      this.broadcast(sibling.team_id, JSON.stringify({ type: "presence", mac: this.presenceOf(id) }))
    }
  }

  /**
   * The owner's Macs from the database, once per hub: a new hub (every user's first after the move from team
   * hubs) would otherwise list no offline Mac in `hello` until each registers again. Rows the hub already has
   * win, and a device deleted here since (the database read may have raced the deletion) is not brought back.
   */
  async seed(hubOwner: HubOwner, owner: { userId: string; projectId: string }, macs: ReadonlyArray<SeedMac>): Promise<void> {
    this.bind(hubOwner)
    if (this.seeded()) return
    for (const m of macs)
      this.sql.exec(
        `INSERT INTO macs (device_id, name, owner_user_id, owner_project_id, team_id, last_seen_at, machine_id, model_kind)
         SELECT ?, ?, ?, ?, ?, ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM forgotten WHERE device_id = ?) ON CONFLICT(device_id) DO NOTHING`,
        m.deviceId,
        m.name,
        owner.userId,
        owner.projectId,
        m.teamId,
        m.lastSeenAt ? Date.parse(m.lastSeenAt) : null,
        m.machineId ?? null,
        m.modelKind ?? null,
        m.deviceId
      )
    this.sql.exec(`INSERT INTO meta (key, value) VALUES ('seeded', '1') ON CONFLICT(key) DO UPDATE SET value = excluded.value`)
  }

  /**
   * A device was deleted (PROTOCOL.md `DELETE /v1/devices/:deviceId`): drop a Mac from presence with a last
   * `removed` frame, close the device's socket with 4002 `removed`, and end its signaling sessions.
   */
  async forgetDevice(owner: HubOwner, deviceId: string): Promise<void> {
    this.bind(owner)
    this.sql.exec(`DELETE FROM devices WHERE device_id = ?`, deviceId)
    this.sql.exec(`INSERT INTO forgotten (device_id) VALUES (?) ON CONFLICT(device_id) DO NOTHING`, deviceId)
    const mac = this.macRow(deviceId)
    if (mac) {
      this.sql.exec(`DELETE FROM macs WHERE device_id = ?`, deviceId)
      const lastSeenAt = mac.last_seen_at ? new Date(mac.last_seen_at).toISOString() : null
      this.broadcast(mac.team_id, JSON.stringify({ type: "presence", mac: { deviceId, name: mac.name, online: false, lastSeenAt, removed: true } }))
    }
    for (const ws of this.ctx.getWebSockets(deviceId)) {
      this.setAttach(ws, { ...this.attach(ws), replaced: true })
      try {
        ws.close(4002, "removed")
      } catch {}
    }
    this.live.delete(deviceId)
    // Its standby key goes too, and the helper's socket with it (PROTOCOL.md "Starting cmux from a phone").
    this.sql.exec(`DELETE FROM standby_keys WHERE device_id = ?`, deviceId)
    for (const ws of this.ctx.getWebSockets(standbyTag(deviceId))) this.closeStandby(ws, 4002, "removed", false)
    for (const r of this.sql.exec<{ session_id: string }>(`SELECT session_id FROM sessions WHERE initiator = ? OR responder = ?`, deviceId, deviceId).toArray()) {
      this.sessions.delete(r.session_id)
      this.closeRelay(r.session_id, RELAY_CLOSE.removed, "removed")
    }
    this.sql.exec(`DELETE FROM sessions WHERE initiator = ? OR responder = ?`, deviceId, deviceId)
    // A removed phone's replies never reach a Mac, and a removed Mac's queue goes with it.
    this.sql.exec(`DELETE FROM mailbox WHERE mac = ? OR from_device = ?`, deviceId, deviceId)
    this.sql.exec(`DELETE FROM mailbox_seq WHERE mac = ? OR from_device = ?`, deviceId, deviceId)
    // A removed phone's activity tokens, and every phone's token for a removed Mac.
    this.sql.exec(`DELETE FROM live_activity_tokens WHERE phone = ? OR mac = ?`, deviceId, deviceId)
    this.sql.exec(`DELETE FROM live_activity_starts WHERE phone = ? OR mac = ?`, deviceId, deviceId)
  }

  /**
   * `PUT /v1/devices/:deviceId/push` with `liveActivities` (PROTOCOL.md "Live Activities"): replaces the phone's
   * activity tokens; null forgets them (`DELETE .../push` too). The route checked the Mac ids are the owner's.
   */
  async setLiveActivities(owner: HubOwner, phone: string, tokens: LiveActivityTokens | null): Promise<void> {
    this.bind(owner)
    const now = Date.now()
    this.sql.exec(`DELETE FROM live_activity_tokens WHERE phone = ?`, phone)
    if (!tokens) return
    if (tokens.pushToStart) this.sql.exec(`INSERT INTO live_activity_tokens (phone, mac, token, updated_at) VALUES (?, '', ?, ?)`, phone, tokens.pushToStart, now)
    for (const [mac, token] of Object.entries(tokens.activities))
      this.sql.exec(`INSERT INTO live_activity_tokens (phone, mac, token, updated_at) VALUES (?, ?, ?, ?)`, phone, mac, token, now)
  }

  /**
   * A notify from `mac` (PROTOCOL.md "Live Activities"): per phone, its activity token for the Mac, else its
   * push-to-start token when `mayStart` and no start for this Mac and phone went in the last `windowMs` (taking
   * the window now, so two notifies at once start one activity).
   */
  async liveActivityPlan(owner: HubOwner, mac: string, phones: ReadonlyArray<{ phone: string; mayStart: boolean }>, windowMs: number): Promise<Array<ActivityPlanEntry>> {
    this.bind(owner)
    const now = Date.now()
    this.sql.exec(`DELETE FROM live_activity_starts WHERE at <= ?`, now - windowMs)
    const out: Array<ActivityPlanEntry> = []
    for (const { phone, mayStart } of phones) {
      const rows = this.sql.exec<{ mac: string; token: string }>(`SELECT mac, token FROM live_activity_tokens WHERE phone = ? AND mac IN (?, '')`, phone, mac).toArray()
      const activity = rows.find((r) => r.mac === mac)?.token
      if (activity) {
        out.push({ phone, activity })
        continue
      }
      const start = rows.find((r) => r.mac === "")?.token
      if (!mayStart || !start) continue
      if (this.sql.exec(`SELECT 1 FROM live_activity_starts WHERE phone = ? AND mac = ?`, phone, mac).toArray().length > 0) continue
      this.sql.exec(`INSERT INTO live_activity_starts (phone, mac, at) VALUES (?, ?, ?)`, phone, mac, now)
      out.push({ phone, start })
    }
    return out
  }

  /** Forgets activity tokens APNs reported gone (the activity ended, or the token expired). */
  async dropLiveActivityTokens(owner: HubOwner, tokens: ReadonlyArray<string>): Promise<void> {
    this.bind(owner)
    for (const token of tokens) this.sql.exec(`DELETE FROM live_activity_tokens WHERE token = ?`, token)
  }

  /**
   * Push coalescing (PROTOCOL.md notify): whether a turn-ending push under `key` (src/push.ts `turnPushKey`) may
   * go now, at most one per `windowMs`. Here and not in a Workers rate limit, which counts per location and lags:
   * a burst passed it whole in the 2026-10-21 check.
   */
  async turnPushAllowed(owner: HubOwner, key: string, windowMs: number): Promise<boolean> {
    this.bind(owner)
    const now = Date.now()
    this.sql.exec(`DELETE FROM turn_pushes WHERE at <= ?`, now - windowMs)
    if (this.sql.exec(`SELECT 1 FROM turn_pushes WHERE key = ?`, key).toArray().length > 0) return false
    this.sql.exec(`INSERT INTO turn_pushes (key, at) VALUES (?, ?)`, key, now)
    return true
  }

  /** Account data deletion (`DELETE /v1/me`): close every socket with 4002 `removed` and wipe this hub. */
  async purge(owner: HubOwner): Promise<void> {
    this.bind(owner)
    for (const ws of this.ctx.getWebSockets()) {
      this.setAttach(ws, { ...this.attach(ws), replaced: true })
      try {
        ws.close(4002, "removed")
      } catch {}
    }
    this.live.clear()
    this.sessions.clear()
    this.members.clear()
    // Before `meta` (the owner key names the relay objects) goes.
    for (const r of this.sql.exec<{ session_id: string }>(`SELECT session_id FROM relay_sessions`).toArray())
      this.closeRelay(r.session_id, RELAY_CLOSE.removed, "removed")
    for (const t of ["macs", "devices", "sessions", "meta", "forgotten", "turn_pushes", "mailbox", "mailbox_seq", "mailbox_day", "relay_sessions", "standby_keys", "live_activity_tokens", "live_activity_starts"]) this.sql.exec(`DELETE FROM ${t}`)
    this.ownerKey = null
  }

  /**
   * Migration from team hubs (PROTOCOL.md 0.10.0): called on a hub by its old name (the team id). Hibernated
   * sockets survive a deploy, so a Mac could stay in its team hub while its phone reconnects into the user hub
   * and finds it offline. This closes every socket here with 1012 (clients reconnect, now into their user hub)
   * and deletes the stored rows, which mixed the team's users. A user hub is never touched: only one whose own
   * id is the id of `user:<its owner>` counts as one (an older Worker could have written an owner into a team hub).
   */
  async retireTeamHub(): Promise<{ closed: number }> {
    const owner = this.sql.exec<{ value: string }>(`SELECT value FROM meta WHERE key = 'owner'`).toArray()[0]?.value
    if (owner !== undefined && this.isUserHubOf(owner, this.boundSpace())) return { closed: 0 }
    const open = this.ctx.getWebSockets().filter((ws) => !this.attach(ws)?.replaced)
    // Already retired and nothing parked since (the sweep's common case): no writes.
    if (open.length === 0 && this.sql.exec(`SELECT 1 FROM meta WHERE key = 'retired'`).toArray().length > 0) return { closed: 0 }
    let closed = 0
    for (const ws of this.ctx.getWebSockets()) {
      if (this.attach(ws)?.replaced) continue
      this.setAttach(ws, { ...this.attach(ws), replaced: true })
      try {
        ws.close(1012, "moved to the user hub")
        closed++
      } catch {}
    }
    this.live.clear()
    this.sessions.clear()
    this.ownerKey = undefined
    await this.ctx.storage.deleteAll()
    this.regionLearner?.reset()
    this.schema()
    this.sql.exec(`INSERT INTO meta (key, value) VALUES ('retired', '1')`)
    return { closed }
  }

  /**
   * The other party of link session `sessionId` when `deviceId` is one of its two (PROTOCOL.md "WebSocket relay"):
   * the devices its first admitted signal bound, while the session lives (24 h, or until `bye` or the device's
   * removal ends it). Null for anyone else, so only the phone and the Mac of one session can join its relay.
   */
  async relayPeer(owner: HubOwner, sessionId: string, deviceId: string, ticket?: string | null): Promise<{ peer: string; ingress: Ingress | null } | null> {
    this.bind(owner)
    const s = this.session(sessionId)
    if (!s) return null
    // The device must present its own ticket: the one stamped on the signals sent to its own socket.
    const peer = s.initiator === deviceId ? s.responder : s.responder === deviceId ? s.initiator : null
    if (!peer || !ticketsMatch(ticket, this.ticketOf(sessionId, s, deviceId))) return null
    this.sql.exec(`INSERT INTO relay_sessions (session_id) VALUES (?) ON CONFLICT(session_id) DO NOTHING`, sessionId)
    // Where the peer's signal socket entered Cloudflare (and its netcheck): the relay's other end, for placement.
    const sock = this.ctx.getWebSockets(peer).find((ws) => !this.attach(ws)?.replaced)
    return { peer, ingress: (sock && this.attach(sock)?.ingress) ?? null }
  }

  /**
   * The relay's per-user budget (PROTOCOL.md "WebSocket relay"): whether the owner may relay `mib` more MiB now,
   * across every session of this hub. LinkRelay asks for grants of 64 KiB doubling to a MiB, so this is a few
   * calls a second at most per busy socket.
   */
  async relayBudget(owner: HubOwner, mib: number): Promise<BudgetAnswer> {
    this.bind(owner)
    this.relayBudgetAsked += 1
    // Test only: a hub that sheds load (the relay must fail closed, test/link-relay.test.ts).
    if (this.env.ENVIRONMENT === "test" && this.env.LINK_RELAY_TEST_BUDGET_ERROR === "1") throw new Error("test: the hub is overloaded")
    if (!this.relayBucket) {
      const row = this.sql.exec<{ value: string }>(`SELECT value FROM meta WHERE key = 'relay_budget'`).toArray()[0]
      const stored = row ? (JSON.parse(row.value) as MibBucketState) : undefined
      this.relayBucket = new MibBucket(userMibPerMinute(this.env.LINK_RELAY_USER_MIB_PER_MIN), stored)
    }
    const granted = this.relayBucket.take(mib)
    this.sql.exec(
      `INSERT INTO meta (key, value) VALUES ('relay_budget', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value`,
      JSON.stringify(this.relayBucket.state())
    )
    return { granted, retryAfterMs: granted ? 0 : this.relayBucket.msUntil(Math.min(mib, FIRST_GRANT / MIB)) }
  }

  /** How many budget requests this hub answered since it last woke (tests and diagnostics). */
  async relayBudgetCalls(owner: HubOwner): Promise<number> {
    this.bind(owner)
    return this.relayBudgetAsked
  }

  /**
   * The kind of `deviceId` when it is one of this owner's registered devices, as this hub knows it (null when the
   * hub has not seen it, or it was removed): the three-way hub admits only the owner's own devices (PROTOCOL.md
   * "Three-way hub"). The Worker falls back to the database on null.
   */
  async hubDevice(owner: HubOwner, deviceId: string): Promise<"mac" | "phone" | null> {
    this.bind(owner)
    if (this.sql.exec(`SELECT 1 FROM forgotten WHERE device_id = ?`, deviceId).toArray().length > 0) return null
    const row = this.sql.exec<{ owner_key: string; kind: string }>(`SELECT owner_key, kind FROM devices WHERE device_id = ?`, deviceId).toArray()[0]
    if (!row || row.owner_key !== ownerOf(owner).ownerKey) return null
    return row.kind === "mac" ? "mac" : "phone"
  }

  /** The colo this hub runs in (diagnostics: a hub stays where it was first created). */
  async placement(owner: HubOwner): Promise<{ colo: string | null }> {
    this.bind(owner)
    return { colo: await this.hubColo() }
  }

  /** This hub's colo, looked up once per instance (a failed lookup is retried next time). */
  private async hubColo(): Promise<string | null> {
    if (this.env.ENVIRONMENT === "test") return null
    if (this.colo === undefined) {
      try {
        const trace = await (await fetch("https://www.cloudflare.com/cdn-cgi/trace")).text()
        this.colo = /^colo=(\w+)$/m.exec(trace)?.[1] ?? null
      } catch {
        return null
      }
    }
    return this.colo
  }

  /**
   * A phone's `link_stat` (PROTOCOL.md "Link stats"): one structured log line, never an answer. A malformed or
   * too frequent stat is dropped silently: an error frame without a session would fail the phone's dials.
   */
  private async linkStat(ws: WebSocket, att: Attachment, f: Record<string, unknown>) {
    if (att.kind !== "phone") return
    const now = Date.now()
    const last = this.linkStats.get(ws)
    if (last !== undefined && now - last < LINK_STAT_MIN_GAP_MS && f.reason !== "end") return
    const line = linkStatLine(f, att.kind, att.ingress, await this.hubColo())
    if (!line) return
    this.linkStats.set(ws, now)
    const learner = this.centralPick()
    if (learner && line.path === "https-relay" && typeof line.rttN === "number" && typeof line.rttP50 === "number") {
      const region = learner.credit(att.deviceId, line.rttP50, line.rttN, now)
      if (region) line.relayRegion = region
    }
    console.log(JSON.stringify(line))
  }

  /** The central pick's learner when `LINK_RELAY_CENTRAL_PICK` is `on`, else undefined (off: nothing is stored). */
  private centralPick(): RegionLearner | undefined {
    if (this.env.LINK_RELAY_CENTRAL_PICK !== "on") return undefined
    this.regionLearner ??= new RegionLearner(this.sql)
    return this.regionLearner
  }

  /** The owner's Macs with presence; only one team's when `teamId` is given. */
  async macs(owner: HubOwner, teamId?: string): Promise<Array<MacPresence>> {
    this.bind(owner)
    return this.macList(teamId)
  }

  /**
   * Whether one of the owner's Macs is connected, and the last application ping that speaks for the moment
   * `at` (ms; connectivity alerts judge an incident at the time the phone saw it, not when its report came).
   */
  async macLiveness(owner: HubOwner, deviceId: string, at: number = Date.now()): Promise<MacLiveness> {
    this.bind(owner)
    const recorded = this.recordedPing(deviceId)
    const connects = this.connectsOf(deviceId)
    const ws = this.open(deviceId)
    if (!ws || this.attach(ws).kind !== "mac") return { connected: false, lastPingAt: recorded, pings: recorded !== null, connectedAt: null, connects }
    const pinged = this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? null
    const connectedAt = this.attach(ws).connectedAt ?? 0
    // A socket opened after the moment cannot speak for it: the last socket before it does.
    const lastPingAt = connectedAt > at ? recorded : pinged
    return { connected: true, lastPingAt, pings: pinged !== null || recorded !== null, connectedAt: connectedAt || null, connects }
  }

  /** A Mac's last signaling connects (ms, oldest first). */
  private connectsOf(deviceId: string): Array<number> {
    const row = this.sql.exec<{ connects: string | null }>(`SELECT connects FROM macs WHERE device_id = ?`, deviceId).toArray()[0]
    try {
      const list = JSON.parse(row?.connects ?? "[]") as unknown
      return Array.isArray(list) ? list.filter((n): n is number => typeof n === "number") : []
    } catch {
      return []
    }
  }

  /** The last application ping recorded for a Mac when one of its sockets closed or was replaced. */
  private recordedPing(deviceId: string): number | null {
    const row = this.sql.exec<{ last_ping_at: string | null }>(`SELECT last_ping_at FROM macs WHERE device_id = ?`, deviceId).toArray()[0]
    const value = row?.last_ping_at == null ? NaN : Number(row.last_ping_at)
    return Number.isFinite(value) ? value : null
  }

  /** Keeps a closing or replaced Mac socket's last application ping (the newest one wins). */
  private recordPing(ws: WebSocket, deviceId: string) {
    const at = this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime()
    if (at === undefined) return
    const known = this.recordedPing(deviceId)
    if (known !== null && known >= at) return
    this.sql.exec(`UPDATE macs SET last_ping_at = ? WHERE device_id = ?`, String(at), deviceId)
  }

  // ---- Reply mailbox (PROTOCOL.md "Sealed pushes and the reply mailbox") ------------------------------

  /** Drops rows past `keep_until` (lazily, on every mailbox call and Mac connect). */
  private mailboxSweep(now: number) {
    this.sql.exec(`DELETE FROM mailbox WHERE keep_until <= ?`, now)
  }

  /**
   * Queues a sealed reply for `item.mac` (the Worker checked that the caller owns both devices): delivered at
   * once when the Mac's socket is open, else right after its next `hello`. The same id with the same blob is
   * the same item (a retried request, answered its first `seq`); with another blob it is a conflict. An item held
   * at most MAILBOX_TTL_MS counts against MAILBOX_PENDING_LIMIT per Mac; a longer hold ("Store and forward") counts
   * per (Mac, phone) against `limits.holdItems` items and `limits.holdBytes` sealed characters, and per account
   * against `limits.perDay` posts a UTC day (`daily`). `ttlMs` is the phone's `hold` (MAILBOX_TTL_MS when it sent
   * none), already capped at `limits.holdMaxMs` by the Worker.
   */
  async mailboxPost(owner: HubOwner, item: MailboxItem, ttlMs: number = MAILBOX_TTL_MS, limits: MailboxLimits = FREE_MAILBOX_LIMITS): Promise<MailboxPost> {
    this.bind(owner)
    const now = Date.now()
    this.mailboxSweep(now)
    const existing = this.sql
      .exec<{ mac: string; from_device: string; sealed: string; state: string; seq: number | null; expires_at: number }>(
        `SELECT mac, from_device, sealed, state, seq, expires_at FROM mailbox WHERE id = ?`,
        item.id
      )
      .toArray()[0]
    if (existing) {
      if (existing.mac !== item.mac || existing.from_device !== item.from || (existing.state === "queued" && existing.sealed !== item.sealed)) return { error: "conflict" }
      return { queued: true, delivered: false, seq: existing.seq ?? 0, expiresAt: existing.expires_at }
    }
    if (ttlMs <= MAILBOX_TTL_MS) {
      const pending = this.sql
        .exec<{ n: number }>(`SELECT COUNT(*) AS n FROM mailbox WHERE mac = ? AND state = 'queued' AND expires_at > ? AND expires_at - at <= ?`, item.mac, now, MAILBOX_TTL_MS)
        .toArray()[0]?.n ?? 0
      if (pending >= MAILBOX_PENDING_LIMIT) return { error: "full" }
    } else {
      const held = this.sql
        .exec<{ n: number; bytes: number | null }>(
          `SELECT COUNT(*) AS n, SUM(LENGTH(sealed)) AS bytes FROM mailbox WHERE mac = ? AND from_device = ? AND state = 'queued' AND expires_at > ? AND expires_at - at > ?`,
          item.mac,
          item.from,
          now,
          MAILBOX_TTL_MS
        )
        .toArray()[0]
      if ((held?.n ?? 0) >= limits.holdItems || (held?.bytes ?? 0) + item.sealed.length > limits.holdBytes) return { error: "full" }
      const day = new Date(now).toISOString().slice(0, 10)
      this.sql.exec(`DELETE FROM mailbox_day WHERE day != ?`, day)
      const today = this.sql.exec<{ n: number }>(`SELECT n FROM mailbox_day WHERE day = ?`, day).toArray()[0]?.n ?? 0
      if (today >= limits.perDay) return { error: "daily" }
      this.sql.exec(`INSERT INTO mailbox_day (day, n) VALUES (?, 1) ON CONFLICT(day) DO UPDATE SET n = n + 1`, day)
    }
    const last = this.sql.exec<{ seq: number }>(`SELECT seq FROM mailbox_seq WHERE mac = ? AND from_device = ?`, item.mac, item.from).toArray()[0]?.seq ?? 0
    const seq = last + 1
    this.sql.exec(
      `INSERT INTO mailbox_seq (mac, from_device, seq) VALUES (?, ?, ?) ON CONFLICT(mac, from_device) DO UPDATE SET seq = excluded.seq`,
      item.mac,
      item.from,
      seq
    )
    const expiresAt = now + ttlMs
    this.sql.exec(
      `INSERT INTO mailbox (id, mac, from_device, sealed, at, expires_at, keep_until, state, seq) VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?)`,
      item.id,
      item.mac,
      item.from,
      item.sealed,
      now,
      expiresAt,
      // The outcome stays readable for one more full window, whatever this item's own time to live.
      expiresAt + MAILBOX_TTL_MS,
      seq
    )
    const ws = this.open(item.mac)
    const delivered = ws ? this.deliverMailbox(ws, item.mac).includes(item.id) : false
    return { queued: true, delivered, seq, expiresAt }
  }

  /** The outcome of one item of `mac`, or null when there is none (never posted, or long gone). */
  async mailboxState(owner: HubOwner, mac: string, id: string): Promise<MailboxState | null> {
    this.bind(owner)
    const now = Date.now()
    this.mailboxSweep(now)
    const row = this.sql.exec<{ state: string; reason: string | null; expires_at: number; sig: string | null; seq: number | null }>(
      `SELECT state, reason, expires_at, sig, seq FROM mailbox WHERE id = ? AND mac = ?`,
      id,
      mac
    ).toArray()[0]
    if (!row) return null
    const sig = row.sig ? { sig: row.sig } : {}
    const when = row.seq ? { seq: row.seq, expiresAt: row.expires_at } : {}
    if (row.state === "applied") return { state: "applied", ...sig, ...when }
    if (row.state === "rejected") return { state: "rejected", reason: row.reason ?? "refused", ...sig, ...when }
    if (row.state === "withdrawn") return { state: "withdrawn", ...when }
    return row.expires_at <= now ? { state: "expired", ...when } : { state: "queued", ...when }
  }

  /**
   * Takes back one held item its phone `from` sent (Stop on the phone), so the Mac never gets it: only while no
   * Mac socket was sent it. Idempotent: a repeat answers `withdrawn` again. An item already sent to the Mac, or
   * settled by it, is `delivered` (the Mac has it or may have it); its outcome comes from `mailboxState`.
   */
  async mailboxWithdraw(owner: HubOwner, mac: string, id: string, from: string): Promise<MailboxWithdraw> {
    this.bind(owner)
    this.mailboxSweep(Date.now())
    const row = this.sql
      .exec<{ from_device: string; state: string; sent_conn: number | null }>(`SELECT from_device, state, sent_conn FROM mailbox WHERE id = ? AND mac = ?`, id, mac)
      .toArray()[0]
    if (!row) return "not_found"
    if (row.from_device !== from) return "not_sender"
    if (row.state === "withdrawn") return "withdrawn"
    if (row.state !== "queued" || row.sent_conn !== null) return "delivered"
    this.sql.exec(`UPDATE mailbox SET state = 'withdrawn', sealed = '' WHERE id = ? AND state = 'queued' AND sent_conn IS NULL`, id)
    return "withdrawn"
  }

  /**
   * Sends the Mac's next page of queued, unexpired items on `ws` (after `hello`, a post, and each `mailbox_ack`):
   * ordered by phone, then `seq`, each once per socket, at most MAILBOX_PAGE per frame and MAILBOX_PAGE per phone
   * waiting for their ack on it at a time.
   * Answers the ids it sent.
   */
  private deliverMailbox(ws: WebSocket, mac: string): string[] {
    // Frames of at most MAILBOX_PAGE (an older Mac's cap) until nothing more fits: a second phone's items go in
    // the next frame instead of waiting for the next ack. Each pass sends at least one item or stops.
    const sent: string[] = []
    for (;;) {
      const page = this.deliverMailboxPage(ws, mac)
      if (!page.length) return sent
      sent.push(...page)
    }
  }

  private deliverMailboxPage(ws: WebSocket, mac: string): string[] {
    const now = Date.now()
    this.mailboxSweep(now)
    const conn = this.attach(ws).connectedAt ?? 0
    // Counted per phone: one phone's items held on the Mac (unacked) never take another phone's room.
    const outstanding = new Map<string, number>()
    for (const r of this.sql.exec<{ from_device: string; n: number }>(
      `SELECT from_device, COUNT(*) AS n FROM mailbox WHERE mac = ? AND state = 'queued' AND expires_at > ? AND sent_conn = ? GROUP BY from_device`,
      mac,
      now,
      conn
    ))
      outstanding.set(r.from_device, r.n)
    const items: Array<{ id: string; from_device: string; sealed: string; at: number; seq: number | null }> = []
    for (const r of this.sql.exec<{ id: string; from_device: string; sealed: string; at: number; seq: number | null }>(
      `SELECT id, from_device, sealed, at, seq FROM mailbox WHERE mac = ? AND state = 'queued' AND expires_at > ? AND (sent_conn IS NULL OR sent_conn != ?)
       ORDER BY from_device, COALESCE(seq, 0), at`,
      mac,
      now,
      conn
    )) {
      const sent = outstanding.get(r.from_device) ?? 0
      if (sent >= MAILBOX_PAGE) continue
      outstanding.set(r.from_device, sent + 1)
      items.push(r)
      if (items.length >= MAILBOX_PAGE) break
    }
    if (!items.length) return []
    try {
      ws.send(JSON.stringify({ type: "mailbox", items: items.map((r) => ({ id: r.id, from: r.from_device, sealed: r.sealed, at: r.at, ...(r.seq ? { seq: r.seq } : {}) })) }))
    } catch {
      return []
    }
    for (const r of items) this.sql.exec(`UPDATE mailbox SET sent_conn = ? WHERE id = ?`, conn, r.id)
    return items.map((r) => r.id)
  }

  /**
   * `peer_relay` from a Mac socket (RFD 0142 T-d, PROTOCOL.md "Peer relays"): the https relay URL it offers its
   * owner's other devices, or "" to withdraw it. Held on the socket, so it goes with it; every socket of the team
   * hears the Mac's presence again. The hub is the user's own, so only that user's devices ever hear it.
   */
  private peerRelay(ws: WebSocket, att: Attachment, url: unknown) {
    if (att.kind !== "mac") return this.error(ws, "bad_request", "only a Mac offers a peer relay")
    if (typeof url !== "string" || url.length > MAX_PEER_RELAY_URL || (url !== "" && !isHttpsUrl(url)))
      return this.error(ws, "bad_request", "url must be an https URL of at most 512 characters, or empty")
    const { peerRelay: _old, ...rest } = att
    this.setAttach(ws, url === "" ? rest : { ...rest, peerRelay: { url, atMs: Date.now() } })
    this.broadcast(att.teamId, JSON.stringify({ type: "presence", mac: this.presenceOf(att.deviceId) }), ws)
  }

  /**
   * `going_offline` from a Mac socket (PROTOCOL.md "Why a Mac is offline"): the Mac says why it is about to let go (cmux
   * quit, sleep, iPhone connections off, signed out). Kept until that Mac's next socket connects, and listed for it while it
   * is offline (and while its half-open socket said `sleep`). Answered `offline_noted` with the reason kept (null for a
   * word this hub does not know: nothing is kept), so the Mac lets go only once the hub has it. A `sleep` is announced at
   * once, since its socket stays open; the others are announced by the close that follows. Only the owner's own devices
   * ever hear it: the hub is the user's own.
   */
  private goingOffline(ws: WebSocket, att: Attachment, reason: unknown) {
    if (att.kind !== "mac") return this.error(ws, "bad_request", "only a Mac goes offline")
    const kept = isOfflineReason(reason) ? reason : null
    if (kept) this.sql.exec(`UPDATE macs SET offline_reason = ?, offline_at = ? WHERE device_id = ?`, kept, Date.now(), att.deviceId)
    try {
      ws.send(JSON.stringify({ type: "offline_noted", reason: kept }))
    } catch {}
    if (kept === "sleep") this.broadcast(att.teamId, JSON.stringify({ type: "presence", mac: this.presenceOf(att.deviceId) }), ws)
  }

  /** `mailbox_ack` from a Mac socket: settles that Mac's own queued items; anything else is ignored or refused. */
  private mailboxAck(ws: WebSocket, att: Attachment, results: unknown) {
    if (att.kind !== "mac") return this.error(ws, "bad_request", "only a Mac acknowledges mailbox items")
    if (!Array.isArray(results) || results.length > MAX_ACK_RESULTS) return this.error(ws, "bad_request", "results must be a list of at most 64 {id, applied, reason?}")
    for (const r of results) {
      if (typeof r !== "object" || r === null) continue
      const { id, applied, reason, sig } = r as { id?: unknown; applied?: unknown; reason?: unknown; sig?: unknown }
      if (typeof id !== "string" || !UUID.test(id) || typeof applied !== "boolean") continue
      const why = applied ? null : typeof reason === "string" && ACK_REASON.test(reason) ? reason : "refused"
      // Kept as sent: the phone checks it against the Mac's pinned key (the hub can't make one up).
      const signature = typeof sig === "string" && ACK_SIG.test(sig) ? sig : null
      this.sql.exec(
        `UPDATE mailbox SET state = ?, reason = ?, sig = ?, sealed = '' WHERE id = ? AND mac = ? AND state = 'queued'`,
        applied ? "applied" : "rejected",
        why,
        signature,
        id,
        att.deviceId
      )
    }
    // The next page, if more wait (PROTOCOL.md "Store and forward").
    this.deliverMailbox(ws, att.deviceId)
  }

  // ---- Starting cmux from a phone (PROTOCOL.md, `mac-standby-v1`) ------------------------------

  /**
   * `PUT /v1/devices/:deviceId/standby`: keeps the Mac's standby public key (replacing an earlier one, whose socket
   * closes 4000 `replaced`). `mac` seeds the Mac's presence row when this hub has none yet (a hub made after the Mac
   * registered), so the standby flag has a row to show on.
   */
  async setStandbyKey(owner: HubOwner, deviceId: string, publicKey: string, mac: SeedMac & { userId: string; projectId: string }): Promise<{ deviceId: string; keyFingerprint: string; updatedAt: string }> {
    this.bind(owner)
    const now = Date.now()
    this.sql.exec(
      `INSERT INTO macs (device_id, name, owner_user_id, owner_project_id, team_id, last_seen_at, machine_id, model_kind)
       SELECT ?, ?, ?, ?, ?, ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM forgotten WHERE device_id = ?) ON CONFLICT(device_id) DO NOTHING`,
      deviceId,
      mac.name,
      mac.userId,
      mac.projectId,
      mac.teamId,
      mac.lastSeenAt ? Date.parse(mac.lastSeenAt) : null,
      mac.machineId ?? null,
      mac.modelKind ?? null,
      deviceId
    )
    const known = this.sql.exec<{ public_key: string }>(`SELECT public_key FROM standby_keys WHERE device_id = ?`, deviceId).toArray()[0]
    if (known?.public_key !== publicKey) {
      // A new key: the old one's socket no longer speaks for this Mac, and its replay mark starts over.
      this.sql.exec(
        `INSERT INTO standby_keys (device_id, public_key, last_issued, updated_at) VALUES (?, ?, 0, ?)
         ON CONFLICT(device_id) DO UPDATE SET public_key = excluded.public_key, last_issued = 0, updated_at = excluded.updated_at`,
        deviceId,
        publicKey,
        now
      )
      for (const ws of this.ctx.getWebSockets(standbyTag(deviceId))) this.closeStandby(ws, 4000, "replaced")
    } else {
      this.sql.exec(`UPDATE standby_keys SET updated_at = ? WHERE device_id = ?`, now, deviceId)
    }
    return { deviceId, keyFingerprint: await keyFingerprint(publicKey), updatedAt: new Date(now).toISOString() }
  }

  /** `DELETE /v1/devices/:deviceId/standby`: forgets the key and closes the standby socket. */
  async clearStandby(owner: HubOwner, deviceId: string): Promise<void> {
    this.bind(owner)
    this.sql.exec(`DELETE FROM standby_keys WHERE device_id = ?`, deviceId)
    for (const ws of this.ctx.getWebSockets(standbyTag(deviceId))) this.closeStandby(ws, 4002, "removed")
  }

  /**
   * `POST /v1/devices/:deviceId/wake`: forwards a phone's signed request to the Mac's standby socket and waits for
   * its helper's answer (at most `STANDBY_WAKE_WAIT_MS`, else `sent`). The hub never checks the phone's signature:
   * it has no phone keys, and the helper refuses what it cannot verify.
   */
  async wake(owner: HubOwner, deviceId: string, request: WakeRequest): Promise<{ result: string; reason?: string } | { error: "unavailable" | "rate_limited" }> {
    this.bind(owner)
    const ws = this.standbySocket(deviceId)
    if (!ws) return { error: "unavailable" }
    if (!this.wakeWindow.take("user")) return { error: "rate_limited" }
    const id = crypto.randomUUID()
    const configured = Number(this.env.STANDBY_WAKE_WAIT_MS)
    const waitMs = Number.isFinite(configured) && configured > 0 ? configured : WAKE_WAIT_MS
    const answer = new Promise<{ result: string; reason?: string }>((resolve) => {
      const timer = setTimeout(() => {
        this.pendingWakes.delete(id)
        resolve({ result: "sent" })
      }, waitMs)
      this.pendingWakes.set(id, (r) => {
        clearTimeout(timer)
        this.pendingWakes.delete(id)
        resolve(r)
      })
    })
    try {
      ws.send(JSON.stringify({ type: "wake", id, request }))
    } catch {
      this.pendingWakes.get(id)?.({ result: "sent" })
    }
    const r = await answer
    console.log(JSON.stringify({ event: "mac_wake", deviceId, result: r.result, reason: r.reason ?? null }))
    return r
  }

  /** The standby socket's upgrade, from the Worker's `GET /v1/standby` once it found the Mac in this space. */
  private async standbyUpgrade(req: Request): Promise<Response> {
    const ownerKey = req.headers.get("x-cmux-mobile-owner-key")
    const space = req.headers.get("x-cmux-mobile-space") ?? ""
    const deviceId = req.headers.get("x-cmux-standby-device") ?? ""
    const issuedAtMs = Number(req.headers.get("x-cmux-standby-issued"))
    const signature = req.headers.get("x-cmux-standby-signature") ?? ""
    if (!ownerKey || !UUID.test(deviceId)) return new Response("standby refused", { status: 401 })
    try {
      this.bind({ ownerKey, space })
    } catch {
      return new Response("wrong hub", { status: 500 })
    }
    if (!this.standbyOpens.take(deviceId)) return new Response("rate limited", { status: 429 })
    const key = this.sql.exec<{ public_key: string; last_issued: number }>(`SELECT public_key, last_issued FROM standby_keys WHERE device_id = ?`, deviceId).toArray()[0]
    const now = Date.now()
    const fresh = Number.isSafeInteger(issuedAtMs) && Math.abs(now - issuedAtMs) <= STANDBY_SKEW_MS && (!key || issuedAtMs > Number(key.last_issued))
    if (!key || !fresh || !(await verifyStandby(key.public_key, deviceId, space, issuedAtMs, signature))) {
      console.log(JSON.stringify({ event: "standby_refused", deviceId, key: !!key, fresh }))
      return new Response("standby refused", { status: 401 })
    }
    this.sql.exec(`UPDATE standby_keys SET last_issued = ? WHERE device_id = ?`, issuedAtMs, deviceId)
    for (const old of this.ctx.getWebSockets(standbyTag(deviceId))) this.closeStandby(old, 4000, "replaced", false)
    const pair = new WebSocketPair()
    const [client, server] = [pair[0], pair[1]]
    this.ctx.acceptWebSocket(server, [standbyTag(deviceId)])
    const att: StandbyAttachment = { standby: true, deviceId, connectedAt: now }
    server.serializeAttachment(att)
    this.attachments.set(server, att as unknown as Attachment)
    await this.armReap(now + GONE_MS)
    server.send(JSON.stringify({ type: "standby_hello", deviceId }))
    this.announceStandby(deviceId)
    return new Response(null, { status: 101, webSocket: client })
  }

  /** A standby socket's frame: only `wake_result` (the app ping is answered by the runtime). */
  private standbyMessage(ws: WebSocket, att: StandbyAttachment, message: string | ArrayBuffer) {
    if (att.replaced) return
    if (typeof message !== "string" || !this.take(ws, "text") || message.length > MAX_TEXT_FRAME) return this.error(ws, "bad_request", "a standby socket only answers wakes")
    let f: Record<string, unknown>
    try {
      f = JSON.parse(message) as Record<string, unknown>
    } catch {
      return this.error(ws, "bad_request", "invalid JSON")
    }
    if (typeof f !== "object" || f === null || f.type !== "wake_result") return this.error(ws, "bad_request", "a standby socket only answers wakes")
    const r = parseWakeResult(f)
    if (!r) return this.error(ws, "bad_request", "wake_result needs an id and a result")
    this.pendingWakes.get(r.id)?.({ result: r.result, ...(r.reason ? { reason: r.reason } : {}) })
  }

  private standbyOf(ws: WebSocket): StandbyAttachment | undefined {
    const att = this.attach(ws) as unknown as Partial<StandbyAttachment> | undefined
    return att?.standby === true ? (att as StandbyAttachment) : undefined
  }

  /** The Mac's open standby socket, if any. */
  private standbySocket(deviceId: string): WebSocket | undefined {
    return this.ctx.getWebSockets(standbyTag(deviceId)).find((w) => w.readyState === WebSocket.OPEN && !this.standbyOf(w)?.replaced)
  }

  /** Closes one standby socket (marked first, so its close event announces nothing twice) and tells the Mac's team. */
  private closeStandby(ws: WebSocket, code: number, reason: string, announce = true) {
    const att = this.standbyOf(ws)
    if (!att) return
    const wasOpen = !att.replaced
    if (wasOpen) {
      const marked = { ...att, replaced: true }
      ws.serializeAttachment(marked)
      this.attachments.set(ws, marked as unknown as Attachment)
    }
    try {
      ws.close(code, reason)
    } catch {}
    if (wasOpen && announce) this.announceStandby(att.deviceId)
  }

  /** The Mac's presence, to its team's sockets, after its standby socket opened or closed. */
  private announceStandby(deviceId: string) {
    const mac = this.macRow(deviceId)
    if (mac) this.broadcast(mac.team_id, JSON.stringify({ type: "presence", mac: this.presenceOf(deviceId) }))
  }

  // ---- WebSocket -------------------------------------------------------------------------------

  override async fetch(req: Request): Promise<Response> {
    if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response("expected websocket", { status: 426 })
    if (new URL(req.url).pathname === "/standby") return this.standbyUpgrade(req)
    let att = JSON.parse(req.headers.get("x-cmux-mobile-attachment") ?? "null") as Attachment | null
    // The Worker's fast path: only the caller's identity, device id and team; the device row is this hub's.
    const claim = JSON.parse(req.headers.get("x-cmux-mobile-claim") ?? "null") as { userId: string; projectId: string; deviceId: string; ownerKey: string; teamId: string; space?: string } | null
    const ownerKey = claim?.ownerKey ?? req.headers.get("x-cmux-mobile-owner-key")
    if (!ownerKey) return new Response("missing owner", { status: 400 })
    // The build space the Worker resolved ("" for stable): a dev hub refuses a request without its own.
    const space = claim ? (claim.space ?? "") : (req.headers.get("x-cmux-mobile-space") ?? "")
    try {
      this.bind({ ownerKey, space })
    } catch {
      return new Response("wrong hub", { status: 500 })
    }
    if (!att && claim) {
      // Not seeded yet: let the Worker's slow path seed the owner's Macs from the database first.
      if (!this.seeded()) return new Response("not seeded", { status: 409 })
      const row = this.sql
        .exec<{ owner_key: string; kind: string; name: string; team_id: string | null; model_kind: string | null }>(`SELECT owner_key, kind, name, team_id, model_kind FROM devices WHERE device_id = ?`, claim.deviceId)
        .toArray()[0]
      if (!row) return new Response("unknown device", { status: 409 })
      if (row.owner_key !== claim.ownerKey) return new Response("not owner", { status: 403 })
      // Registered in another team as far as this hub knows: the database decides (wrong_team or a newer row).
      if (row.team_id !== claim.teamId) return new Response("other team", { status: 409 })
      att = { userId: claim.userId, projectId: claim.projectId, deviceId: claim.deviceId, kind: row.kind === "mac" ? "mac" : "phone", modelKind: row.model_kind, name: row.name, teamId: claim.teamId }
    }
    if (!att) return new Response("missing identity", { status: 400 })
    const ingress = JSON.parse(req.headers.get("x-cmux-mobile-ingress") ?? "null") as Ingress | null
    if (ingress) att = { ...att, ingress }
    if (!claim) {
      // The slow path checked the database: remember the device for next time.
      this.sql.exec(
        `INSERT INTO devices (device_id, owner_key, kind, name, team_id, model_kind) VALUES (?, ?, ?, ?, ?, ?)
         ON CONFLICT(device_id) DO UPDATE SET owner_key = excluded.owner_key, kind = excluded.kind, name = excluded.name, team_id = excluded.team_id, model_kind = COALESCE(excluded.model_kind, devices.model_kind)`,
        att.deviceId,
        ownerKey,
        att.kind,
        att.name,
        att.teamId,
        att.modelKind ?? null
      )
    }
    // One live socket per device: a reconnect replaces the old socket without an offline blip.
    for (const old of this.ctx.getWebSockets(att.deviceId)) {
      if (att.kind === "mac") this.recordPing(old, att.deviceId)
      this.setAttach(old, { ...this.attach(old), replaced: true })
      try {
        old.close(4000, "replaced")
      } catch {}
    }
    const pair = new WebSocketPair()
    const [client, server] = [pair[0], pair[1]]
    this.ctx.acceptWebSocket(server, [att.deviceId])
    this.setAttach(server, { ...att, connectedAt: Date.now() })
    this.live.set(att.deviceId, server)
    if (att.kind === "mac") await this.armReap(Date.now() + GONE_MS)
    // A phone listening (or a Mac for a phone already listening): look for the Mac falling asleep (`announceFlips`).
    await this.armFlip(att.teamId)
    if (att.kind === "mac") {
      this.sql.exec(
        `INSERT INTO macs (device_id, name, owner_user_id, owner_project_id, team_id, last_seen_at, model_kind) VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(device_id) DO UPDATE SET name = excluded.name, owner_user_id = excluded.owner_user_id, owner_project_id = excluded.owner_project_id, team_id = excluded.team_id, last_seen_at = excluded.last_seen_at, model_kind = COALESCE(excluded.model_kind, macs.model_kind),
           offline_reason = NULL, offline_at = NULL, offline_due = NULL`,
        att.deviceId,
        att.name,
        att.userId,
        att.projectId,
        att.teamId,
        Date.now(),
        att.modelKind ?? null
      )
      const connects = [...this.connectsOf(att.deviceId), Date.now()].slice(-8)
      this.sql.exec(`UPDATE macs SET connects = ? WHERE device_id = ?`, JSON.stringify(connects), att.deviceId)
    }

    server.send(
      JSON.stringify({
        type: "hello",
        you: att.deviceId,
        macs: this.macList(att.teamId).map(({ teamId: _t, machineId, ...m }) => ({ ...m, ...(machineId ? { machineId } : {}) }))
      })
    )
    if (att.kind === "mac") {
      this.deliverMailbox(server, att.deviceId)
      this.broadcast(att.teamId, JSON.stringify({ type: "presence", mac: this.presenceOf(att.deviceId) }), server)
    }
    const proto = req.headers.get("x-cmux-mobile-subprotocol")
    return new Response(null, { status: 101, webSocket: client, ...(proto ? { headers: { "sec-websocket-protocol": proto } } : {}) })
  }

  override async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const standby = this.standbyOf(ws)
    if (standby) return this.standbyMessage(ws, standby, message)
    const att = this.attach(ws)
    if (att.replaced) return
    if (typeof message === "string") {
      if (!this.take(ws, "text")) return this.error(ws, "rate_limited", "too many signaling frames")
      if (message.length > MAX_TEXT_FRAME) return this.error(ws, "bad_request", "frame too large")
      let f: { type?: unknown; to?: unknown; from?: unknown; sessionId?: unknown; payload?: { kind?: unknown }; results?: unknown }
      try {
        f = JSON.parse(message)
      } catch {
        return this.error(ws, "bad_request", "invalid JSON")
      }
      if (f.type === "mailbox_ack") return this.mailboxAck(ws, att, f.results)
      if (f.type === "peer_relay") return this.peerRelay(ws, att, (f as { url?: unknown }).url)
      if (f.type === "going_offline") return this.goingOffline(ws, att, (f as { reason?: unknown }).reason)
      if (f.type === "link_stat") return message.length > MAX_LINK_STAT_FRAME ? undefined : this.linkStat(ws, att, f as Record<string, unknown>)
      if (f.type !== "signal") return this.error(ws, "bad_request", "unknown frame type")
      if (typeof f.to !== "string" || !UUID.test(f.to)) return this.error(ws, "bad_request", "to must be a deviceId")
      if (f.from !== undefined && f.from !== att.deviceId) return this.error(ws, "bad_request", "from must be your deviceId")
      if (typeof f.sessionId !== "string" || !UUID.test(f.sessionId)) return this.error(ws, "bad_request", "sessionId must be a UUID")
      // Named by session: a refused signal of one session must not fail the client's other dials.
      if (typeof f.payload !== "object" || f.payload === null || typeof f.payload.kind !== "string" || !SIGNAL_KINDS.has(f.payload.kind))
        return this.error(ws, "bad_request", "unknown payload kind", f.sessionId)
      if (!this.admit(att, f.to, f.sessionId)) return this.error(ws, "not_owner", "not allowed to signal this device", f.sessionId)
      const target = this.open(f.to)
      if (!target) {
        // A bye still ends the session (and its relay) when the peer cannot hear it.
        if (f.payload.kind === "bye") this.endSession(f.sessionId)
        return this.error(ws, "offline", "device is offline", f.sessionId)
      }
      // fromUserId is always the verified sender (PROTOCOL.md); any client value is dropped. A WireGuard signal
      // also carries the recipient's own relay ticket (PROTOCOL.md "WebSocket relay"), never a client's.
      const relayTicket = f.payload.kind.startsWith("wg-") ? this.ticketFor(f.sessionId, f.to) : undefined
      target.send(JSON.stringify({ type: "signal", to: f.to, from: att.deviceId, fromUserId: att.userId, sessionId: f.sessionId, payload: f.payload, ...(relayTicket ? { relayTicket } : {}) }))
      if (f.payload.kind === "wg-init") {
        // PROTOCOL.md "Early relay ticket": a dialer with no path but the relay asks for its own ticket now, so its
        // join runs while the Mac gathers and answers. Only the service sends `wg-ticket`; a client's is refused above.
        const early = (f.payload as { ticketEarly?: unknown }).ticketEarly === true ? this.ticketFor(f.sessionId, att.deviceId) : null
        if (early) ws.send(JSON.stringify({ type: "signal", to: att.deviceId, from: f.to, fromUserId: att.userId, sessionId: f.sessionId, payload: { kind: "wg-ticket" }, relayTicket: early }))
        this.prewarmRelay(f.sessionId, att, target)
      }
      if (f.payload.kind === "bye") this.endSession(f.sessionId)
      return
    }
    // A retired relay frame from an older client: [16 sessionId][16 to][datagram]. Never forwarded.
    if (!this.take(ws, "binary")) return
    if (message.byteLength < 16) return
    const sessionId = bytesToUuid(new Uint8Array(message, 0, 16))
    this.relayError(ws, "relay_retired", "WireGuard relay frames are retired; this app version needs an update to connect without UDP", sessionId)
  }

  override async webSocketClose(ws: WebSocket): Promise<void> {
    await this.gone(ws)
  }

  override async webSocketError(ws: WebSocket): Promise<void> {
    await this.gone(ws)
  }

  // ---- internals -------------------------------------------------------------------------------

  /** Rows and attachments from before multi-project support carry no project: they are the primary project's. */
  private get primary(): string {
    return primaryProject(this.env).id
  }

  /** Whether this object is the hub named `userHubName(ownerKey, space)` (its id derives from its name). */
  private isUserHubOf(ownerKey: string, space: string): boolean {
    return this.env.TEAM_HUB.idFromName(userHubName(ownerKey, space)).equals(this.ctx.id)
  }

  /**
   * The build space this hub was bound in ("" for stable, and for every hub bound before build spaces). Kept in
   * storage because `ctx.id.name` is not always set: a hub reached by id rather than by name (as on some wakes)
   * has none (test/build-space.test.ts).
   */
  private boundSpace(): string {
    return this.sql.exec<{ value: string }>(`SELECT value FROM meta WHERE key = 'space'`).toArray()[0]?.value ?? ""
  }

  /**
   * Binds this hub to its owner and build space: the pair must name this very object (`userHubName`), so
   * neither a routing bug, a call that left out its dev space, nor an older Worker calling a team hub can bind
   * one, and once bound any other owner is refused. A dev hub records its space; a stable hub records none, so
   * hubs bound before build spaces read as stable.
   */
  private bind(o: unknown) {
    const owner = typeof o === "string" || (typeof o === "object" && o !== null) ? ownerOf(o as HubOwner) : undefined
    if (!owner || typeof owner.ownerKey !== "string" || !owner.ownerKey || typeof owner.space !== "string" || !this.isUserHubOf(owner.ownerKey, owner.space))
      throw new WrongHubError("not this user's hub")
    const { ownerKey, space } = owner
    if (this.boundOwner() === null) {
      this.sql.exec(`INSERT INTO meta (key, value) VALUES ('owner', ?)`, ownerKey)
      if (space) this.sql.exec(`INSERT INTO meta (key, value) VALUES ('space', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value`, space)
      this.ownerKey = ownerKey
      return
    }
    if (this.ownerKey !== ownerKey) throw new WrongHubError("this hub belongs to another user")
  }

  private seeded(): boolean {
    return this.sql.exec(`SELECT 1 FROM meta WHERE key = 'seeded'`).toArray().length > 0
  }

  private attach(ws: WebSocket): Attachment {
    let att = this.attachments.get(ws)
    if (!att) {
      att = ws.deserializeAttachment() as Attachment
      if (att) this.attachments.set(ws, att)
    }
    return att
  }

  private setAttach(ws: WebSocket, att: Attachment) {
    ws.serializeAttachment(att)
    this.attachments.set(ws, att)
  }

  private async gone(ws: WebSocket) {
    if (this.standbyOf(ws)) return this.closeStandby(ws, 1000, "bye")
    const att = this.attach(ws)
    try {
      ws.close(1000, "bye")
    } catch {}
    if (!att || att.replaced || att.kind !== "mac") return
    this.recordPing(ws, att.deviceId)
    if (this.open(att.deviceId, ws)) return
    const now = Date.now()
    this.sql.exec(`UPDATE macs SET last_seen_at = ? WHERE device_id = ?`, now, att.deviceId)
    const mac = this.macRow(att.deviceId)
    if (!mac) return
    // A Mac that said why it goes (`going_offline`) is gone on purpose: say so now. One that said nothing lost a
    // connection, and nearly always has a new one within seconds (`OFFLINE_GRACE_MS`): hold the word until then.
    const grace = isOfflineReason(mac.offline_reason) ? 0 : this.offlineGraceMs()
    if (grace > 0) {
      this.sql.exec(`UPDATE macs SET offline_due = ? WHERE device_id = ?`, now + grace, att.deviceId)
      await this.armReap(now + grace)
      return
    }
    this.broadcast(mac.team_id, JSON.stringify({ type: "presence", mac: this.presenceOf(att.deviceId) }), ws)
  }

  /** `OFFLINE_GRACE_MS` as configured (the variable, else the default), within 0...`MAX_OFFLINE_GRACE_MS`. */
  private offlineGraceMs(): number {
    if (this.offlineGraceForTest !== undefined) return this.offlineGraceForTest
    const raw = this.env.OFFLINE_GRACE_MS
    const n = raw === undefined || raw === "" ? OFFLINE_GRACE_MS : Number(raw)
    return Number.isFinite(n) && n > 0 ? Math.min(Math.floor(n), MAX_OFFLINE_GRACE_MS) : 0
  }

  /** Test only (ENVIRONMENT=test): this hub's grace, whatever the variable says (the suite runs with 0). */
  async setOfflineGraceForTest(ms: number | undefined): Promise<void> {
    if (this.env.ENVIRONMENT !== "test") throw new Error("test only")
    this.offlineGraceForTest = ms
  }

  /**
   * Announces offline every Mac whose held word is due and that has not connected since (a connect clears
   * `offline_due`), and returns when the next one is due (undefined: none held). Run by the alarm `gone` armed.
   */
  private announceHeldOffline(now: number): number | undefined {
    let next: number | undefined
    for (const r of this.sql.exec<{ device_id: string; offline_due: number }>(`SELECT device_id, offline_due FROM macs WHERE offline_due IS NOT NULL`).toArray()) {
      if (this.open(r.device_id)) {
        this.sql.exec(`UPDATE macs SET offline_due = NULL WHERE device_id = ?`, r.device_id)
        continue
      }
      if (now < r.offline_due) {
        next = Math.min(next ?? Infinity, r.offline_due)
        continue
      }
      this.sql.exec(`UPDATE macs SET offline_due = NULL WHERE device_id = ?`, r.device_id)
      const mac = this.macRow(r.device_id)
      if (mac) this.broadcast(mac.team_id, JSON.stringify({ type: "presence", mac: this.presenceOf(r.device_id) }))
    }
    return next
  }

  /** The open, non-replaced socket of a device (excluding `except`). */
  private open(deviceId: string, except?: WebSocket): WebSocket | undefined {
    const usable = (w: WebSocket) => w !== except && w.readyState === WebSocket.OPEN && !this.attach(w).replaced
    const hit = this.live.get(deviceId)
    if (hit && usable(hit)) return hit
    const found = this.ctx.getWebSockets(deviceId).find(usable)
    if (found) this.live.set(deviceId, found)
    else if (hit && hit !== except) this.live.delete(deviceId)
    return found
  }

  /**
   * PROTOCOL.md admission: `to` is a Mac of this hub's user (the same sub in the same Stack project as the
   * sender; this opens or continues the session), or the sender is the Mac answering an existing session. A
   * sessionId is bound to its first two parties; reusing it for anyone else is refused. Every device here is
   * the hub owner's, so another user's device can never be reached; the owner check below is defense in depth.
   * The team does not scope admission: a user's phone may dial any of the user's own Macs.
   */
  private admit(att: Attachment, to: string, sessionId: string): boolean {
    if (to === att.deviceId) return false
    const s = this.session(sessionId)
    if (s) return (s.initiator === att.deviceId && s.responder === to) || (s.initiator === to && s.responder === att.deviceId)
    const mac = this.macRow(to)
    if (!mac || mac.owner_user_id !== att.userId || (mac.owner_project_id ?? this.primary) !== (att.projectId ?? this.primary)) return false
    const now = Date.now()
    // Expired sessions go, and so do their relays (review of #53240: a pruned session's relay stayed open, and a
    // later device delete no longer found it).
    for (const r of this.sql.exec<{ session_id: string }>(`SELECT session_id FROM sessions WHERE created_at < ?`, now - SESSION_TTL_MS).toArray())
      this.expireSession(r.session_id)
    const row: SessionRow = { initiator: att.deviceId, responder: to, initiatorTicket: newTicket(), responderTicket: newTicket(), createdAt: now }
    this.sql.exec(
      `INSERT INTO sessions (session_id, initiator, responder, created_at, initiator_ticket, responder_ticket) VALUES (?, ?, ?, ?, ?, ?)`,
      sessionId,
      att.deviceId,
      to,
      now,
      row.initiatorTicket,
      row.responderTicket
    )
    this.sessions.set(sessionId, row)
    return true
  }

  /**
   * Creates and places link session `sessionId`'s relay (RFD 0142 C4, PROTOCOL.md "Relay placement") while the
   * session's `wg-init` is forwarded, so a fallback to the relay later finds the object made instead of paying
   * for its creation, placement and cold start on the critical path. A Durable Object stays where it is first
   * created, so this placement is the session's: from both ends' signal sockets (each one's ingress and
   * netcheck), else the sender's own region. The same name as the Worker's relay route (`relayRoomName` of this
   * hub's owner key, its build space and the lowercase session id). Once per session and instance (a retried
   * `wg-init` does not fetch again; a wake forgets, and a second prewarm is harmless). Never awaited: the signal
   * is already on its way, and a failed prewarm only leaves the first join to create the object, as before.
   */
  private prewarmRelay(sessionId: string, from: Attachment, target: WebSocket) {
    if (this.env.LINK_RELAY_MODE === "off") return
    const id = sessionId.toLowerCase()
    if (this.prewarmed.has(id)) return
    const owner = this.boundOwner()
    if (!owner) return
    if (this.prewarmed.size >= PREWARMED_MAX) this.prewarmed.clear()
    this.prewarmed.add(id)
    const to = this.attach(target)
    const placed = relayPlacement(from.ingress, to?.ingress, locationHintOf(from.ingress))
    let hint = placed.hint
    // RFD 0142 O2: with the switch on, the user's own measured relay round trips for this network pair move the
    // relay off the estimate when another region ran clearly faster (region-pick.ts; nothing learned: unchanged).
    const learner = this.centralPick()
    const phone = from.kind === "phone" ? from : to?.kind === "phone" ? to : undefined
    const mac = from.kind === "mac" ? from : to?.kind === "mac" ? to : undefined
    if (learner && phone && mac) {
      const picked = learner.place(phone.deviceId, phone.ingress, mac.ingress, from.ingress, to?.ingress, placed.hint)
      if (picked.region !== placed.hint)
        console.log(JSON.stringify({ event: "relay_central_pick", by: picked.by, region: picked.region ?? null, estimate: placed.hint ?? null, ms: picked.ms ?? null }))
      hint = picked.region
    }
    const room = this.env.LINK_RELAY.get(this.env.LINK_RELAY.idFromName(relayRoomName(owner, this.boundSpace(), id)), hint ? { locationHint: hint } : undefined)
    this.ctx.waitUntil(
      room.fetch("https://link-relay/prewarm", { method: "POST" }).then(
        (r) => r.body?.cancel(),
        () => {}
      )
    )
  }

  /** The owner key this hub was bound to (null before its first bind). */
  private boundOwner(): string | null {
    if (this.ownerKey === undefined)
      this.ownerKey = this.sql.exec<{ value: string }>(`SELECT value FROM meta WHERE key = 'owner'`).toArray()[0]?.value ?? null
    return this.ownerKey
  }

  private session(id: string): SessionRow | undefined {
    const hit = this.sessions.get(id)
    if (hit) {
      if (Date.now() - hit.createdAt <= SESSION_TTL_MS) return hit
      this.expireSession(id)
      return undefined
    }
    const r = this.sql
      .exec<{ initiator: string; responder: string; created_at: number; initiator_ticket: string | null; responder_ticket: string | null }>(
        `SELECT initiator, responder, created_at, initiator_ticket, responder_ticket FROM sessions WHERE session_id = ?`,
        id
      )
      .toArray()[0]
    if (!r) return undefined
    if (Date.now() - r.created_at > SESSION_TTL_MS) {
      this.expireSession(id)
      return undefined
    }
    const s: SessionRow = { initiator: r.initiator, responder: r.responder, initiatorTicket: r.initiator_ticket, responderTicket: r.responder_ticket, createdAt: r.created_at }
    this.sessions.set(id, s)
    return s
  }

  /** `deviceId`'s relay ticket of session `s`, made now for a session opened before tickets existed. */
  private ticketOf(id: string, s: SessionRow, deviceId: string): string | null {
    const initiator = s.initiator === deviceId
    if (!initiator && s.responder !== deviceId) return null
    const stored = initiator ? s.initiatorTicket : s.responderTicket
    if (stored) return stored
    const made = newTicket()
    this.sql.exec(`UPDATE sessions SET ${initiator ? "initiator_ticket" : "responder_ticket"} = ? WHERE session_id = ?`, made, id)
    if (initiator) s.initiatorTicket = made
    else s.responderTicket = made
    return made
  }

  /** The ticket to stamp on a signal of session `id` sent to `to` (synchronous, so signals keep their order). */
  private ticketFor(id: string, to: string): string | null {
    const s = this.session(id)
    return s ? this.ticketOf(id, s, to) : null
  }

  private endSession(id: string) {
    this.sessions.delete(id)
    this.sql.exec(`DELETE FROM sessions WHERE session_id = ?`, id)
    this.closeRelay(id, RELAY_CLOSE.ended, "ended")
  }

  /** A session past its 24 h: gone, like an ended one, its relay sockets closed. */
  private expireSession(id: string) {
    this.sessions.delete(id)
    this.sql.exec(`DELETE FROM sessions WHERE session_id = ?`, id)
    this.closeRelay(id, RELAY_CLOSE.ended, "expired")
  }

  /**
   * Close the live relay sockets of session `id` (PROTOCOL.md "WebSocket relay"), when its relay object ever had
   * a join: a session's end, a device's removal and an account's deletion stop what is already relaying, not only
   * new joins. Never awaited by the caller: it must not hold up signaling.
   */
  private closeRelay(id: string, code: number, reason: string) {
    if (this.sql.exec(`SELECT 1 FROM relay_sessions WHERE session_id = ?`, id).toArray().length === 0) return
    this.sql.exec(`DELETE FROM relay_sessions WHERE session_id = ?`, id)
    const owner = this.boundOwner()
    if (!owner) return
    const room = this.env.LINK_RELAY.get(this.env.LINK_RELAY.idFromName(relayRoomName(owner, this.boundSpace(), id)))
    this.ctx.waitUntil(
      room.closeAll(code, reason).catch((e: unknown) => console.log(JSON.stringify({ msg: "relay close failed", error: String(e) })))
    )
  }

  private macRow(deviceId: string) {
    return this.sql
      .exec<{
        name: string
        owner_user_id: string
        owner_project_id: string | null
        team_id: string | null
        last_seen_at: number | null
        machine_id: string | null
        model_kind: string | null
        offline_reason: string | null
        offline_at: number | null
        offline_due: number | null
      }>(
        `SELECT name, owner_user_id, owner_project_id, team_id, last_seen_at, machine_id, model_kind, offline_reason, offline_at, offline_due FROM macs WHERE device_id = ?`,
        deviceId
      )
      .toArray()[0]
  }

  private macList(teamId?: string): Array<MacPresence> {
    const rows = teamId === undefined
      ? this.sql.exec<{ device_id: string }>(`SELECT device_id FROM macs ORDER BY name`).toArray()
      : this.sql.exec<{ device_id: string }>(`SELECT device_id FROM macs WHERE team_id = ? ORDER BY name`, teamId).toArray()
    return rows.map((r) => this.presence(r.device_id)!)
  }

  private presence(deviceId: string, now: number = Date.now()): MacPresence | undefined {
    const r = this.macRow(deviceId)
    if (!r) return undefined
    const ws = this.open(deviceId)
    const quietMs = ws ? this.quietMs(ws, now) : undefined
    const live = ws ? this.liveness(ws, now) : undefined
    const standby = this.standbySocket(deviceId) !== undefined
    // What the Mac said before it let go: for an offline Mac, and for an online one only when it said `sleep` (its socket
    // stays half open while it sleeps). A `quit` still on an open socket is the moment before its close.
    const reason = isOfflineReason(r.offline_reason) && (!ws || r.offline_reason === "sleep") ? r.offline_reason : undefined
    // Its socket closed without a word moments ago and the word is still held (`gone`): listed as it was, so a
    // list read meanwhile (`hello`, `/v1/me/macs`) does not say what the presence frames are holding back.
    const held = !ws && r.offline_due !== null && now < r.offline_due
    return {
      deviceId,
      name: r.name,
      teamId: r.team_id ?? "",
      online: !!ws || held,
      lastSeenAt: r.last_seen_at ? new Date(r.last_seen_at).toISOString() : null,
      ownerUserId: r.owner_user_id,
      machineId: r.machine_id ?? null,
      kind: r.model_kind ?? null,
      ...(quietMs !== undefined ? { quietMs } : {}),
      ...(live ? { awake: live.awake, ...(live.lastPingAgeMs !== undefined ? { lastPingAgeMs: live.lastPingAgeMs } : {}) } : {}),
      ...(ws && this.attach(ws).peerRelay ? { peerRelay: { deviceId, userId: r.owner_user_id, ...this.attach(ws).peerRelay! } } : {}),
      ...(standby ? { standby: true } : {}),
      ...(reason ? { offlineReason: reason, ...(r.offline_at ? { offlineAt: new Date(r.offline_at).toISOString() } : {}) } : {})
    }
  }

  /**
   * The verdict on an open Mac socket at `now`, by the rule the incident desk uses (`macVerdict`, within
   * ALIVE_WITHIN_MS). Only this socket speaks: an earlier socket's last ping says nothing about one that just
   * connected, and a connect alone proves nothing (a dark wake), so a socket that has not pinged is `null`.
   */
  private liveness(ws: WebSocket, now: number): { awake: boolean | null; lastPingAgeMs?: number } {
    const pinged = this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? null
    const verdict = macVerdict({ connected: true, lastPingAt: pinged, pings: pinged !== null }, now - ALIVE_WITHIN_MS)
    const awake = verdict === "awake" ? true : verdict === "mac_asleep" ? false : null
    return { awake, ...(pinged !== null ? { lastPingAgeMs: Math.min(LAST_PING_AGE_CAP_MS, Math.max(0, now - pinged)) } : {}) }
  }

  /**
   * Ms since the hub last heard this open socket: its connect or its last application ping (answered by the
   * runtime without waking the hub, which keeps its time). Undefined when it knows neither (a socket accepted
   * before `connectedAt` existed that never pinged).
   */
  private quietMs(ws: WebSocket, now: number): number | undefined {
    const heard = Math.max(this.attach(ws).connectedAt ?? 0, this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() ?? 0)
    return heard > 0 ? Math.max(0, now - heard) : undefined
  }

  /** The presence frame body: PROTOCOL.md `{deviceId, name, online, lastSeenAt, machineId, kind, quietMs, awake, lastPingAgeMs, peerRelay, offlineReason, offlineAt}`. */
  private presenceOf(deviceId: string, now: number = Date.now()) {
    const p = this.presence(deviceId, now)!
    // What the team hears now is what `announceFlips` compares against.
    const ws = p.online ? this.open(deviceId) : undefined
    if (ws && p.awake !== undefined && this.attach(ws).announcedAwake !== p.awake) this.setAttach(ws, { ...this.attach(ws), announcedAwake: p.awake })
    return {
      deviceId: p.deviceId,
      name: p.name,
      online: p.online,
      lastSeenAt: p.lastSeenAt,
      ...(p.machineId ? { machineId: p.machineId } : {}),
      ...(p.kind ? { kind: p.kind } : {}),
      ...(p.quietMs !== undefined ? { quietMs: p.quietMs } : {}),
      ...(p.awake !== undefined ? { awake: p.awake } : {}),
      ...(p.lastPingAgeMs !== undefined ? { lastPingAgeMs: p.lastPingAgeMs } : {}),
      ...(p.peerRelay ? { peerRelay: p.peerRelay } : {}),
      ...(p.standby ? { standby: true } : {}),
      ...(p.offlineReason ? { offlineReason: p.offlineReason, ...(p.offlineAt ? { offlineAt: p.offlineAt } : {}) } : {})
    }
  }

  /** To the sockets opened for `teamId` (the only team whose Macs they list). */
  private broadcast(teamId: string | null, text: string, except?: WebSocket) {
    for (const ws of this.ctx.getWebSockets()) {
      if (ws === except || ws.readyState !== WebSocket.OPEN) continue
      const att = this.attach(ws)
      if (!att || att.replaced || att.teamId !== teamId) continue
      try {
        ws.send(text)
      } catch {}
    }
  }

  private error(ws: WebSocket, code: string, message: string, sessionId?: string) {
    try {
      ws.send(JSON.stringify({ type: "error", code, message, ...(sessionId ? { sessionId } : {}) }))
    } catch {}
  }

  private relayError(ws: WebSocket, code: string, message: string, sessionId: string) {
    let sent = this.relayErrors.get(ws)
    if (!sent) {
      sent = new Map()
      this.relayErrors.set(ws, sent)
    }
    const now = Date.now()
    const last = sent.get(sessionId)
    if (last !== undefined && now - last < RELAY_ERROR_INTERVAL_MS) return
    if (sent.size >= 256) sent.clear()
    sent.set(sessionId, now)
    this.error(ws, code, message, sessionId)
  }

  private take(ws: WebSocket, kind: "text" | "binary"): boolean {
    const now = Date.now()
    let b = this.buckets.get(ws)
    if (!b) {
      b = { text: { t: BUCKETS.text.burst, at: now }, binary: { t: BUCKETS.binary.burst, at: now } }
      this.buckets.set(ws, b)
    }
    const s = b[kind]
    s.t = Math.min(BUCKETS[kind].burst, s.t + ((now - s.at) / 1000) * BUCKETS[kind].rate)
    s.at = now
    if (s.t < 1) return false
    s.t -= 1
    return true
  }
}
