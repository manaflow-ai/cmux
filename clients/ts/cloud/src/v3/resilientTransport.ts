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
  readonly sseReconnectInitialDelayMs?: number
  readonly sseReconnectMaxDelayMs?: number
  readonly outbox?: PromptOutboxOptions
  readonly readCursor?: ReadCursorSyncOptions
  readonly onModeChange?: (mode: TransportMode, reason: string) => void
  readonly onTailHydrated?: (page: HomeTailPage) => void
  readonly onFrame?: (frame: HomeTailFrame, source: "wss" | "sse") => void
  readonly onTruncated?: (event: SseTruncatedEvent) => void
  readonly onKeepalive?: (comment: string) => void
  readonly onFencingEpochStale?: (error: StaleFencingEpochError) => void
  readonly onError?: (error: Error) => void
  readonly random?: () => number
  readonly setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  readonly clearTimer?: (handle: ReturnType<typeof setTimeout>) => void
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
  private readonly sseReconnectInitialDelayMs: number
  private readonly sseReconnectMaxDelayMs: number
  private readonly random: () => number
  private readonly setTimerFn: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  private readonly clearTimerFn: (handle: ReturnType<typeof setTimeout>) => void

  private _mode: TransportMode = "idle"
  private activeWs: WebSocketLike | null = null
  private probeWs: WebSocketLike | null = null
  private activeSse: SseEventStreamHandle | null = null
  private recoveryTimer: ReturnType<typeof setTimeout> | null = null
  private sseReconnectTimer: ReturnType<typeof setTimeout> | null = null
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
    this.sseReconnectInitialDelayMs = options.sseReconnectInitialDelayMs ?? DEFAULT_SSE_RECONNECT_INITIAL_DELAY_MS
    this.sseReconnectMaxDelayMs = options.sseReconnectMaxDelayMs ?? DEFAULT_SSE_RECONNECT_MAX_DELAY_MS
    this.random = options.random ?? (() => Math.random())
    this.setTimerFn = options.setTimer ?? ((fn, ms) => setTimeout(fn, ms))
    this.clearTimerFn = options.clearTimer ?? ((handle) => clearTimeout(handle))

    this.tail = new TailReplayClient(options)
    this.outbox = new PromptOutbox(options, {
      ...options.outbox,
      onStaleFencingEpoch: (err) => {
        options.outbox?.onStaleFencingEpoch?.(err)
        options.onFencingEpochStale?.(err)
      }
    })
    this.readCursor = new ReadCursorSync(options, {
      ...options.readCursor,
      setTimer: options.readCursor?.setTimer ?? this.setTimerFn,
      clearTimer: options.readCursor?.clearTimer ?? this.clearTimerFn,
      onStaleFencingEpoch: (attempted, active, err) => {
        options.readCursor?.onStaleFencingEpoch?.(attempted, active, err)
        if (err) options.onFencingEpochStale?.(err)
      }
    })
  }

  get mode(): TransportMode {
    return this._mode
  }

  get lastSeenSeq(): number {
    return this.tail.getLastSeenSeq()
  }

  /**
   * Connects to the Home transport.
   * - When `resilientEnabled === false` (default): opens plain WebSocket only (zero fallback/hydration).
   * - When `resilientEnabled === true`: hydrates `/tail` first, attempts WSS upgrade, and falls back
   *   automatically to `GET /v1/homes/{vm_id}/events` (SSE) + `POST /rpc` with WSS recovery probes.
   */
  async connect(): Promise<TransportMode> {
    if (this.closed) {
      throw new Error("CloudV3HomeTransport is closed")
    }
    this.setMode("connecting", "connect")

    if (!this.resilientEnabled) {
      const ws = await this.dialWebSocket()
      if (this.closed) {
        this.safeCloseWs(ws)
        return "closed"
      }
      this.attachActiveWs(ws)
      this.setMode("wss", "plain_ws_connected")
      return this._mode
    }

    if (this.hydrateOnConnect) {
      try {
        const page = await this.tail.hydrateTail(this.tailLimit)
        this.options.onTailHydrated?.(page)
      } catch (error) {
        if (error instanceof StaleFencingEpochError) {
          this.options.onFencingEpochStale?.(error)
          throw error
        }
        // Tail hydration failure should not block establishing live transport on transient blips.
        this.options.onError?.(error instanceof Error ? error : new Error(String(error)))
      }
    }

    if (this.closed) return "closed"

    try {
      const ws = await this.dialWebSocket()
      if (this.closed) {
        this.safeCloseWs(ws)
        return "closed"
      }
      this.attachActiveWs(ws)
      this.recoveryAttempt = 0
      this.setMode("wss", "wss_connected")
      void this.outbox.flush().catch((err) => this.options.onError?.(err instanceof Error ? err : new Error(String(err))))
      return this._mode
    } catch (wsError) {
      if (this.closed) return "closed"
      const reason = wsError instanceof Error ? wsError.message : "wss_handshake_failed"
      await this.enterSseFallback(reason)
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

  close(): void {
    if (this.closed) return
    this.closed = true
    this.clearTimers()
    this.readCursor.dispose()
    if (this.activeSse) {
      this.activeSse.close()
      this.activeSse = null
    }
    if (this.probeWs) {
      this.safeCloseWs(this.probeWs)
      this.probeWs = null
    }
    if (this.activeWs) {
      this.safeCloseWs(this.activeWs)
      this.activeWs = null
    }
    this.setMode("closed", "closed_locally")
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

  private safeCloseWs(ws: WebSocketLike): void {
    try {
      if (ws.readyState < WS_CLOSING) {
        ws.close(1000, "closed")
      }
    } catch {
      // Ignore already-closed sockets.
    }
  }

  private dialWebSocket(onSocketCreated?: (ws: WebSocketLike) => void): Promise<WebSocketLike> {
    return new Promise((resolve, reject) => {
      let settled = false
      let ws: WebSocketLike
      try {
        ws = this.createWs(this.wsUrl, this.wsProtocols)
      } catch (error) {
        reject(error instanceof Error ? error : new Error(String(error)))
        return
      }
      onSocketCreated?.(ws)

      const timer = this.setTimerFn(() => {
        if (settled) return
        settled = true
        this.safeCloseWs(ws)
        reject(new Error(`WebSocket handshake timed out after ${this.wsHandshakeTimeoutMs}ms`))
      }, this.wsHandshakeTimeoutMs)

      const finishOk = () => {
        if (settled) return
        settled = true
        this.clearTimerFn(timer)
        resolve(ws)
      }

      const finishErr = (reason: string) => {
        if (settled) return
        settled = true
        this.clearTimerFn(timer)
        this.safeCloseWs(ws)
        reject(new Error(reason))
      }

      if (ws.readyState === WS_OPEN) {
        finishOk()
        return
      }

      ws.addEventListener("open", () => finishOk())
      ws.addEventListener("error", () => finishErr("WebSocket handshake error (possible corporate proxy block)"))
      ws.addEventListener("close", (ev) => finishErr(`WebSocket closed before open (code=${ev.code ?? 0})`))
    })
  }

  private attachActiveWs(ws: WebSocketLike): void {
    if (this.activeWs && this.activeWs !== ws) {
      this.safeCloseWs(this.activeWs)
    }
    this.activeWs = ws
    ws.addEventListener("message", (event) => {
      if (this.closed || this.activeWs !== ws) return
      const frame = parseWsFrame(event.data)
      if (!frame) return
      if (this.tail.ingestLiveFrame(frame)) {
        this.options.onFrame?.(frame, "wss")
      }
    })
    ws.addEventListener("close", (event) => {
      if (this.closed || this.activeWs !== ws) return
      this.activeWs = null
      if (!this.resilientEnabled) {
        this.setMode("closed", `ws_closed_${event.code ?? 0}`)
        return
      }
      void this.enterSseFallback(`wss_disconnected_${event.code ?? 0}`).catch((err) => {
        this.options.onError?.(err instanceof Error ? err : new Error(String(err)))
      })
    })
  }

  private async enterSseFallback(reason: string): Promise<void> {
    if (this.closed) return
    if (this.activeSse) {
      this.activeSse.close()
      this.activeSse = null
    }

    const lastSeen = this.tail.getLastSeenSeq()
    const stream = await openSseEventStream(this.options, {
      ...(lastSeen > 0 ? { lastEventId: lastSeen } : {}),
      keepaliveTimeoutMs: this.sseKeepaliveTimeoutMs,
      setTimer: this.setTimerFn,
      clearTimer: this.clearTimerFn,
      onKeepalive: (comment) => this.options.onKeepalive?.(comment),
      onFrame: (frame) => {
        if (this.closed) return
        if (this.tail.ingestLiveFrame(frame)) {
          this.options.onFrame?.(frame, "sse")
        }
      },
      onTruncated: (trunc) => {
        this.options.onTruncated?.(trunc)
        void this.tail
          .hydrateTail(this.tailLimit)
          .then((page) => this.options.onTailHydrated?.(page))
          .catch((err) => this.options.onError?.(err instanceof Error ? err : new Error(String(err))))
      },
      onClose: (info) => {
        if (this.closed || this.activeSse !== stream) return
        this.activeSse = null
        if (info.clean || this._mode === "wss") return
        if (info.error) this.options.onError?.(info.error)
        this.scheduleSseReconnect()
      }
    })

    if (this.closed) {
      stream.close()
      return
    }
    this.activeSse = stream
    this.sseReconnectAttempt = 0
    this.setMode("sse_fallback", reason)
    void this.outbox.flush().catch((err) => this.options.onError?.(err instanceof Error ? err : new Error(String(err))))
    this.scheduleWsRecoveryProbe()
  }

  private scheduleSseReconnect(): void {
    if (this.closed || this.sseReconnectTimer !== null) return
    this.setMode("reconnecting", "sse_stream_lost")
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
      if (this.closed || this._mode === "wss") return
      void this.enterSseFallback("sse_reconnect").catch((err) => {
        const error = err instanceof Error ? err : new Error(String(err))
        if (error instanceof StaleFencingEpochError) {
          this.options.onFencingEpochStale?.(error)
          this.setMode("closed", "stale_fencing_epoch")
          return
        }
        if (error instanceof CloudV3HttpError && !error.retryable) {
          this.options.onError?.(error)
          this.setMode("closed", `fatal_sse_${error.status}`)
          return
        }
        this.options.onError?.(error)
        this.scheduleSseReconnect()
      })
    }, delayMs)
  }

  private scheduleWsRecoveryProbe(): void {
    if (this.closed || !this.resilientEnabled || this._mode !== "sse_fallback") return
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

  private async runWsRecoveryProbe(): Promise<void> {
    if (this.closed || this._mode !== "sse_fallback") return
    try {
      const ws = await this.dialWebSocket((candidate) => {
        this.probeWs = candidate
      })
      if (this.closed || this._mode !== "sse_fallback") {
        this.safeCloseWs(ws)
        if (this.probeWs === ws) this.probeWs = null
        return
      }
      this.probeWs = null
      this.recoveryAttempt = 0
      const oldSse = this.activeSse
      this.activeSse = null
      if (this.sseReconnectTimer !== null) {
        this.clearTimerFn(this.sseReconnectTimer)
        this.sseReconnectTimer = null
      }
      this.attachActiveWs(ws)
      this.setMode("wss", "wss_recovery_succeeded")
      oldSse?.close()
      const lastSeq = this.tail.getLastSeenSeq()
      if (lastSeq > 0) {
        void this.tail
          .fetchTail({ afterSeq: lastSeq, limit: this.tailLimit })
          .then((page) => {
            if (this.closed) return
            if (page.truncated) {
              return this.tail.hydrateTail(this.tailLimit).then((hydrated) => {
                this.options.onTailHydrated?.(hydrated)
              })
            }
            for (const frame of page.frames) {
              if (this.tail.ingestLiveFrame(frame)) {
                this.options.onFrame?.(frame, "wss")
              }
            }
            return undefined
          })
          .catch((err) => this.options.onError?.(err instanceof Error ? err : new Error(String(err))))
      }
      void this.outbox.flush().catch((err) => this.options.onError?.(err instanceof Error ? err : new Error(String(err))))
    } catch {
      this.probeWs = null
      if (this.closed || this._mode !== "sse_fallback") return
      this.recoveryAttempt += 1
      this.scheduleWsRecoveryProbe()
    }
  }
}

export function createCloudV3HomeTransport(options: CloudV3HomeTransportOptions): CloudV3HomeTransport {
  return new CloudV3HomeTransport(options)
}
