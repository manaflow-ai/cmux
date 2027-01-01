/**
 * Cloud v3 "One Computer" Resilient Client Transport (`CloudV3HomeTransport`).
 *
 * Orchestrates all four merged Cloud v3 server primitives (`cmux-platform#6021` & `#6037`):
 *  1. Slow-Wi-Fi Tail-First Replay (`GET /v1/homes/{vm_id}/tail?limit=N&before_seq=...`)
 *  2. Idempotent Prompt Outbox (`POST /v1/homes/{vm_id}/rpc` with `client_msg_id` + `request_hash`)
 *  3. Multi-Device Monotonic Read-Cursor Sync (`PUT /v1/homes/{vm_id}/read-cursor`, debounced)
 *  4. Corporate-Proxy Automatic `WSS -> HTTP/2 SSE + POST` Fallback (`GET /v1/homes/{vm_id}/events`
 *     with `Last-Event-ID` gapless resume, `: keepalive` handling, and exponential-backoff + jitter
 *     `WSS` upgrade recovery probing)
 *
 * Strictly gated behind the default-OFF feature flag (`CLOUD_V3_RESILIENT_TRANSPORT` /
 * `resilientTransportEnabled: false`) so existing WebSocket connections have zero regressions.
 */

import { CaptivePortalError, type CaptivePortalInfo } from "./captivePortal.ts"
import { PromptOutbox, type PromptOutboxOptions, type PromptRpcRequest, type PromptRpcResponse } from "./promptOutbox.ts"
import { ReadCursorSync, type ReadCursorSyncOptions } from "./readCursorSync.ts"
import { openSseEventStream, type SseEventStreamHandle } from "./sseClient.ts"
import { TailReplayClient } from "./tailReplay.ts"
import {
  assertValidV3Id,
  CloudV3HttpError,
  DEFAULT_TAIL_LIMIT,
  isCloudV3ResilientTransportEnabled,
  StaleFencingEpochError,
  toWebSocketBaseUrl,
  type CloudV3AuthContext,
  type HomeTailFrame,
  type HomeTailPage,
  type ResilientTransportGateOptions,
  type SseTruncatedEvent,
  type TransportMode,
  type WebSocketLike
} from "./types.ts"

const WS_OPEN = 1
const WS_CLOSING = 2

export const DEFAULT_WS_HANDSHAKE_TIMEOUT_MS = 3_000
export const DEFAULT_WS_RECOVERY_INITIAL_DELAY_MS = 5_000
export const DEFAULT_WS_RECOVERY_MAX_DELAY_MS = 120_000
export const DEFAULT_WS_RECOVERY_MULTIPLIER = 2
export const DEFAULT_WS_RECOVERY_JITTER_RATIO = 0.25
export const DEFAULT_SSE_RECONNECT_INITIAL_DELAY_MS = 500
export const DEFAULT_SSE_RECONNECT_MAX_DELAY_MS = 15_000
export const DEFAULT_MAX_CATCHUP_PAGES = 32

export interface CloudV3HomeTransportOptions extends CloudV3AuthContext, ResilientTransportGateOptions {
  /** Override WebSocket URL (defaults to `{wsBase}/v1/ws/attach`). */
  readonly wsUrl?: string
  /** Optional WebSocket subprotocols. */
  readonly wsProtocols?: readonly string[]
  /** Injectable WebSocket factory (defaults to global `WebSocket`). */
  readonly createWebSocket?: (url: string, protocols?: readonly string[]) => WebSocketLike
  /** Initial tail page size on cold open / reconnect (default `50`). */
  readonly tailLimit?: number
  /** Hydrate tail immediately on connect when resilient mode is enabled (default `true`). */
  readonly hydrateOnConnect?: boolean
  /** Handshake timeout before treating WSS as blocked by a corporate proxy (default `3000 ms`). */
  readonly wsHandshakeTimeoutMs?: number
  /** Initial delay before probing WSS upgrade recovery while in SSE fallback (default `5000 ms`). */
  readonly wsRecoveryInitialDelayMs?: number
  /** Maximum delay between WSS upgrade recovery probes (default `120000 ms`). */
  readonly wsRecoveryMaxDelayMs?: number
  /** Exponential multiplier for WSS recovery probes (default `2`). */
  readonly wsRecoveryMultiplier?: number
  /** Jitter fraction `[0, 1]` applied symmetrically around probe delay (default `0.25`). */
  readonly wsRecoveryJitterRatio?: number
  /** SSE keepalive watchdog timeout (default `45000 ms`). */
  readonly sseKeepaliveTimeoutMs?: number
  /** SSE connect/header timeout before HTTP headers arrive (defaults to `sseKeepaliveTimeoutMs`). */
  readonly sseConnectTimeoutMs?: number
  readonly sseReconnectInitialDelayMs?: number
  readonly sseReconnectMaxDelayMs?: number
  /** Maximum pages fetched during a single WSS recovery gapless catch-up (default `32`). */
  readonly maxCatchUpPages?: number
  readonly outbox?: PromptOutboxOptions
  readonly readCursor?: ReadCursorSyncOptions
  readonly onModeChange?: (mode: TransportMode, reason: string) => void
  readonly onTailHydrated?: (page: HomeTailPage) => void
  readonly onFrame?: (frame: HomeTailFrame, source: "wss" | "sse") => void
  readonly onTruncated?: (event: SseTruncatedEvent) => void
  readonly onKeepalive?: (comment: string) => void
  readonly onCaptivePortal?: (info: CaptivePortalInfo) => void
  readonly onCaptivePortalCleared?: () => void
  readonly onFencingEpochStale?: (error: StaleFencingEpochError) => void
  readonly onError?: (error: Error) => void
  readonly random?: () => number
  readonly setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  readonly clearTimer?: (handle: ReturnType<typeof setTimeout>) => void
}

