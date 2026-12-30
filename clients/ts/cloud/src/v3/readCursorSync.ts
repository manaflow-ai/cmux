/**
 * Multi-Device Monotonic Read-Cursor Sync (`/v1/homes/{vm_id}/read-cursor`) — `cmux-platform#6021`.
 *
 * Debounces rapid local read advances, guarantees monotonic `max(old, new)` sequence progression,
 * ignores stale fencing epochs (both locally and fail-closed on server `409 Conflict`), and merges
 * higher remote read cursors from other devices (Mac / second laptop / phone).
 */

import {
  CaptivePortalError,
  readJsonResponseOrThrowCaptivePortal,
  type CaptivePortalInfo
} from "./captivePortal.ts"
import {
  assertNonNegativeSafeInt,
  assertValidV3Id,
  buildV3Headers,
  CloudV3HttpError,
  DEFAULT_SESSION_ID,
  extractErrorCode,
  isFencingEpochErrorBody,
  isRetryableHttpStatus,
  isValidV3Id,
  normalizeBaseUrl,
  StaleFencingEpochError,
  type CloudV3AuthContext
} from "./types.ts"

export const DEFAULT_READ_CURSOR_DEBOUNCE_MS = 250

function isNonNegativeSafeInt(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0
}

function parseServerCursorSeq(value: unknown, fallback: number, body: unknown): number {
  if (value === undefined) return fallback
  if (!isNonNegativeSafeInt(value)) {
    throw new CloudV3HttpError(502, "invalid_read_cursor_response", body, true)
  }
  return value
}

export interface ReadCursorRecord {
  readonly session_id: string
  readonly last_read_seq: number
  readonly updated_at_unix_ms: number
}

export interface ReadCursorUpdateResponse {
  readonly ok: true
  readonly vm_id: string
  readonly session_id: string
  readonly last_read_seq: number
  readonly previous_seq: number
  readonly advanced: boolean
  readonly updated_at_unix_ms: number
}

export interface ReadCursorGetResponse {
  readonly ok: true
  readonly vm_id: string
  readonly session_id: string
  readonly last_read_seq: number
  readonly updated_at_unix_ms: number
  readonly cursors: readonly ReadCursorRecord[]
}

export interface ReadCursorSyncOptions {
  /** Debounce window before flushing monotonic advances over HTTP (default `250 ms`). */
  readonly debounceMs?: number
  /**
   * HTTP method for read-cursor writes. Defaults to `"PUT"` matching `cmux-acpmux-v3-mux`
   * (`cmux-platform#6021`), or `"POST"` if routed through an edge proxy accepting POST.
   */
  readonly method?: "PUT" | "POST"
  /** Called whenever a local or server stale `fencing_epoch` is encountered. */
  readonly onStaleFencingEpoch?: (attemptedEpoch: number, activeEpoch: number, error?: StaleFencingEpochError) => void
  /** Called when a `/read-cursor` request is intercepted by a captive portal or proxy wall. */
  readonly onCaptivePortal?: (info: CaptivePortalInfo) => void
  /** Called when a background debounced sync fails with a non-fencing error. */
  readonly onSyncError?: (sessionId: string, error: Error) => void
  /** Called whenever any session's effective `last_read_seq` advances (locally or from remote). */
  readonly onCursorChange?: (sessionId: string, lastReadSeq: number) => void
  /** Called whenever any session's server-confirmed `syncedSeq` advances. */
  readonly onSyncedChange?: (sessionId: string, syncedSeq: number) => void
  readonly setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  readonly clearTimer?: (handle: ReturnType<typeof setTimeout>) => void
}

interface SessionCursorState {
  lastReadSeq: number
  syncedSeq: number
  fencingEpoch: number
  pendingEpoch: number
  timer: ReturnType<typeof setTimeout> | null
  inFlight: Promise<ReadCursorUpdateResponse | null> | null
}

