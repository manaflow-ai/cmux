/**
 * Corporate-Proxy SSE Event Stream Client (`GET /v1/homes/{vm_id}/events`) — `cmux-platform#6037`.
 *
 * Uses `fetch()` + `ReadableStream` (not browser `EventSource`) so `Authorization: Bearer`,
 * `X-Cmux-Tenant-Id`, `X-Cmux-Fencing-Epoch`, and `Last-Event-ID` travel strictly in headers,
 * never in URL query strings. Handles arbitrary TCP chunk splits, `event: frame`,
 * `event: truncated`, `: keepalive` heartbeats, and liveness timeouts cleanly.
 */

import {
  assertNonNegativeSafeInt,
  assertValidV3Id,
  buildV3Headers,
  CloudV3HttpError,
  extractErrorCode,
  isFencingEpochErrorBody,
  isRetryableHttpStatus,
  normalizeBaseUrl,
  StaleFencingEpochError,
  type CloudV3AuthContext,
  type HomeTailFrame,
  type SseTruncatedEvent
} from "./types.ts"

export const DEFAULT_SSE_KEEPALIVE_TIMEOUT_MS = 45_000

export interface SseRawEvent {
  readonly id?: string
  readonly event: string
  readonly data: string
  readonly retryMs?: number
}

export interface SseParserHandlers {
  readonly onEvent: (event: SseRawEvent) => void
  readonly onComment?: (comment: string) => void
}

/** Incremental RFC 8895 Server-Sent Events parser resilient to arbitrary chunk boundaries. */
export class SseStreamParser {
  private buffer = ""
  private eventType = ""
  private dataLines: Array<string> = []
  private eventId: string | undefined
  private hasEventId = false
  private retryMs: number | undefined

  constructor(private readonly handlers: SseParserHandlers) {}

  feed(chunk: string): void {
    if (chunk.length === 0) return
    this.buffer += chunk
    let start = 0
    while (start < this.buffer.length) {
      const lf = this.buffer.indexOf("\n", start)
      const cr = this.buffer.indexOf("\r", start)
      let nl = -1
      let step = 1
      if (cr !== -1 && (lf === -1 || cr < lf)) {
        if (cr === this.buffer.length - 1) {
          // Wait for next chunk in case `\r\n` is split across chunk boundary.
          break
        }
        nl = cr
        step = this.buffer.charCodeAt(cr + 1) === 10 ? 2 : 1
      } else if (lf !== -1) {
        nl = lf
        step = 1
      } else {
        break
      }
      const line = this.buffer.slice(start, nl)
      this.processLine(line)
      start = nl + step
    }
    if (start > 0) {
      this.buffer = this.buffer.slice(start)
    }
  }

  flush(): void {
    if (this.buffer.length > 0) {
      const line = this.buffer.endsWith("\r") ? this.buffer.slice(0, -1) : this.buffer
      this.buffer = ""
      this.processLine(line)
    }
    this.dispatchIfPending()
  }

  private processLine(line: string): void {
    if (line.length === 0) {
      this.dispatchIfPending()
      return
    }
    if (line.charCodeAt(0) === 58) {
      // Comment line (e.g. `: keepalive`)
      const comment = line.startsWith(": ") ? line.slice(2) : line.slice(1)
      this.handlers.onComment?.(comment)
      return
    }
    const colon = line.indexOf(":")
    const field = colon === -1 ? line : line.slice(0, colon)
    let value = colon === -1 ? "" : line.slice(colon + 1)
    if (value.startsWith(" ")) value = value.slice(1)

    switch (field) {
      case "event":
        this.eventType = value
        break
      case "data":
        this.dataLines.push(value)
        break
      case "id":
        if (!value.includes("\0")) {
          this.eventId = value
          this.hasEventId = true
        }
        break
      case "retry": {
        if (/^[0-9]+$/.test(value)) {
          this.retryMs = Number(value)
        }
        break
      }
      default:
        break
    }
  }

  private dispatchIfPending(): void {
    if (this.dataLines.length === 0 && this.eventType.length === 0 && !this.hasEventId) {
      return
    }
    const data = this.dataLines.join("\n")
    const event = this.eventType.length > 0 ? this.eventType : "message"
    const id = this.eventId
    const retryMs = this.retryMs
    this.eventType = ""
    this.dataLines = []
    this.hasEventId = false
    this.retryMs = undefined
    if (data.length === 0 && event === "message" && id === undefined) {
      return
    }
    this.handlers.onEvent({
      ...(id !== undefined ? { id } : {}),
      event,
      data,
      ...(retryMs !== undefined ? { retryMs } : {})
    })
  }
}