export interface CloudV3TransportSnapshot {
  readonly mode: TransportMode
  readonly resilientEnabled: boolean
  readonly lastSeenSeq: number
  readonly pendingOutboxCount: number
  readonly captivePortal: CaptivePortalInfo | null
}

export function computeBackoffWithJitter(
  attempt: number,
  initialMs: number,
  maxMs: number,
  multiplier: number,
  jitterRatio: number,
  random: () => number
): number {
  const base = Math.min(maxMs, initialMs * multiplier ** Math.max(0, attempt))
  const clampedJitter = Math.max(0, Math.min(1, jitterRatio))
  const spread = base * clampedJitter
  const jittered = base - spread / 2 + random() * spread
  return Math.max(0, Math.round(jittered))
}

function parseWsFrame(data: unknown): HomeTailFrame | null {
  if (typeof data !== "string") return null
  try {
    const parsed: unknown = JSON.parse(data)
    if (!parsed || typeof parsed !== "object") return null
    const rec = parsed as Record<string, unknown>
    if (typeof rec.seq !== "number" || !Number.isSafeInteger(rec.seq) || rec.seq < 0) return null
    return {
      seq: rec.seq,
      ts_unix_ms: typeof rec.ts_unix_ms === "number" ? rec.ts_unix_ms : Date.now(),
      event: typeof rec.event === "string" ? rec.event : "frame",
      payload: "payload" in rec ? rec.payload : parsed
    }
  } catch {
    return null
  }
}

export class CloudV3HomeTransport {
  readonly resilientEnabled: boolean
  readonly tail: TailReplayClient
  readonly outbox: PromptOutbox
  readonly readCursor: ReadCursorSync

  private readonly wsUrl: string
  private readonly wsProtocols?: readonly string[]
  private readonly createWs: (url: string, protocols?: readonly string[]) => WebSocketLike
  private readonly tailLimit: number
  private readonly hydrateOnConnect: boolean
  private readonly wsHandshakeTimeoutMs: number
  private readonly wsRecoveryInitialDelayMs: number
  private readonly wsRecoveryMaxDelayMs: number
  private readonly wsRecoveryMultiplier: number
  private readonly wsRecoveryJitterRatio: number
  private readonly sseKeepaliveTimeoutMs?: number
  private readonly sseConnectTimeoutMs?: number
  private readonly sseReconnectInitialDelayMs: number
  private readonly sseReconnectMaxDelayMs: number
  private readonly maxCatchUpPages: number
  private readonly random: () => number
  private readonly setTimerFn: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  private readonly clearTimerFn: (handle: ReturnType<typeof setTimeout>) => void

  private _mode: TransportMode = "idle"
  private _captivePortalInfo: CaptivePortalInfo | null = null
  private lastNotifiedCaptiveInfo: CaptivePortalInfo | null = null
  private activeWs: WebSocketLike | null = null
  private detachActiveWsListeners: (() => void) | null = null
  private probeWs: WebSocketLike | null = null
  private activeSse: SseEventStreamHandle | null = null
  private sseDialController: AbortController | null = null
  private recoveryTimer: ReturnType<typeof setTimeout> | null = null
  private sseReconnectTimer: ReturnType<typeof setTimeout> | null = null
  private connectPromise: Promise<TransportMode> | null = null
  private retryPromise: Promise<TransportMode> | null = null
  private wsProbePromise: Promise<void> | null = null
  private wsCatchUpBuffer: Array<HomeTailFrame> | null = null
  private readonly activeDials = new Set<() => void>()
  private readonly closeController = new AbortController()
  private recoveryAttempt = 0
  private sseReconnectAttempt = 0
  private closed = false