export class ReadCursorSync {
  private readonly baseUrl: string
  private readonly doFetch: typeof fetch
  private readonly debounceMs: number
  private readonly method: "PUT" | "POST"
  private readonly setTimerFn: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  private readonly clearTimerFn: (handle: ReturnType<typeof setTimeout>) => void
  private readonly sessions = new Map<string, SessionCursorState>()
  private highestEpochSeen: number
  private disposed = false

  constructor(
    private readonly ctx: CloudV3AuthContext,
    private readonly options: ReadCursorSyncOptions = {}
  ) {
    assertValidV3Id(ctx.vmId, "vmId")
    assertValidV3Id(ctx.tenantId, "tenantId")
    this.baseUrl = normalizeBaseUrl(ctx.baseUrl)
    this.doFetch = ctx.fetch ?? fetch
    this.debounceMs = Math.max(0, options.debounceMs ?? DEFAULT_READ_CURSOR_DEBOUNCE_MS)
    this.method = options.method ?? "PUT"
    this.setTimerFn = options.setTimer ?? ((fn, ms) => setTimeout(fn, ms))
    this.clearTimerFn = options.clearTimer ?? ((handle) => clearTimeout(handle))
    this.highestEpochSeen = ctx.fencingEpoch()
  }

  /**
   * Records a local read advance and schedules a debounced monotonic sync.
   * Returns `false` and sends nothing if `fencingEpoch` is stale or `lastReadSeq` does not advance.
   */
  markRead(
    lastReadSeq: number,
    options: { readonly sessionId?: string; readonly fencingEpoch?: number } = {}
  ): boolean {
    if (this.disposed) return false
    assertNonNegativeSafeInt(lastReadSeq, "lastReadSeq")
    const sessionId = options.sessionId ?? DEFAULT_SESSION_ID
    assertValidV3Id(sessionId, "sessionId")

    const activeEpoch = Math.max(this.highestEpochSeen, this.ctx.fencingEpoch())
    const attemptedEpoch = options.fencingEpoch ?? activeEpoch
    assertNonNegativeSafeInt(attemptedEpoch, "fencingEpoch")

    if (attemptedEpoch < activeEpoch) {
      this.options.onStaleFencingEpoch?.(attemptedEpoch, activeEpoch)
      return false
    }
    this.highestEpochSeen = Math.max(this.highestEpochSeen, attemptedEpoch)

    const state = this.getOrCreateSession(sessionId, attemptedEpoch)
    if (attemptedEpoch < state.fencingEpoch) {
      this.options.onStaleFencingEpoch?.(attemptedEpoch, state.fencingEpoch)
      return false
    }
    if (lastReadSeq <= state.lastReadSeq) {
      return false
    }

    state.lastReadSeq = lastReadSeq
    state.fencingEpoch = attemptedEpoch
    state.pendingEpoch = attemptedEpoch
    this.options.onCursorChange?.(sessionId, lastReadSeq)
    this.scheduleFlush(sessionId, state)
    return true
  }

  /**
   * Applies a remote read-cursor update (e.g. received from another device over WSS/SSE).
   * Strictly ignores stale fencing epochs and regressive sequence numbers.
   */
  applyRemoteCursor(
    lastReadSeq: number,
    fencingEpoch: number,
    sessionId: string = DEFAULT_SESSION_ID
  ): boolean {
    assertNonNegativeSafeInt(lastReadSeq, "lastReadSeq")
    assertNonNegativeSafeInt(fencingEpoch, "fencingEpoch")
    assertValidV3Id(sessionId, "sessionId")

    const activeEpoch = Math.max(this.highestEpochSeen, this.ctx.fencingEpoch())
    if (fencingEpoch < activeEpoch) {
      this.options.onStaleFencingEpoch?.(fencingEpoch, activeEpoch)
      return false
    }
    this.highestEpochSeen = Math.max(this.highestEpochSeen, fencingEpoch)

    const state = this.getOrCreateSession(sessionId, fencingEpoch)
    if (fencingEpoch < state.fencingEpoch) {
      this.options.onStaleFencingEpoch?.(fencingEpoch, state.fencingEpoch)
      return false
    }
    state.fencingEpoch = Math.max(state.fencingEpoch, fencingEpoch)
    const prevSynced = state.syncedSeq
    if (lastReadSeq <= state.lastReadSeq) {
      state.syncedSeq = Math.max(state.syncedSeq, lastReadSeq)
      if (state.syncedSeq > prevSynced) {
        this.options.onSyncedChange?.(sessionId, state.syncedSeq)
      }
      return false
    }

    state.lastReadSeq = lastReadSeq
    state.syncedSeq = Math.max(state.syncedSeq, lastReadSeq)
    if (state.timer !== null) {
      this.clearTimerFn(state.timer)
      state.timer = null
    }
    this.options.onCursorChange?.(sessionId, lastReadSeq)
    if (state.syncedSeq > prevSynced) {
      this.options.onSyncedChange?.(sessionId, state.syncedSeq)
    }
    return true
  }

