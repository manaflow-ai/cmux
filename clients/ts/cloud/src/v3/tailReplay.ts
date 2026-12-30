/**
 * Slow-Wi-Fi Tail-First Session Replay (`GET /v1/homes/{vm_id}/tail`) — `cmux-platform#6021`.
 *
 * Hydrates the latest `N` frames immediately on cold open / reconnect so the active turn renders
 * in <200ms on slow networks, then supports lazy backward pagination (`before_seq`) on scroll-up,
 * forward delta catch-up (`after_seq`), and seq-based deduplication against live WSS/SSE frames.
 */

import {
  assertNonNegativeSafeInt,
  assertValidV3Id,
  buildV3Headers,
  CloudV3HttpError,
  DEFAULT_TAIL_LIMIT,
  extractErrorCode,
  isFencingEpochErrorBody,
  isRetryableHttpStatus,
  MAX_TAIL_LIMIT,
  normalizeBaseUrl,
  StaleFencingEpochError,
  type CloudV3AuthContext,
  type HomeTailFrame,
  type HomeTailPage
} from "./types.ts"

export interface TailFetchOptions {
  readonly limit?: number
  readonly beforeSeq?: number
  readonly afterSeq?: number
  readonly signal?: AbortSignal
}

export interface TailHydrationState {
  readonly frames: readonly HomeTailFrame[]
  readonly oldestSeq: number
  readonly newestSeq: number
  readonly nextBeforeSeq: number | null
  readonly nextAfterSeq: number | null
  readonly hasMoreBefore: boolean
  readonly hasMoreAfter: boolean
  readonly truncated: boolean
  readonly bufferBytes: number
  readonly hydrated: boolean
}

function validateTailLimit(limit: number | undefined): number {
  const effective = limit ?? DEFAULT_TAIL_LIMIT
  if (!Number.isSafeInteger(effective) || effective < 1 || effective > MAX_TAIL_LIMIT) {
    throw new RangeError(`invalid tail limit: expected integer in 1..=${MAX_TAIL_LIMIT}`)
  }
  return effective
}

function isValidTailFrame(value: unknown): value is HomeTailFrame {
  if (!value || typeof value !== "object") return false
  const rec = value as Record<string, unknown>
  return (
    typeof rec.seq === "number" &&
    Number.isSafeInteger(rec.seq) &&
    rec.seq >= 0 &&
    typeof rec.ts_unix_ms === "number" &&
    typeof rec.event === "string" &&
    "payload" in rec
  )
}

function parseTailPage(body: unknown, expectedVmId: string): HomeTailPage {
  if (!body || typeof body !== "object") {
    throw new CloudV3HttpError(502, "invalid_tail_response", body, true)
  }
  const rec = body as Record<string, unknown>
  if (rec.ok !== true || !Array.isArray(rec.frames) || !rec.frames.every(isValidTailFrame)) {
    throw new CloudV3HttpError(502, "invalid_tail_response", body, true)
  }
  return {
    ok: true,
    vm_id: typeof rec.vm_id === "string" ? rec.vm_id : expectedVmId,
    frames: rec.frames,
    oldest_seq: typeof rec.oldest_seq === "number" ? rec.oldest_seq : 0,
    newest_seq: typeof rec.newest_seq === "number" ? rec.newest_seq : 0,
    next_after_seq: typeof rec.next_after_seq === "number" ? rec.next_after_seq : null,
    next_before_seq: typeof rec.next_before_seq === "number" ? rec.next_before_seq : null,
    has_more_before: Boolean(rec.has_more_before),
    has_more_after: Boolean(rec.has_more_after),
    truncated: Boolean(rec.truncated),
    buffer_bytes: typeof rec.buffer_bytes === "number" ? rec.buffer_bytes : 0
  }
}