  constructor(private readonly options: CloudV3HomeTransportOptions) {
    assertValidV3Id(options.vmId, "vmId")
    assertValidV3Id(options.tenantId, "tenantId")
    this.resilientEnabled = isCloudV3ResilientTransportEnabled({
      resilientTransportEnabled: options.resilientTransportEnabled,
      env: options.env
    })
    this.wsUrl = options.wsUrl ?? `${toWebSocketBaseUrl(options.baseUrl)}/v1/ws/attach`
    this.wsProtocols = options.wsProtocols
    this.createWs =
      options.createWebSocket ??
      ((url, protocols) => new WebSocket(url, protocols ? [...protocols] : undefined) as unknown as WebSocketLike)
    this.tailLimit = options.tailLimit ?? DEFAULT_TAIL_LIMIT
    this.hydrateOnConnect = options.hydrateOnConnect ?? true
    this.wsHandshakeTimeoutMs = options.wsHandshakeTimeoutMs ?? DEFAULT_WS_HANDSHAKE_TIMEOUT_MS
    this.wsRecoveryInitialDelayMs = options.wsRecoveryInitialDelayMs ?? DEFAULT_WS_RECOVERY_INITIAL_DELAY_MS
    this.wsRecoveryMaxDelayMs = options.wsRecoveryMaxDelayMs ?? DEFAULT_WS_RECOVERY_MAX_DELAY_MS
    this.wsRecoveryMultiplier = options.wsRecoveryMultiplier ?? DEFAULT_WS_RECOVERY_MULTIPLIER
    this.wsRecoveryJitterRatio = options.wsRecoveryJitterRatio ?? DEFAULT_WS_RECOVERY_JITTER_RATIO
    this.sseKeepaliveTimeoutMs = options.sseKeepaliveTimeoutMs
    this.sseConnectTimeoutMs = options.sseConnectTimeoutMs
    this.sseReconnectInitialDelayMs = options.sseReconnectInitialDelayMs ?? DEFAULT_SSE_RECONNECT_INITIAL_DELAY_MS
    this.sseReconnectMaxDelayMs = options.sseReconnectMaxDelayMs ?? DEFAULT_SSE_RECONNECT_MAX_DELAY_MS
    this.maxCatchUpPages = Math.max(1, options.maxCatchUpPages ?? DEFAULT_MAX_CATCHUP_PAGES)
    this.random = options.random ?? (() => Math.random())
    this.setTimerFn = options.setTimer ?? ((fn, ms) => setTimeout(fn, ms))
    this.clearTimerFn = options.clearTimer ?? ((handle) => clearTimeout(handle))

    this.tail = new TailReplayClient(options, {
      onCaptivePortal: (info) => this.handleCaptivePortalDetected(info, true)
    })
    this.outbox = new PromptOutbox(options, {
      ...options.outbox,
      onStaleFencingEpoch: (err) => {
        options.outbox?.onStaleFencingEpoch?.(err)
        options.onFencingEpochStale?.(err)
      },
      onCaptivePortal: (info) => {
        options.outbox?.onCaptivePortal?.(info)
        this.handleCaptivePortalDetected(info, true)
      }
    }, this.closeController.signal)
    this.readCursor = new ReadCursorSync(options, {
      ...options.readCursor,
      setTimer: options.readCursor?.setTimer ?? this.setTimerFn,
      clearTimer: options.readCursor?.clearTimer ?? this.clearTimerFn,
      onStaleFencingEpoch: (attempted, active, err) => {
        options.readCursor?.onStaleFencingEpoch?.(attempted, active, err)
        if (err) options.onFencingEpochStale?.(err)
      },
      onCaptivePortal: (info) => {
        options.readCursor?.onCaptivePortal?.(info)
        this.handleCaptivePortalDetected(info, true)
      }
    })
  }

  get mode(): TransportMode {
    return this._mode
  }

  get captivePortalInfo(): CaptivePortalInfo | null {
    return this._captivePortalInfo
  }

  get lastSeenSeq(): number {
    return this.tail.getLastSeenSeq()
  }

  getSnapshot(): CloudV3TransportSnapshot {
    return {
      mode: this._mode,
      resilientEnabled: this.resilientEnabled,
      lastSeenSeq: this.lastSeenSeq,
      pendingOutboxCount: this.outbox.pending().length,
      captivePortal: this._captivePortalInfo
    }
  }

  /**
   * Connects to the Home transport (single-flight guarded against re-entrant calls).
   * - When `resilientEnabled === false` (default): opens plain WebSocket only (zero fallback/hydration).
   * - When `resilientEnabled === true`: hydrates `/tail` first, attempts WSS upgrade, and falls back
   *   automatically to `GET /v1/homes/{vm_id}/events` (SSE) + `POST /rpc` with WSS recovery probes.
   */
  connect(): Promise<TransportMode> {
    if (this.closed) {
      return Promise.reject(new Error("CloudV3HomeTransport is closed"))
    }
    if (this.connectPromise) {
      return this.connectPromise
    }
    if (
      this._mode === "wss" ||
      this._mode === "sse_fallback" ||
      this._mode === "reconnecting" ||
      this._mode === "captive_portal"
    ) {
      return Promise.resolve(this._mode)
    }
    const run = this.connectInternal().finally(() => {
      if (this.connectPromise === run) {
        this.connectPromise = null
      }
    })
    this.connectPromise = run
    return run
  }