  /** Immediately flushes any pending read-cursor advance for `sessionId` (default `"default"`). */
  async flush(sessionId: string = DEFAULT_SESSION_ID, signal?: AbortSignal): Promise<ReadCursorUpdateResponse | null> {
    assertValidV3Id(sessionId, "sessionId")
    const state = this.sessions.get(sessionId)
    if (!state) return null
    if (state.timer !== null) {
      this.clearTimerFn(state.timer)
      state.timer = null
    }
    if (state.inFlight) {
      return state.inFlight
    }
    if (state.lastReadSeq <= state.syncedSeq) {
      return null
    }

    const activeEpoch = Math.max(this.highestEpochSeen, this.ctx.fencingEpoch())
    if (state.pendingEpoch < activeEpoch) {
      this.options.onStaleFencingEpoch?.(state.pendingEpoch, activeEpoch)
      return null
    }

    const targetSeq = state.lastReadSeq
    const epochToSend = Math.max(state.pendingEpoch, activeEpoch)
    let shouldReschedule = false
    const run = this.sendCursorUpdate(sessionId, targetSeq, epochToSend, signal)
      .then((reply) => {
        const prevSynced = state.syncedSeq
        const merged = Math.max(state.lastReadSeq, reply.last_read_seq)
        state.syncedSeq = Math.max(state.syncedSeq, targetSeq, reply.last_read_seq)
        if (merged > state.lastReadSeq) {
          state.lastReadSeq = merged
          this.options.onCursorChange?.(sessionId, merged)
        }
        if (state.syncedSeq > prevSynced) {
          this.options.onSyncedChange?.(sessionId, state.syncedSeq)
        }
        if (!this.disposed && state.lastReadSeq > state.syncedSeq && state.timer === null) {
          shouldReschedule = true
        }
        return reply
      })
      .catch((error: unknown) => {
        if (
          !(error instanceof StaleFencingEpochError) &&
          !this.disposed &&
          state.lastReadSeq > targetSeq &&
          state.lastReadSeq > state.syncedSeq &&
          state.timer === null
        ) {
          shouldReschedule = true
        }
        throw error
      })
      .finally(() => {
        if (state.inFlight === run) {
          state.inFlight = null
        }
        if (shouldReschedule && !this.disposed && state.lastReadSeq > state.syncedSeq && state.timer === null) {
          this.scheduleFlush(sessionId, state)
        }
      })

    state.inFlight = run
    return run
  }

  /** Flushes all sessions that have unsynced read-cursor advances. */
  async flushAll(signal?: AbortSignal): Promise<ReadonlyMap<string, ReadCursorUpdateResponse>> {
    const out = new Map<string, ReadCursorUpdateResponse>()
    for (const sessionId of this.sessions.keys()) {
      const reply = await this.flush(sessionId, signal)
      if (reply) out.set(sessionId, reply)
    }
    return out
  }