export class TailReplayClient {
  private readonly baseUrl: string
  private readonly doFetch: typeof fetch
  private readonly framesBySeq = new Map<number, HomeTailFrame>()
  private sortedFrames: Array<HomeTailFrame> = []
  private oldestSeq = 0
  private newestSeq = 0
  private nextBeforeSeq: number | null = null
  private nextAfterSeq: number | null = null
  private hasMoreBefore = false
  private hasMoreAfter = false
  private truncated = false
  private bufferBytes = 0
  private hydrated = false
  private inFlightOlder: Promise<HomeTailPage | null> | null = null

  constructor(private readonly ctx: CloudV3AuthContext) {
    assertValidV3Id(ctx.vmId, "vmId")
    assertValidV3Id(ctx.tenantId, "tenantId")
    this.baseUrl = normalizeBaseUrl(ctx.baseUrl)
    this.doFetch = ctx.fetch ?? fetch
  }

  /** Stateless low-level fetch against `GET /v1/homes/{vm_id}/tail`. */
  async fetchTail(options: TailFetchOptions = {}): Promise<HomeTailPage> {
    const limit = validateTailLimit(options.limit)
    if (options.beforeSeq !== undefined && options.afterSeq !== undefined) {
      throw new RangeError("beforeSeq and afterSeq cannot both be set on a single tail query")
    }
    const query = new URLSearchParams({ limit: String(limit) })
    if (options.beforeSeq !== undefined) {
      assertNonNegativeSafeInt(options.beforeSeq, "beforeSeq")
      query.set("before_seq", String(options.beforeSeq))
    }
    if (options.afterSeq !== undefined) {
      assertNonNegativeSafeInt(options.afterSeq, "afterSeq")
      query.set("after_seq", String(options.afterSeq))
    }

    const epoch = this.ctx.fencingEpoch()
    const headers = await buildV3Headers(this.ctx, {
      fencingEpochOverride: epoch,
      extra: { accept: "application/json" }
    })
    const url = `${this.baseUrl}/v1/homes/${encodeURIComponent(this.ctx.vmId)}/tail?${query.toString()}`
    const res = await this.doFetch(url, { method: "GET", headers, signal: options.signal })
    const body: unknown = await res.json().catch(() => undefined)
    if (!res.ok) {
      if (res.status === 409 || isFencingEpochErrorBody(body)) {
        throw new StaleFencingEpochError(epoch, body)
      }
      throw new CloudV3HttpError(
        res.status,
        extractErrorCode(body, res.statusText || "tail_request_failed"),
        body,
        isRetryableHttpStatus(res.status)
      )
    }
    return parseTailPage(body, this.ctx.vmId)
  }

  /**
   * Tail-first cold open / reconnect hydration (`GET /v1/homes/{vm_id}/tail?limit=N`).
   * Replaces buffered history on full re-hydration (e.g. after truncation) and records pagination cursors.
   */
  async hydrateTail(limit: number = DEFAULT_TAIL_LIMIT, signal?: AbortSignal): Promise<HomeTailPage> {
    const page = await this.fetchTail({ limit, signal })
    this.framesBySeq.clear()
    this.mergeFrames(page.frames)
    this.oldestSeq = page.oldest_seq
    this.newestSeq = Math.max(page.newest_seq, this.highestBufferedSeq())
    this.nextBeforeSeq = page.next_before_seq
    this.nextAfterSeq = page.next_after_seq
    this.hasMoreBefore = page.has_more_before
    this.hasMoreAfter = page.has_more_after
    this.truncated = page.truncated
    this.bufferBytes = page.buffer_bytes
    this.hydrated = true
    return page
  }