  private async connectInternal(): Promise<TransportMode> {
    this.setMode("connecting", "connect")

    if (!this.resilientEnabled) {
      try {
        const ws = await this.dialWebSocket()
        if (this.closed) {
          this.safeCloseWs(ws)
          return "closed"
        }
        this.attachActiveWs(ws)
        this.setMode("wss", "plain_ws_connected")
        return this._mode
      } catch (err) {
        if (!this.closed) {
          this.setMode("idle", "plain_ws_connect_failed")
        }
        throw err
      }
    }

    if (this.hydrateOnConnect) {
      try {
        const page = await this.tail.hydrateTail(this.tailLimit, this.closeController.signal)
        if (this.closed) return "closed"
        this.options.onTailHydrated?.(page)
      } catch (error) {
        if (this.closed) return "closed"
        if (error instanceof StaleFencingEpochError) {
          this.failClosed("stale_fencing_epoch", error, true)
          throw error
        }
        if (error instanceof CaptivePortalError) {
          this.handleCaptivePortalDetected(error.info, true)
          return this._mode
        }
        // Tail hydration failure should not block establishing live transport on transient blips.
        this.options.onError?.(error instanceof Error ? error : new Error(String(error)))
      }
    }

    if (this.closed) return "closed"
    if (this.isCaptivePortalMode()) return this._mode

    try {
      const ws = await this.dialWebSocket()
      if (this.closed) {
        this.safeCloseWs(ws)
        return "closed"
      }
      const wasCaptivePortal = this.isCaptivePortalMode()
      this.clearTimers()
      this.abortInFlightSseDial("wss_connected")
      if (this.activeSse) {
        const prevSse = this.activeSse
        this.activeSse = null
        prevSse.close()
      }
      if (this.probeWs) {
        this.safeCloseWs(this.probeWs)
        this.probeWs = null
      }
      this.attachActiveWs(ws)
      this.recoveryAttempt = 0
      this.sseReconnectAttempt = 0
      this.clearCaptivePortalState()
      this.setMode("wss", wasCaptivePortal ? "captive_portal_cleared_wss" : "wss_connected")
      if (wasCaptivePortal) {
        this.options.onCaptivePortalCleared?.()
      }
      this.flushPendingOutboxAndCursors()
      return this._mode
    } catch (wsError) {
      if (this.closed) return "closed"
      if (this.isCaptivePortalMode()) return this._mode
      const reason = wsError instanceof Error ? wsError.message : "wss_handshake_failed"
      await this.enterSseFallbackOrRecover(reason)
      return this._mode
    }
  }

  /** Sends an idempotent prompt through `PromptOutbox` (works across WSS, SSE fallback, and drops). */
  sendPrompt(request: PromptRpcRequest, signal?: AbortSignal): Promise<PromptRpcResponse> {
    return this.outbox.send(request, signal)
  }

  /** Lazy backward scroll pagination (`GET /v1/homes/{vm_id}/tail?before_seq=...`). */
  loadOlder(limit: number = this.tailLimit, signal?: AbortSignal): Promise<HomeTailPage | null> {
    return this.tail.loadOlder(limit, signal)
  }

  /** Monotonic debounced read-cursor update. */
  markRead(lastReadSeq: number, options?: { readonly sessionId?: string; readonly fencingEpoch?: number }): boolean {
    return this.readCursor.markRead(lastReadSeq, options)
  }

  /**
   * Immediately triggers an out-of-band recovery probe (e.g. after the user signs into a Wi-Fi
   * captive portal or browser reports `online`), resetting backoff timers cleanly.
   */
  retryRecoveryNow(): Promise<TransportMode> {
    if (this.closed) {
      return Promise.reject(new Error("CloudV3HomeTransport is closed"))
    }
    if (this._mode === "idle") {
      return this.connect()
    }
    if (this._mode === "connecting" && this.connectPromise) {
      return this.connectPromise
    }
    if (this._mode === "wss") {
      this.flushPendingOutboxAndCursors()
      return Promise.resolve("wss")
    }
    if (this.retryPromise) {
      return this.retryPromise
    }
    const run = (async (): Promise<TransportMode> => {
      if (!this.resilientEnabled) {
        return this.connect()
      }
      this.clearTimers()
      this.recoveryAttempt = 0
      this.sseReconnectAttempt = 0
      await this.runWsRecoveryProbe()
      if (!this.closed && !this.isWssActive() && !this.activeSse && this._mode !== "sse_fallback") {
        await this.enterSseFallbackOrRecover("manual_retry_recovery")
      }
      return this._mode
    })().finally(() => {
      if (this.retryPromise === run) {
        this.retryPromise = null
      }
    })
    this.retryPromise = run
    return run
  }

  close(): void {
    if (this.closed) return
    this.shutdownResources()
    this.setMode("closed", "closed_locally")
  }