  /** Reads the authoritative server read cursor(s) via `GET /v1/homes/{vm_id}/read-cursor`. */
  async fetchCursor(
    sessionId: string = DEFAULT_SESSION_ID,
    signal?: AbortSignal
  ): Promise<ReadCursorGetResponse> {
    assertValidV3Id(sessionId, "sessionId")
    const epoch = Math.max(this.highestEpochSeen, this.ctx.fencingEpoch())
    const headers = await buildV3Headers(this.ctx, {
      fencingEpochOverride: epoch,
      extra: { accept: "application/json" }
    })
    const query = new URLSearchParams({ session_id: sessionId })
    const url = `${this.baseUrl}/v1/homes/${encodeURIComponent(this.ctx.vmId)}/read-cursor?${query.toString()}`
    const res = await this.doFetch(url, { method: "GET", headers, redirect: "manual", signal })
    let body: unknown
    try {
      body = await readJsonResponseOrThrowCaptivePortal(res, { requestUrl: url, endpoint: "read_cursor" })
    } catch (error) {
      if (error instanceof CaptivePortalError) {
        this.options.onCaptivePortal?.(error.info)
      }
      throw error
    }
    if (!res.ok) {
      if (res.status === 409 || isFencingEpochErrorBody(body)) {
        const err = new StaleFencingEpochError(epoch, body)
        this.options.onStaleFencingEpoch?.(epoch, epoch, err)
        throw err
      }
      throw new CloudV3HttpError(
        res.status,
        extractErrorCode(body, res.statusText || "read_cursor_get_failed"),
        body,
        isRetryableHttpStatus(res.status)
      )
    }

    if (!body || typeof body !== "object") {
      throw new CloudV3HttpError(502, "invalid_read_cursor_response", body, true)
    }
    const rec = body as Record<string, unknown>
    let replySessionId = sessionId
    if (rec.session_id !== undefined) {
      if (typeof rec.session_id !== "string" || !isValidV3Id(rec.session_id)) {
        throw new CloudV3HttpError(502, "invalid_read_cursor_response", body, true)
      }
      replySessionId = rec.session_id
    }
    const lastReadSeq = parseServerCursorSeq(rec.last_read_seq, 0, body)
    const cursors: Array<ReadCursorRecord> = []
    if (Array.isArray(rec.cursors)) {
      for (const rawItem of rec.cursors) {
        if (!rawItem || typeof rawItem !== "object") continue
        const item = rawItem as Record<string, unknown>
        if (
          typeof item.session_id === "string" &&
          isValidV3Id(item.session_id) &&
          isNonNegativeSafeInt(item.last_read_seq)
        ) {
          cursors.push({
            session_id: item.session_id,
            last_read_seq: item.last_read_seq,
            updated_at_unix_ms: isNonNegativeSafeInt(item.updated_at_unix_ms) ? item.updated_at_unix_ms : 0
          })
        }
      }
    }
    const reply: ReadCursorGetResponse = {
      ok: true,
      vm_id: typeof rec.vm_id === "string" ? rec.vm_id : this.ctx.vmId,
      session_id: replySessionId,
      last_read_seq: lastReadSeq,
      updated_at_unix_ms: isNonNegativeSafeInt(rec.updated_at_unix_ms) ? rec.updated_at_unix_ms : 0,
      cursors
    }

    this.applyRemoteCursor(reply.last_read_seq, epoch, reply.session_id)
    for (const item of cursors) {
      this.applyRemoteCursor(item.last_read_seq, epoch, item.session_id)
    }
    return reply
  }

  getLastReadSeq(sessionId: string = DEFAULT_SESSION_ID): number {
    return this.sessions.get(sessionId)?.lastReadSeq ?? 0
  }

  getSyncedSeq(sessionId: string = DEFAULT_SESSION_ID): number {
    return this.sessions.get(sessionId)?.syncedSeq ?? 0
  }

  getAllCursors(): Readonly<Record<string, number>> {
    const result: Record<string, number> = Object.create(null) as Record<string, number>
    for (const [sessionId, state] of this.sessions.entries()) {
      result[sessionId] = state.lastReadSeq
    }
    return result
  }

