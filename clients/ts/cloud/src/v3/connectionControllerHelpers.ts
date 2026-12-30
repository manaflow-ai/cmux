/**
 * Shared UI types & pure helpers for `CloudV3ConnectionController`:
 *  - Broad error/secret redaction (`sanitizeErrorMessage`)
 *  - Safe captive-portal banner derivation (`buildCaptivePortalBanner`)
 *  - Prototype-safe remote read-cursor frame parsing (`parseRemoteReadCursorFrame`)
 *  - Referential-stability structural snapshot equality (`areSnapshotsEqual`)
 *  - Browser / WKWebView online-offline monitor (`createBrowserNetworkMonitor`)
 */

import { sanitizePortalUrl, type CaptivePortalInfo, type CaptivePortalReason } from "./captivePortal.ts"
import type { OutboxEntry } from "./promptOutbox.ts"
import type { ReadCursorGetResponse, ReadCursorUpdateResponse } from "./readCursorSync.ts"
import { isValidV3Id, type HomeTailFrame, type TransportMode } from "./types.ts"

export const CAPTIVE_PORTAL_WAITING_MESSAGE = "Waiting for Wi-Fi sign-in…"
export const CAPTIVE_PORTAL_WAITING_DETAIL =
  "Your session is still signed in. Queued messages will send automatically once Wi-Fi sign-in completes."

export const READ_CURSOR_EVENTS = new Set(["read_cursor", "read_cursor_updated", "read.cursor"])

export type UiTransportMode = "wss" | "sse_fallback" | "reconnecting" | "captive_portal" | "offline"

export interface CloudV3OutboxBanner {
  readonly count: number
  readonly message: string
  readonly flushing: boolean
}

export interface CloudV3CaptivePortalBanner {
  readonly visible: true
  readonly message: string
  readonly detail: string
  /** Strictly sanitized `http:`/`https:` URL (no `javascript:`, `data:`, control chars, or `user:pass@host`). */
  readonly portalUrl: string | null
  /** Safe hostname parsed from `portalUrl` for UI display (never includes credentials or tokens). */
  readonly portalHost: string | null
  readonly reason: CaptivePortalReason
  readonly status: number
  readonly detectedAtMs: number
  /** Captive portals NEVER log the user out. */
  readonly loggedOut: false
}

export interface CloudV3ReadCursorState {
  readonly defaultSessionId: string
  readonly lastReadSeq: number
  readonly syncedSeq: number
  readonly sessions: Readonly<Record<string, number>>
  readonly syncedSessions: Readonly<Record<string, number>>
  readonly hasUnread: boolean
  readonly unreadFrameCount: number
}

export type CloudV3HistoryHydrationStatus = "idle" | "hydrating" | "ready" | "loading_older" | "error"

export interface CloudV3HistoryHydrationState {
  readonly status: CloudV3HistoryHydrationStatus
  readonly hydrated: boolean
  readonly tailLimit: number
  readonly frames: readonly HomeTailFrame[]
  readonly oldestSeq: number
  readonly newestSeq: number
  readonly lastDeliveredSeq: number
  readonly serverNewestSeq: number
  readonly nextBeforeSeq: number | null
  readonly nextAfterSeq: number | null
  readonly hasMoreBefore: boolean
  readonly hasMoreAfter: boolean
  readonly loadingOlder: boolean
  readonly truncated: boolean
  readonly bufferBytes: number
  readonly error: string | null
}

export interface CloudV3ConnectionSnapshot {
  readonly transportMode: UiTransportMode
  readonly rawTransportMode: TransportMode
  readonly modeReason: string
  readonly isOnline: boolean
  readonly isConnected: boolean
  readonly isDegraded: boolean
  readonly resilientEnabled: boolean
  readonly lastSeenSeq: number
  readonly pendingOutboxCount: number
  readonly pendingOutboxEntries: readonly OutboxEntry[]
  readonly outboxBanner: CloudV3OutboxBanner | null
  readonly captivePortalBanner: CloudV3CaptivePortalBanner | null
  readonly readCursorSync: CloudV3ReadCursorState
  readonly historyHydrationState: CloudV3HistoryHydrationState
  readonly fencingEpochStale: boolean
  readonly lastError: string | null
}

export interface NetworkStatusMonitor {
  isOnline(): boolean
  subscribe(onChange: (online: boolean) => void): () => void
}