  private shutdownResources(): void {
    this.closed = true
    this._captivePortalInfo = null
    this.lastNotifiedCaptiveInfo = null
    this.wsCatchUpBuffer = null
    this.abortInFlightSseDial(new Error("CloudV3HomeTransport closed"))
    this.closeController.abort(new Error("CloudV3HomeTransport closed"))
    this.clearTimers()
    for (const cancelDial of Array.from(this.activeDials)) {
      cancelDial()
    }
    this.activeDials.clear()
    this.readCursor.dispose()
    if (this.activeSse) {
      this.activeSse.close()
      this.activeSse = null
    }
    if (this.probeWs) {
      this.safeCloseWs(this.probeWs)
      this.probeWs = null
    }
    this.detachActiveWs(true)
  }

  private failClosed(reason: string, error: Error, isStaleFencingEpoch: boolean): void {
    if (this.closed) return
    this.shutdownResources()
    if (isStaleFencingEpoch && error instanceof StaleFencingEpochError) {
      this.options.onFencingEpochStale?.(error)
    }
    this.options.onError?.(error)
    this.setMode("closed", reason)
  }

  private setMode(next: TransportMode, reason: string): void {
    if (this._mode === next) return
    this._mode = next
    this.options.onModeChange?.(next, reason)
  }

  private clearTimers(): void {
    if (this.recoveryTimer !== null) {
      this.clearTimerFn(this.recoveryTimer)
      this.recoveryTimer = null
    }
    if (this.sseReconnectTimer !== null) {
      this.clearTimerFn(this.sseReconnectTimer)
      this.sseReconnectTimer = null
    }
  }

  private abortInFlightSseDial(reason?: unknown): void {
    const ctrl = this.sseDialController
    if (ctrl) {
      this.sseDialController = null
      ctrl.abort(reason)
    }
  }

  private safeCloseWs(ws: WebSocketLike): void {
    try {
      if (ws.readyState < WS_CLOSING) {
        ws.close(1000, "closed")
      }
    } catch {
      // Ignore already-closed sockets.
    }
  }

  private detachActiveWs(closeSocket: boolean): void {
    const prev = this.activeWs
    this.activeWs = null
    const detach = this.detachActiveWsListeners
    this.detachActiveWsListeners = null
    detach?.()
    if (closeSocket && prev) {
      this.safeCloseWs(prev)
    }
  }

  private dialWebSocket(onSocketCreated?: (ws: WebSocketLike) => void): Promise<WebSocketLike> {
    return new Promise((resolve, reject) => {
      if (this.closed) {
        reject(new Error("CloudV3HomeTransport is closed"))
        return
      }
      let settled = false
      let ws: WebSocketLike
      try {
        ws = this.createWs(this.wsUrl, this.wsProtocols)
      } catch (error) {
        reject(error instanceof Error ? error : new Error(String(error)))
        return
      }
      onSocketCreated?.(ws)

      if (ws.readyState === WS_OPEN) {
        resolve(ws)
        return
      }

      const onOpen = () => finishOk()
      const onError = () => finishErr("WebSocket handshake error (possible corporate proxy block)")
      const onClose = (ev: { readonly code?: number; readonly reason?: string }) =>
        finishErr(`WebSocket closed before open (code=${ev.code ?? 0})`)

      const cleanup = () => {
        this.clearTimerFn(timer)
        this.activeDials.delete(cancelDial)
        ws.removeEventListener?.("open", onOpen)
        ws.removeEventListener?.("error", onError)
        ws.removeEventListener?.("close", onClose)
      }

      const finishOk = () => {
        if (settled) return
        settled = true
        cleanup()
        resolve(ws)
      }

      const finishErr = (reason: string) => {
        if (settled) return
        settled = true
        cleanup()
        this.safeCloseWs(ws)
        reject(new Error(reason))
      }

      const cancelDial = () => {
        finishErr("CloudV3HomeTransport closed")
      }

      const timer = this.setTimerFn(() => {
        finishErr(`WebSocket handshake timed out after ${this.wsHandshakeTimeoutMs}ms`)
      }, this.wsHandshakeTimeoutMs)

      this.activeDials.add(cancelDial)

      ws.addEventListener("open", onOpen)
      ws.addEventListener("error", onError)
      ws.addEventListener("close", onClose)
    })
  }

  private handleActiveWsFrame(frame: HomeTailFrame): void {
    if (this.wsCatchUpBuffer !== null) {
      this.wsCatchUpBuffer.push(frame)
      return
    }
    if (this.tail.ingestLiveFrame(frame)) {
      this.options.onFrame?.(frame, "wss")
    }
  }