  getAllSyncedCursors(): Readonly<Record<string, number>> {
    const result: Record<string, number> = Object.create(null) as Record<string, number>
    for (const [sessionId, state] of this.sessions.entries()) {
      result[sessionId] = state.syncedSeq
    }
    return result
  }

  dispose(): void {
    this.disposed = true
    for (const state of this.sessions.values()) {
      if (state.timer !== null) {
        this.clearTimerFn(state.timer)
        state.timer = null
      }
    }
  }

  private getOrCreateSession(sessionId: string, epoch: number): SessionCursorState {
    let state = this.sessions.get(sessionId)
    if (!state) {
      state = {
        lastReadSeq: 0,
        syncedSeq: 0,
        fencingEpoch: epoch,
        pendingEpoch: epoch,
        timer: null,
        inFlight: null
      }
      this.sessions.set(sessionId, state)
    }
    return state
  }

  private scheduleFlush(sessionId: string, state: SessionCursorState): void {
    if (this.disposed) return
    if (state.timer !== null) {
      this.clearTimerFn(state.timer)
    }
    state.timer = this.setTimerFn(() => {
      state.timer = null
      void this.flush(sessionId).catch((error) => {
        if (error instanceof StaleFencingEpochError || error instanceof CaptivePortalError) return
        this.options.onSyncError?.(sessionId, error instanceof Error ? error : new Error(String(error)))
      })
    }, this.debounceMs)
  }

  private async sendCursorUpdate(
    sessionId: string,
    lastReadSeq: number,
    epoch: number,
    signal?: AbortSignal
  ): Promise<ReadCursorUpdateResponse> {
    const headers = await buildV3Headers(this.ctx, {
      fencingEpochOverride: epoch,
      extra: { "content-type": "application/json", accept: "application/json" }
    })
    const url = `${this.baseUrl}/v1/homes/${encodeURIComponent(this.ctx.vmId)}/read-cursor`
    const payload = {
      session_id: sessionId,
      last_read_seq: lastReadSeq,
      fencing_epoch: epoch,
      tenant_id: this.ctx.tenantId
    }
    const res = await this.doFetch(url, {
      method: this.method,
      headers,
      body: JSON.stringify(payload),
      redirect: "manual",
      signal
    })
    let body: unknown
    try {
      body = await readJsonResponseOrThrowCaptivePortal(res, { requestUrl: url, endpoint: "read_cursor" })
    } catch (error) {
      if (error instanceof CaptivePortalError) {
        this.options.onCaptivePortal?.(error.info)
      }
      throw error
    }
    if (!res.ok) {
      if (res.status === 409 || isFencingEpochErrorBody(body)) {
        const err = new StaleFencingEpochError(epoch, body)
        this.options.onStaleFencingEpoch?.(epoch, this.ctx.fencingEpoch(), err)
        throw err
      }
      throw new CloudV3HttpError(
        res.status,
        extractErrorCode(body, res.statusText || "read_cursor_update_failed"),
        body,
        isRetryableHttpStatus(res.status)
      )
    }
    const rec = (body && typeof body === "object" ? body : {}) as Record<string, unknown>
    const serverSeq = parseServerCursorSeq(rec.last_read_seq, lastReadSeq, body)
    return {
      ok: true,
      vm_id: typeof rec.vm_id === "string" ? rec.vm_id : this.ctx.vmId,
      session_id: typeof rec.session_id === "string" && isValidV3Id(rec.session_id) ? rec.session_id : sessionId,
      last_read_seq: serverSeq,
      previous_seq: isNonNegativeSafeInt(rec.previous_seq) ? rec.previous_seq : 0,
      advanced: Boolean(rec.advanced),
      updated_at_unix_ms: isNonNegativeSafeInt(rec.updated_at_unix_ms) ? rec.updated_at_unix_ms : 0
    }
  }
}