export interface CloudV3ReadCursorHandle {
  markRead(lastReadSeq: number, options?: { readonly sessionId?: string; readonly fencingEpoch?: number }): boolean
  applyRemoteCursor(lastReadSeq: number, fencingEpoch?: number, sessionId?: string): boolean
  fetchCursor(sessionId?: string, signal?: AbortSignal): Promise<ReadCursorGetResponse>
  flush(sessionId?: string, signal?: AbortSignal): Promise<ReadCursorUpdateResponse | null>
  flushAll(signal?: AbortSignal): Promise<ReadonlyMap<string, ReadCursorUpdateResponse>>
  getLastReadSeq(sessionId?: string): number
  getSyncedSeq(sessionId?: string): number
}

const FORBIDDEN_PROTO_KEYS = new Set(["__proto__", "constructor", "prototype"])
const CONTROL_CHAR_PATTERN = /[\u0000-\u001f\u007f]/
const WHITESPACE_PATTERN = /\s/

// Ordered from broadest header/URL contexts down to standalone provider tokens and key-value secrets.
const COOKIE_HEADER_PATTERN = /\b(?:set-)?cookie\s*:\s*[^\r\n]*/gi
const AUTH_HEADER_PATTERN = /\bauthorization\s*:\s*[^\r\n]*/gi
const AUTH_SCHEME_TOKEN_PATTERN = /\b(bearer|basic)\s+(?:"[^"]*"|'[^']*'|[^\s,;]+)/gi
const URL_QUERY_SECRET_PATTERN =
  /([?&](?:access_token|id_token|refresh_token|auth_token|token|api_key|apikey|key|sig|signature|secret|password)=)[^&#\s]+/gi
const PROVIDER_TOKEN_PATTERN =
  /\b(?:sk-(?:proj-|ant-)?[A-Za-z0-9_-]{8,}|gh[oprsu]_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]{8,}|xox[baprs]-[A-Za-z0-9-]{8,}|AIza[A-Za-z0-9_-]{10,}|ya29\.[A-Za-z0-9._-]{10,})\b/g
const JWT_PATTERN = /\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b/g
const KV_SECRET_PATTERN =
  /\b(access_token|refresh_token|id_token|auth_token|token|secret|password|passwd|api_key|apikey)(\s*[=:]\s*)(?:"[^"]*"|'[^']*'|[^\s,&;'"}\]]+)/gi

export function mapUiTransportMode(rawMode: TransportMode, isOnline: boolean): UiTransportMode {
  if (!isOnline) return "offline"
  switch (rawMode) {
    case "wss":
      return "wss"
    case "sse_fallback":
      return "sse_fallback"
    case "captive_portal":
      return "captive_portal"
    case "connecting":
    case "reconnecting":
      return "reconnecting"
    case "idle":
    case "closed":
      return "offline"
  }
}

export function formatOutboxQueueMessage(count: number, flushing: boolean): string {
  if (count <= 0) return ""
  const noun = count === 1 ? "message" : "messages"
  if (flushing) {
    return `Sending ${count} queued ${noun}…`
  }
  return `${count} ${noun} queued — will send automatically when back online`
}

/**
 * Redacts cookies, authorization headers, URL query secrets, provider API tokens, JWTs,
 * and key-value credentials so sensitive material never surfaces in UI banners or error state.
 */
export function sanitizeErrorMessage(error: unknown): string {
  const raw = error instanceof Error ? error.message : String(error)
  return raw
    .replace(COOKIE_HEADER_PATTERN, "[REDACTED_COOKIE]")
    .replace(AUTH_HEADER_PATTERN, "Authorization: [REDACTED]")
    .replace(AUTH_SCHEME_TOKEN_PATTERN, (_match, scheme: string) => `${scheme} [REDACTED]`)
    .replace(URL_QUERY_SECRET_PATTERN, "$1[REDACTED]")
    .replace(JWT_PATTERN, "[REDACTED_JWT]")
    .replace(PROVIDER_TOKEN_PATTERN, "[REDACTED_TOKEN]")
    .replace(KV_SECRET_PATTERN, "$1$2[REDACTED]")
}