  /**
   * Lazy backward pagination (`before_seq`) when the user scrolls up.
   * Deduplicates concurrent scroll-up calls and returns `null` when no older frames remain.
   */
  loadOlder(limit: number = DEFAULT_TAIL_LIMIT, signal?: AbortSignal): Promise<HomeTailPage | null> {
    if (!this.hasMoreBefore || this.nextBeforeSeq === null) {
      return Promise.resolve(null)
    }
    if (this.inFlightOlder) {
      return this.inFlightOlder
    }
    const cursor = this.nextBeforeSeq
    const promise = this.fetchTail({ limit, beforeSeq: cursor, signal })
      .then((page) => {
        this.mergeFrames(page.frames)
        this.oldestSeq = page.oldest_seq
        this.newestSeq = Math.max(this.newestSeq, page.newest_seq)
        this.nextBeforeSeq = page.next_before_seq
        this.hasMoreBefore = page.has_more_before
        this.bufferBytes = page.buffer_bytes
        if (page.truncated) this.truncated = true
        return page
      })
      .finally(() => {
        this.inFlightOlder = null
      })
    this.inFlightOlder = promise
    return promise
  }

  /** Forward delta catch-up (`after_seq`), merging unseen frames without duplicates. */
  async catchUpAfter(
    afterSeq: number = this.newestSeq,
    limit: number = DEFAULT_TAIL_LIMIT,
    signal?: AbortSignal
  ): Promise<HomeTailPage> {
    const page = await this.fetchTail({ limit, afterSeq, signal })
    this.mergeFrames(page.frames)
    this.oldestSeq = page.oldest_seq
    this.newestSeq = Math.max(this.newestSeq, page.newest_seq, this.highestBufferedSeq())
    this.nextAfterSeq = page.next_after_seq
    this.hasMoreAfter = page.has_more_after
    this.bufferBytes = page.buffer_bytes
    if (page.truncated) this.truncated = true
    return page
  }

  /**
   * Ingests a live WSS or SSE frame in sequence order.
   * Returns `true` if the frame was newly inserted, or `false` if already seen (deduplicated).
   */
  ingestLiveFrame(frame: HomeTailFrame): boolean {
    if (this.framesBySeq.has(frame.seq)) return false
    this.framesBySeq.set(frame.seq, frame)
    if (this.sortedFrames.length === 0 || frame.seq > this.sortedFrames[this.sortedFrames.length - 1]!.seq) {
      this.sortedFrames.push(frame)
    } else {
      this.rebuildSortedFrames()
    }
    if (frame.seq > this.newestSeq) {
      this.newestSeq = frame.seq
      this.nextAfterSeq = frame.seq
    }
    if (this.oldestSeq === 0 || frame.seq < this.oldestSeq) {
      this.oldestSeq = frame.seq
    }
    return true
  }

  getState(): TailHydrationState {
    return {
      frames: this.sortedFrames.slice(),
      oldestSeq: this.oldestSeq,
      newestSeq: this.newestSeq,
      nextBeforeSeq: this.nextBeforeSeq,
      nextAfterSeq: this.nextAfterSeq,
      hasMoreBefore: this.hasMoreBefore,
      hasMoreAfter: this.hasMoreAfter,
      truncated: this.truncated,
      bufferBytes: this.bufferBytes,
      hydrated: this.hydrated
    }
  }

  getLastSeenSeq(): number {
    return this.newestSeq
  }

  reset(): void {
    this.framesBySeq.clear()
    this.sortedFrames = []
    this.oldestSeq = 0
    this.newestSeq = 0
    this.nextBeforeSeq = null
    this.nextAfterSeq = null
    this.hasMoreBefore = false
    this.hasMoreAfter = false
    this.truncated = false
    this.bufferBytes = 0
    this.hydrated = false
  }

  private mergeFrames(frames: readonly HomeTailFrame[]): void {
    let added = false
    for (const frame of frames) {
      if (!this.framesBySeq.has(frame.seq)) {
        this.framesBySeq.set(frame.seq, frame)
        added = true
      }
    }
    if (added) {
      this.rebuildSortedFrames()
    }
  }

  private rebuildSortedFrames(): void {
    this.sortedFrames = Array.from(this.framesBySeq.values()).sort((a, b) => a.seq - b.seq)
  }

  private highestBufferedSeq(): number {
    return this.sortedFrames.length > 0 ? this.sortedFrames[this.sortedFrames.length - 1]!.seq : 0
  }
}