export interface SseConnectOptions {
  /** Resume cursor sent via `Last-Event-ID` header (gapless resume after `seq`). */
  readonly lastEventId?: number
  /** Liveness timeout reset on every frame or `: keepalive` comment (0 disables watchdog). */
  readonly keepaliveTimeoutMs?: number
  readonly onOpen?: () => void
  readonly onFrame: (frame: HomeTailFrame) => void
  readonly onTruncated?: (event: SseTruncatedEvent) => void
  readonly onKeepalive?: (comment: string) => void
  readonly onClose?: (info: { readonly clean: boolean; readonly error?: Error; readonly lastEventId?: number }) => void
  readonly setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  readonly clearTimer?: (handle: ReturnType<typeof setTimeout>) => void
}

export class SseStreamTimeoutError extends Error {
  readonly retryable = true
  constructor(timeoutMs: number) {
    super(`SSE stream keepalive watchdog timed out after ${timeoutMs}ms`)
    this.name = "SseStreamTimeoutError"
  }
}

function parseFrameJson(raw: SseRawEvent): HomeTailFrame | null {
  try {
    const parsed: unknown = JSON.parse(raw.data)
    if (!parsed || typeof parsed !== "object") return null
    const rec = parsed as Record<string, unknown>
    const seqFromBody = typeof rec.seq === "number" ? rec.seq : undefined
    const seqFromId = raw.id !== undefined && /^[0-9]+$/.test(raw.id) ? Number(raw.id) : undefined
    const seq = seqFromBody ?? seqFromId
    if (seq === undefined || !Number.isSafeInteger(seq) || seq < 0) return null
    return {
      seq,
      ts_unix_ms: typeof rec.ts_unix_ms === "number" ? rec.ts_unix_ms : Date.now(),
      event: typeof rec.event === "string" ? rec.event : raw.event,
      payload: "payload" in rec ? rec.payload : parsed
    }
  } catch {
    return null
  }
}

function parseTruncatedJson(raw: SseRawEvent, fallbackVmId: string): SseTruncatedEvent | null {
  try {
    const parsed: unknown = JSON.parse(raw.data)
    if (!parsed || typeof parsed !== "object") return null
    const rec = parsed as Record<string, unknown>
    return {
      vm_id: typeof rec.vm_id === "string" ? rec.vm_id : fallbackVmId,
      requested_after_seq: typeof rec.requested_after_seq === "number" ? rec.requested_after_seq : 0,
      oldest_seq: typeof rec.oldest_seq === "number" ? rec.oldest_seq : 0,
      newest_seq: typeof rec.newest_seq === "number" ? rec.newest_seq : 0
    }
  } catch {
    return null
  }
}

export interface SseEventStreamHandle {
  readonly closed: boolean
  readonly lastEventId: number | undefined
  close(): void
}

/**
 * Opens an authenticated `GET /v1/homes/{vm_id}/events` SSE stream and resolves once HTTP `200 OK`
 * `text/event-stream` headers are verified; background frame streaming continues until `close()`
 * or disconnect (reported via `onClose`).
 */