export function isSafePortalUrlCandidate(rawUrl: string | null | undefined): rawUrl is string {
  if (!rawUrl) return false
  if (CONTROL_CHAR_PATTERN.test(rawUrl)) return false
  const trimmed = rawUrl.replace(/^ +| +$/g, "")
  if (trimmed.length === 0) return false
  if (WHITESPACE_PATTERN.test(trimmed)) return false
  return true
}

export function buildCaptivePortalBanner(info: CaptivePortalInfo): CloudV3CaptivePortalBanner {
  const safePortalUrl = isSafePortalUrlCandidate(info.portalUrl)
    ? (sanitizePortalUrl(info.portalUrl, info.requestUrl) ?? null)
    : null
  let portalHost: string | null = null
  if (safePortalUrl) {
    try {
      const host = new URL(safePortalUrl).hostname
      portalHost = host.length > 0 ? host : null
    } catch {
      portalHost = null
    }
  }
  return {
    visible: true,
    message: CAPTIVE_PORTAL_WAITING_MESSAGE,
    detail: CAPTIVE_PORTAL_WAITING_DETAIL,
    portalUrl: safePortalUrl,
    portalHost,
    reason: info.reason,
    status: info.status,
    detectedAtMs: info.detectedAtMs,
    loggedOut: false
  }
}

export interface RemoteReadCursorPayload {
  readonly sessionId: string
  readonly lastReadSeq: number
  readonly fencingEpoch: number
}

function isNonNegativeSafeInt(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0
}

function readOwnField(record: Record<string, unknown>, key: string): unknown {
  return Object.hasOwn(record, key) ? record[key] : undefined
}

export function isForbiddenProtoKey(value: string): boolean {
  return FORBIDDEN_PROTO_KEYS.has(value)
}

export function parseRemoteReadCursorFrame(
  frame: HomeTailFrame,
  defaultSessionId: string,
  fallbackFencingEpoch: number
): RemoteReadCursorPayload | null {
  if (!READ_CURSOR_EVENTS.has(frame.event)) return null
  if (!frame.payload || typeof frame.payload !== "object" || Array.isArray(frame.payload)) return null
  const rec = frame.payload as Record<string, unknown>
  const rawSeq = readOwnField(rec, "last_read_seq") ?? readOwnField(rec, "lastReadSeq")
  if (!isNonNegativeSafeInt(rawSeq)) return null

  const rawSession = readOwnField(rec, "session_id") ?? readOwnField(rec, "sessionId")
  let sessionId = defaultSessionId
  if (rawSession !== undefined) {
    if (typeof rawSession !== "string" || isForbiddenProtoKey(rawSession) || !isValidV3Id(rawSession)) {
      return null
    }
    sessionId = rawSession
  } else if (isForbiddenProtoKey(sessionId)) {
    return null
  }

  const rawEpoch = readOwnField(rec, "fencing_epoch") ?? readOwnField(rec, "fencingEpoch")
  let fencingEpoch = fallbackFencingEpoch
  if (rawEpoch !== undefined) {
    if (!isNonNegativeSafeInt(rawEpoch)) return null
    fencingEpoch = rawEpoch
  }

  return { sessionId, lastReadSeq: rawSeq, fencingEpoch }
}

interface BrowserEventTargetLike {
  addEventListener?(type: string, listener: () => void): void
  removeEventListener?(type: string, listener: () => void): void
}

/** Safe browser / WKWebView online-offline monitor (falls back to always-online in non-DOM runtimes). */
export function createBrowserNetworkMonitor(): NetworkStatusMonitor {
  const g = globalThis as {
    navigator?: { readonly onLine?: unknown }
    addEventListener?: BrowserEventTargetLike["addEventListener"]
    removeEventListener?: BrowserEventTargetLike["removeEventListener"]
  }
  return {
    isOnline(): boolean {
      return typeof g.navigator?.onLine === "boolean" ? g.navigator.onLine : true
    },
    subscribe(onChange: (online: boolean) => void): () => void {
      if (typeof g.addEventListener !== "function" || typeof g.removeEventListener !== "function") {
        return () => undefined
      }
      const handleOnline = () => onChange(true)
      const handleOffline = () => onChange(false)
      g.addEventListener("online", handleOnline)
      g.addEventListener("offline", handleOffline)
      return () => {
        g.removeEventListener?.("online", handleOnline)
        g.removeEventListener?.("offline", handleOffline)
      }
    }
  }
}