  private attachActiveWs(ws: WebSocketLike): void {
    this.detachActiveWs(this.activeWs !== ws)
    this.activeWs = ws
    const onMessage = (event: { readonly data: unknown }) => {
      if (this.closed || this.activeWs !== ws) return
      const frame = parseWsFrame(event.data)
      if (!frame) return
      this.handleActiveWsFrame(frame)
    }
    const onClose = (event: { readonly code?: number; readonly reason?: string }) => {
      if (this.closed || this.activeWs !== ws) return
      this.wsCatchUpBuffer = null
      this.detachActiveWs(false)
      if (!this.resilientEnabled) {
        this.setMode("closed", `ws_closed_${event.code ?? 0}`)
        return
      }
      const reason = `wss_disconnected_${event.code ?? 0}`
      this.setMode("reconnecting", reason)
      void this.enterSseFallbackOrRecover(reason)
    }
    ws.addEventListener("message", onMessage)
    ws.addEventListener("close", onClose)
    this.detachActiveWsListeners = () => {
      ws.removeEventListener?.("message", onMessage)
      ws.removeEventListener?.("close", onClose)
    }
  }

  private isWssActive(): boolean {
    return this._mode === "wss" || this.activeWs !== null
  }

  private isCaptivePortalMode(): boolean {
    return this._mode === "captive_portal"
  }

  private clearCaptivePortalState(): void {
    this._captivePortalInfo = null
    this.lastNotifiedCaptiveInfo = null
  }

  private flushPendingOutboxAndCursors(): void {
    void this.outbox.flush().catch((err) => {
      if (err instanceof CaptivePortalError) return
      this.options.onError?.(err instanceof Error ? err : new Error(String(err)))
    })
    void this.readCursor.flushAll(this.closeController.signal).catch((err) => {
      if (err instanceof CaptivePortalError || err instanceof StaleFencingEpochError) return
      this.options.onError?.(err instanceof Error ? err : new Error(String(err)))
    })
  }

  private handleCaptivePortalDetected(info: CaptivePortalInfo, scheduleRecovery: boolean): void {
    if (this.closed) return
    this._captivePortalInfo = info
    if (this.lastNotifiedCaptiveInfo !== info) {
      this.lastNotifiedCaptiveInfo = info
      this.options.onCaptivePortal?.(info)
    }
    if (!this.resilientEnabled) return
    // Tear down any half-open socket or stale SSE stream so backoff recovery takes over cleanly.
    this.wsCatchUpBuffer = null
    this.abortInFlightSseDial("captive_portal_detected")
    if (this.activeSse) {
      const prevSse = this.activeSse
      this.activeSse = null
      prevSse.close()
    }
    if (this.probeWs) {
      this.safeCloseWs(this.probeWs)
      this.probeWs = null
    }
    this.detachActiveWs(true)
    this.setMode("captive_portal", `captive_portal_${info.reason}`)
    if (scheduleRecovery) {
      this.scheduleSseReconnect(true)
      this.scheduleWsRecoveryProbe()
    }
  }

  private async enterSseFallbackOrRecover(reason: string): Promise<void> {
    if (this.closed || this.isWssActive()) return
    try {
      await this.enterSseFallback(reason)
    } catch (err) {
      if (this.closed || this.isWssActive()) return
      const error = err instanceof Error ? err : new Error(String(err))
      if (error instanceof StaleFencingEpochError) {
        this.failClosed("stale_fencing_epoch", error, true)
        return
      }
      if (error instanceof CaptivePortalError) {
        this.handleCaptivePortalDetected(error.info, true)
        return
      }
      if (error instanceof CloudV3HttpError && !error.retryable) {
        this.failClosed(`fatal_sse_${error.status}`, error, false)
        return
      }
      this.options.onError?.(error)
      this.scheduleSseReconnect(false)
      this.scheduleWsRecoveryProbe()
    }
  }