export async function openSseEventStream(
  ctx: CloudV3AuthContext,
  options: SseConnectOptions
): Promise<SseEventStreamHandle> {
  assertValidV3Id(ctx.vmId, "vmId")
  assertValidV3Id(ctx.tenantId, "tenantId")
  if (options.lastEventId !== undefined) {
    assertNonNegativeSafeInt(options.lastEventId, "lastEventId")
  }

  const baseUrl = normalizeBaseUrl(ctx.baseUrl)
  const doFetch = ctx.fetch ?? fetch
  const epoch = ctx.fencingEpoch()
  const extra: Record<string, string> = {
    accept: "text/event-stream",
    "cache-control": "no-cache"
  }
  if (options.lastEventId !== undefined) {
    extra["last-event-id"] = String(options.lastEventId)
  }

  const headers = await buildV3Headers(ctx, { fencingEpochOverride: epoch, extra })
  const controller = new AbortController()
  const url = `${baseUrl}/v1/homes/${encodeURIComponent(ctx.vmId)}/events`

  const res = await doFetch(url, {
    method: "GET",
    headers,
    signal: controller.signal
  })

  if (!res.ok) {
    const body: unknown = await res.json().catch(() => undefined)
    if (res.status === 409 || isFencingEpochErrorBody(body)) {
      throw new StaleFencingEpochError(epoch, body)
    }
    throw new CloudV3HttpError(
      res.status,
      extractErrorCode(body, res.statusText || "sse_open_failed"),
      body,
      isRetryableHttpStatus(res.status)
    )
  }

  const contentType = res.headers.get("content-type") ?? ""
  if (contentType.length > 0 && !contentType.toLowerCase().includes("text/event-stream")) {
    controller.abort()
    throw new CloudV3HttpError(502, "unexpected_sse_content_type", { contentType }, true)
  }

  let closed = false
  let lastEventId = options.lastEventId
  let watchdog: ReturnType<typeof setTimeout> | null = null
  let activeReader: ReadableStreamDefaultReader<Uint8Array> | null = null
  const keepaliveTimeoutMs = options.keepaliveTimeoutMs ?? DEFAULT_SSE_KEEPALIVE_TIMEOUT_MS
  const setTimerFn = options.setTimer ?? ((fn, ms) => setTimeout(fn, ms))
  const clearTimerFn = options.clearTimer ?? ((handle) => clearTimeout(handle))
  let timedOutError: SseStreamTimeoutError | undefined

  const clearWatchdog = () => {
    if (watchdog !== null) {
      clearTimerFn(watchdog)
      watchdog = null
    }
  }

  const resetWatchdog = () => {
    clearWatchdog()
    if (closed || keepaliveTimeoutMs <= 0) return
    watchdog = setTimerFn(() => {
      if (closed) return
      timedOutError = new SseStreamTimeoutError(keepaliveTimeoutMs)
      controller.abort(timedOutError)
      void activeReader?.cancel(timedOutError).catch(() => undefined)
    }, keepaliveTimeoutMs)
  }

  const parser = new SseStreamParser({
    onComment: (comment) => {
      resetWatchdog()
      options.onKeepalive?.(comment)
    },
    onEvent: (raw) => {
      resetWatchdog()
      if (raw.event === "truncated") {
        const trunc = parseTruncatedJson(raw, ctx.vmId)
        if (trunc) {
          options.onTruncated?.(trunc)
        }
        return
      }
      const frame = parseFrameJson(raw)
      if (frame) {
        lastEventId = Math.max(lastEventId ?? 0, frame.seq)
        options.onFrame(frame)
      }
    }
  })

  const close = () => {
    if (closed) return
    closed = true
    clearWatchdog()
    controller.abort()
    void activeReader?.cancel().catch(() => undefined)
  }

  options.onOpen?.()
  resetWatchdog()

  const body = res.body
  if (!body) {
    clearWatchdog()
    closed = true
    queueMicrotask(() => options.onClose?.({ clean: false, error: new Error("empty SSE response body"), lastEventId }))
    return {
      get closed() {
        return closed
      },
      get lastEventId() {
        return lastEventId
      },
      close
    }
  }

  const reader = body.getReader()
  activeReader = reader
  const decoder = new TextDecoder()

  void (async () => {
    let closeErr: Error | undefined
    try {
      while (!closed && !timedOutError) {
        const { done, value } = await reader.read()
        if (done) break
        if (value) {
          parser.feed(decoder.decode(value, { stream: true }))
        }
      }
      if (!timedOutError) {
        parser.feed(decoder.decode())
        parser.flush()
      }
    } catch (error) {
      if (timedOutError) {
        closeErr = timedOutError
      } else if (!closed) {
        closeErr = error instanceof Error ? error : new Error(String(error))
      }
    } finally {
      if (timedOutError && !closeErr) {
        closeErr = timedOutError
      }
      clearWatchdog()
      const wasLocallyClosed = closed && !timedOutError
      closed = true
      activeReader = null
      await reader.cancel().catch(() => undefined)
      options.onClose?.({
        clean: wasLocallyClosed,
        ...(closeErr ? { error: closeErr } : {}),
        ...(lastEventId !== undefined ? { lastEventId } : {})
      })
    }
  })()

  return {
    get closed() {
      return closed
    },
    get lastEventId() {
      return lastEventId
    },
    close
  }
}