export function areNumberRecordsEqual(
  a: Readonly<Record<string, number>>,
  b: Readonly<Record<string, number>>
): boolean {
  const aKeys = Object.keys(a)
  const bKeys = Object.keys(b)
  if (aKeys.length !== bKeys.length) return false
  for (const key of aKeys) {
    if (!Object.hasOwn(b, key) || a[key] !== b[key]) return false
  }
  return true
}

export function areSnapshotsEqual(a: CloudV3ConnectionSnapshot, b: CloudV3ConnectionSnapshot): boolean {
  if (
    a.transportMode !== b.transportMode ||
    a.rawTransportMode !== b.rawTransportMode ||
    a.modeReason !== b.modeReason ||
    a.isOnline !== b.isOnline ||
    a.isConnected !== b.isConnected ||
    a.isDegraded !== b.isDegraded ||
    a.resilientEnabled !== b.resilientEnabled ||
    a.lastSeenSeq !== b.lastSeenSeq ||
    a.pendingOutboxCount !== b.pendingOutboxCount ||
    a.fencingEpochStale !== b.fencingEpochStale ||
    a.lastError !== b.lastError
  ) {
    return false
  }
  if (
    a.outboxBanner?.count !== b.outboxBanner?.count ||
    a.outboxBanner?.message !== b.outboxBanner?.message ||
    a.outboxBanner?.flushing !== b.outboxBanner?.flushing
  ) {
    return false
  }
  if (
    a.captivePortalBanner?.portalUrl !== b.captivePortalBanner?.portalUrl ||
    a.captivePortalBanner?.reason !== b.captivePortalBanner?.reason ||
    a.captivePortalBanner?.status !== b.captivePortalBanner?.status ||
    a.captivePortalBanner?.detectedAtMs !== b.captivePortalBanner?.detectedAtMs
  ) {
    return false
  }
  if (
    a.readCursorSync.defaultSessionId !== b.readCursorSync.defaultSessionId ||
    a.readCursorSync.lastReadSeq !== b.readCursorSync.lastReadSeq ||
    a.readCursorSync.syncedSeq !== b.readCursorSync.syncedSeq ||
    a.readCursorSync.hasUnread !== b.readCursorSync.hasUnread ||
    a.readCursorSync.unreadFrameCount !== b.readCursorSync.unreadFrameCount ||
    !areNumberRecordsEqual(a.readCursorSync.sessions, b.readCursorSync.sessions) ||
    !areNumberRecordsEqual(a.readCursorSync.syncedSessions, b.readCursorSync.syncedSessions)
  ) {
    return false
  }
  const ah = a.historyHydrationState
  const bh = b.historyHydrationState
  if (
    ah.status !== bh.status ||
    ah.hydrated !== bh.hydrated ||
    ah.tailLimit !== bh.tailLimit ||
    ah.frames.length !== bh.frames.length ||
    ah.oldestSeq !== bh.oldestSeq ||
    ah.newestSeq !== bh.newestSeq ||
    ah.lastDeliveredSeq !== bh.lastDeliveredSeq ||
    ah.serverNewestSeq !== bh.serverNewestSeq ||
    ah.nextBeforeSeq !== bh.nextBeforeSeq ||
    ah.nextAfterSeq !== bh.nextAfterSeq ||
    ah.hasMoreBefore !== bh.hasMoreBefore ||
    ah.hasMoreAfter !== bh.hasMoreAfter ||
    ah.loadingOlder !== bh.loadingOlder ||
    ah.truncated !== bh.truncated ||
    ah.bufferBytes !== bh.bufferBytes ||
    ah.error !== bh.error
  ) {
    return false
  }
  for (let i = 0; i < ah.frames.length; i += 1) {
    if (ah.frames[i]?.seq !== bh.frames[i]?.seq) return false
  }
  if (a.pendingOutboxEntries.length !== b.pendingOutboxEntries.length) return false
  for (let i = 0; i < a.pendingOutboxEntries.length; i += 1) {
    const ae = a.pendingOutboxEntries[i]
    const be = b.pendingOutboxEntries[i]
    if (ae?.clientMsgId !== be?.clientMsgId || ae?.attempts !== be?.attempts || ae?.lastError !== be?.lastError) {
      return false
    }
  }
  return true
}