  private async enterSseFallback(reason: string): Promise<void> {
    if (this.closed || this.isWssActive()) return
    this.abortInFlightSseDial("superseded_sse_dial")
    if (this.activeSse) {
      this.activeSse.close()
      this.activeSse = null
    }

    const dialController = new AbortController()
    this.sseDialController = dialController
    const onTransportClose = () => dialController.abort(this.closeController.signal.reason)
    if (this.closeController.signal.aborted) {
      dialController.abort(this.closeController.signal.reason)
    } else {
      this.closeController.signal.addEventListener("abort", onTransportClose, { once: true })
    }

    let stream: SseEventStreamHandle
    try {
      if (this.hydrateOnConnect && !this.tail.getState().hydrated) {
        try {
          const page = await this.tail.hydrateTail(this.tailLimit, dialController.signal)
          if (this.closed || this.isWssActive() || dialController.signal.aborted) return
          this.options.onTailHydrated?.(page)
        } catch (hydrateErr) {
          if (this.closed || this.isWssActive() || dialController.signal.aborted) return
          if (hydrateErr instanceof StaleFencingEpochError || hydrateErr instanceof CaptivePortalError) {
            throw hydrateErr
          }
          this.options.onError?.(hydrateErr instanceof Error ? hydrateErr : new Error(String(hydrateErr)))
        }
      }

      const lastSeen = this.tail.getLastSeenSeq()
      stream = await openSseEventStream(this.options, {
        ...(lastSeen > 0 ? { lastEventId: lastSeen } : {}),
        keepaliveTimeoutMs: this.sseKeepaliveTimeoutMs,
        connectTimeoutMs: this.sseConnectTimeoutMs,
        signal: dialController.signal,
        setTimer: this.setTimerFn,
        clearTimer: this.clearTimerFn,
        onKeepalive: (comment) => this.options.onKeepalive?.(comment),
        onFrame: (frame) => {
          if (this.closed || this.activeSse !== stream) return
          if (this.tail.ingestLiveFrame(frame)) {
            this.options.onFrame?.(frame, "sse")
          }
        },
        onTruncated: (trunc) => {
          if (this.closed || this.activeSse !== stream) return
          this.options.onTruncated?.(trunc)
          void this.tail
            .hydrateTail(this.tailLimit, this.closeController.signal)
            .then((page) => {
              if (!this.closed) this.options.onTailHydrated?.(page)
            })
            .catch((err) => {
              if (this.closed) return
              const error = err instanceof Error ? err : new Error(String(err))
              if (error instanceof StaleFencingEpochError) {
                this.failClosed("stale_fencing_epoch", error, true)
                return
              }
              if (error instanceof CaptivePortalError) {
                return
              }
              this.options.onError?.(error)
            })
        },
        onClose: (info) => {
          if (this.closed || this.activeSse !== stream) return
          this.activeSse = null
          if (info.clean || this.isWssActive()) return
          if (info.error) this.options.onError?.(info.error)
          this.scheduleSseReconnect(false)
        }
      })
    } catch (err) {
      if (dialController.signal.aborted) {
        return
      }
      throw err
    } finally {
      this.closeController.signal.removeEventListener("abort", onTransportClose)
      if (this.sseDialController === dialController) {
        this.sseDialController = null
      }
    }

    if (this.closed || this.isWssActive() || dialController.signal.aborted) {
      stream.close()
      return
    }
    if (this.sseReconnectTimer !== null) {
      this.clearTimerFn(this.sseReconnectTimer)
      this.sseReconnectTimer = null
    }
    const wasCaptivePortal = this._mode === "captive_portal"
    this.clearCaptivePortalState()
    this.activeSse = stream
    this.sseReconnectAttempt = 0
    this.setMode("sse_fallback", wasCaptivePortal ? "captive_portal_cleared" : reason)
    if (wasCaptivePortal) {
      this.options.onCaptivePortalCleared?.()
    }
    this.flushPendingOutboxAndCursors()
    this.scheduleWsRecoveryProbe()
  }

  private scheduleSseReconnect(preserveCaptivePortalMode: boolean): void {
    if (this.closed || this.isWssActive() || this.sseReconnectTimer !== null) return
    if (!preserveCaptivePortalMode || this._mode !== "captive_portal") {
      this.setMode("reconnecting", "sse_stream_lost")
    }
    const delayMs = computeBackoffWithJitter(
      this.sseReconnectAttempt,
      this.sseReconnectInitialDelayMs,
      this.sseReconnectMaxDelayMs,
      2,
      this.wsRecoveryJitterRatio,
      this.random
    )
    this.sseReconnectAttempt += 1
    this.sseReconnectTimer = this.setTimerFn(() => {
      this.sseReconnectTimer = null
      if (this.closed || this.isWssActive()) return
      const retryReason = this._mode === "captive_portal" ? "captive_portal_retry" : "sse_reconnect"
      void this.enterSseFallbackOrRecover(retryReason)
    }, delayMs)
  }

  private scheduleWsRecoveryProbe(): void {
    if (this.closed || !this.resilientEnabled) return
    if (this._mode !== "sse_fallback" && this._mode !== "reconnecting" && this._mode !== "captive_portal") return
    if (this.recoveryTimer !== null) return
    const delayMs = computeBackoffWithJitter(
      this.recoveryAttempt,
      this.wsRecoveryInitialDelayMs,
      this.wsRecoveryMaxDelayMs,
      this.wsRecoveryMultiplier,
      this.wsRecoveryJitterRatio,
      this.random
    )
    this.recoveryTimer = this.setTimerFn(() => {
      this.recoveryTimer = null
      void this.runWsRecoveryProbe()
    }, delayMs)
  }

  private runWsRecoveryProbe(): Promise<void> {
    if (this.wsProbePromise) {
      return this.wsProbePromise
    }
    const run = this.runWsRecoveryProbeInternal().finally(() => {
      if (this.wsProbePromise === run) {
        this.wsProbePromise = null
      }
    })
    this.wsProbePromise = run
    return run
  }

  private async runWsRecoveryProbeInternal(): Promise<void> {
    if (this.closed) return
    if (this._mode !== "sse_fallback" && this._mode !== "reconnecting" && this._mode !== "captive_portal") return
    let candidateWs: WebSocketLike | null = null
    try {
      const ws = await this.dialWebSocket((candidate) => {
        candidateWs = candidate
        this.probeWs = candidate
      })
      if (
        this.closed ||
        (this._mode !== "sse_fallback" && this._mode !== "reconnecting" && this._mode !== "captive_portal")
      ) {
        this.safeCloseWs(ws)
        if (this.probeWs === ws) this.probeWs = null
        return
      }
      this.probeWs = null
      const wasCaptivePortal = this._mode === "captive_portal"
      this.clearCaptivePortalState()
      this.recoveryAttempt = 0
      this.sseReconnectAttempt = 0
      this.abortInFlightSseDial("wss_recovery_succeeded")
      const oldSse = this.activeSse
      this.activeSse = null
      if (this.sseReconnectTimer !== null) {
        this.clearTimerFn(this.sseReconnectTimer)
        this.sseReconnectTimer = null
      }
      // Close SSE and sample lastSeq BEFORE attaching WS so early WS frames cannot skip catch-up.
      oldSse?.close()
      const lastSeq = this.tail.getLastSeenSeq()
      const needsInitialHydration = lastSeq === 0 && this.hydrateOnConnect && !this.tail.getState().hydrated
      if (lastSeq > 0 || needsInitialHydration) {
        this.wsCatchUpBuffer = []
      }
      this.attachActiveWs(ws)
      this.setMode("wss", wasCaptivePortal ? "captive_portal_cleared_wss" : "wss_recovery_succeeded")
      if (wasCaptivePortal) {
        this.options.onCaptivePortalCleared?.()
      }
      if (lastSeq > 0) {
        void this.runSwitchoverCatchUp(ws, lastSeq)
      } else if (needsInitialHydration) {
        void this.runInitialHydrationAfterWsOpen(ws)
      }
      this.flushPendingOutboxAndCursors()
    } catch {
      if (this.probeWs === candidateWs) this.probeWs = null
      if (this.closed) return
      if (this._mode !== "sse_fallback" && this._mode !== "reconnecting" && this._mode !== "captive_portal") return
      this.recoveryAttempt += 1
      this.scheduleWsRecoveryProbe()
    }
  }

  private async runInitialHydrationAfterWsOpen(ws: WebSocketLike): Promise<void> {
    try {
      const hydrated = await this.tail.hydrateTail(this.tailLimit, this.closeController.signal)
      if (!this.closed && this.activeWs === ws) {
        this.options.onTailHydrated?.(hydrated)
      }
    } catch (err) {
      if (!this.closed && this.activeWs === ws) {
        const error = err instanceof Error ? err : new Error(String(err))
        if (error instanceof StaleFencingEpochError) {
          this.failClosed("stale_fencing_epoch", error, true)
          return
        }
        if (error instanceof CaptivePortalError) {
          return
        }
        this.options.onError?.(error)
      }
    } finally {
      this.drainWsCatchUpBuffer(ws)
    }
  }

  private drainWsCatchUpBuffer(ws: WebSocketLike): void {
    if (!this.closed && this.activeWs === ws && this.wsCatchUpBuffer !== null) {
      const buffered = this.wsCatchUpBuffer
      this.wsCatchUpBuffer = null
      buffered.sort((a, b) => a.seq - b.seq)
      for (const frame of buffered) {
        if (this.closed || this.activeWs !== ws) break
        if (this.tail.ingestLiveFrame(frame)) {
          this.options.onFrame?.(frame, "wss")
        }
      }
    }
  }

  private async runSwitchoverCatchUp(ws: WebSocketLike, startAfterSeq: number): Promise<void> {
    try {
      let cursor = startAfterSeq
      for (let pageIdx = 0; pageIdx < this.maxCatchUpPages; pageIdx += 1) {
        if (this.closed || this.activeWs !== ws) return
        const page = await this.tail.catchUpAfter(
          cursor,
          this.tailLimit,
          this.closeController.signal,
          (frame) => {
            if (!this.closed && this.activeWs === ws) {
              this.options.onFrame?.(frame, "wss")
            }
          }
        )
        if (this.closed || this.activeWs !== ws) return
        if (page.truncated) {
          const hydrated = await this.tail.hydrateTail(this.tailLimit, this.closeController.signal)
          if (!this.closed && this.activeWs === ws) {
            this.options.onTailHydrated?.(hydrated)
          }
          break
        }
        if (!page.has_more_after || page.next_after_seq === null || page.next_after_seq <= cursor) {
          break
        }
        cursor = page.next_after_seq
      }
    } catch (err) {
      if (!this.closed && this.activeWs === ws) {
        const error = err instanceof Error ? err : new Error(String(err))
        if (error instanceof StaleFencingEpochError) {
          this.failClosed("stale_fencing_epoch", error, true)
          return
        }
        if (error instanceof CaptivePortalError) {
          return
        }
        this.options.onError?.(error)
      }
    } finally {
      this.drainWsCatchUpBuffer(ws)
    }
  }
}

export function createCloudV3HomeTransport(options: CloudV3HomeTransportOptions): CloudV3HomeTransport {
  return new CloudV3HomeTransport(options)
}
