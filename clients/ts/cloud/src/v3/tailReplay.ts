/**
 * Slow-Wi-Fi Tail-First Session Replay (`GET /v1/homes/{vm_id}/tail`) — `cmux-platform#6021`.
 *
 * Hydrates the latest `N` frames immediately on cold open / reconnect so the active turn renders
 * in <200ms on slow networks, then supports lazy backward pagination (`before_seq`) on scroll-up,
 * forward delta catch-up (`after_seq`), and seq-based deduplication against live WSS/SSE frames.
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

export interface TailReplayClientOptions {
  /** Called when a `/tail` response is intercepted by a captive portal or corporate proxy wall. */
  readonly onCaptivePortal?: (info: CaptivePortalInfo) => void
}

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
  readonly lastDeliveredSeq: number
  readonly serverNewestSeq: number
  readonly nextBeforeSeq: number | null
  readonly nextAfterSeq: number | null
  readonly hasMoreBefore: boolean
  readonly hasMoreAfter: boolean
  readonly truncated: boolean
  readonly bufferBytes: number
  readonly hydrated: boolean
}

function isNonNegativeSafeInt(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0
}

function parseNonNegativeIntField(value: unknown, body: unknown): number {
  if (value === undefined) return 0
  if (!isNonNegativeSafeInt(value)) {
    throw new CloudV3HttpError(502, "invalid_tail_response", body, true)
  }
  return value
}

function parseNullableNonNegativeIntField(value: unknown, body: unknown): number | null {
  if (value === undefined || value === null) return null
  if (!isNonNegativeSafeInt(value)) {
    throw new CloudV3HttpError(502, "invalid_tail_response", body, true)
  }
  return value
}

function maxFrameSeq(frames: readonly HomeTailFrame[]): number {
  let max = 0
  for (const frame of frames) {
    if (frame.seq > max) max = frame.seq
  }
  return max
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
    isNonNegativeSafeInt(rec.seq) &&
    typeof rec.ts_unix_ms === "number" &&
    Number.isFinite(rec.ts_unix_ms) &&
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
    oldest_seq: parseNonNegativeIntField(rec.oldest_seq, body),
    newest_seq: parseNonNegativeIntField(rec.newest_seq, body),
    next_after_seq: parseNullableNonNegativeIntField(rec.next_after_seq, body),
    next_before_seq: parseNullableNonNegativeIntField(rec.next_before_seq, body),
    has_more_before: Boolean(rec.has_more_before),
    has_more_after: Boolean(rec.has_more_after),
    truncated: Boolean(rec.truncated),
    buffer_bytes: parseNonNegativeIntField(rec.buffer_bytes, body)
  }
}

export class TailReplayClient {
  private readonly baseUrl: string
  private readonly doFetch: typeof fetch
  private readonly framesBySeq = new Map<number, HomeTailFrame>()
  private sortedFrames: Array<HomeTailFrame> = []
  private oldestSeq = 0
  private lastDeliveredSeq = 0
  private serverNewestSeq = 0
  private nextBeforeSeq: number | null = null
  private nextAfterSeq: number | null = null
  private hasMoreBefore = false
  private hasMoreAfter = false
  private truncated = false
  private bufferBytes = 0
  private hydrated = false
  private generation = 0
  private resetCount = 0
  private inFlightOlder: Promise<HomeTailPage | null> | null = null
  private readonly activeHydrateBuffers = new Set<Array<HomeTailFrame>>()

  constructor(
    private readonly ctx: CloudV3AuthContext,
    private readonly options: TailReplayClientOptions = {}
  ) {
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
    const res = await this.doFetch(url, { method: "GET", headers, redirect: "manual", signal: options.signal })
    let body: unknown
    try {
      body = await readJsonResponseOrThrowCaptivePortal(res, { requestUrl: url, endpoint: "tail" })
    } catch (error) {
      if (error instanceof CaptivePortalError) {
        this.options.onCaptivePortal?.(error.info)
      }
      throw error
    }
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
   * Replaces buffered history on full re-hydration (e.g. after truncation), preserves any live
   * frames with `seq > page.newest_seq` that arrived while hydration was in flight, and invalidates
   * stale in-flight `loadOlder()` requests via a monotonic generation counter.
   */
  async hydrateTail(limit: number = DEFAULT_TAIL_LIMIT, signal?: AbortSignal): Promise<HomeTailPage> {
    const startResetCount = this.resetCount
    const arrivedDuringHydrate: Array<HomeTailFrame> = []
    this.activeHydrateBuffers.add(arrivedDuringHydrate)
    let page: HomeTailPage
    try {
      page = await this.fetchTail({ limit, signal })
    } finally {
      this.activeHydrateBuffers.delete(arrivedDuringHydrate)
    }

    if (this.resetCount !== startResetCount) {
      return page
    }

    this.generation += 1
    this.inFlightOlder = null
    this.framesBySeq.clear()
    for (const frame of page.frames) {
      this.framesBySeq.set(frame.seq, frame)
    }

    let maxPreservedSeq = 0
    for (const liveFrame of arrivedDuringHydrate) {
      if (liveFrame.seq > page.newest_seq && !this.framesBySeq.has(liveFrame.seq)) {
        this.framesBySeq.set(liveFrame.seq, liveFrame)
        if (liveFrame.seq > maxPreservedSeq) {
          maxPreservedSeq = liveFrame.seq
        }
      }
    }

    // Always rebuild sortedFrames after clearing framesBySeq (including empty pages).
    this.rebuildSortedFrames()

    const maxPageSeq = maxFrameSeq(page.frames)
    this.oldestSeq = page.oldest_seq
    this.lastDeliveredSeq = Math.max(this.lastDeliveredSeq, maxPageSeq, maxPreservedSeq)
    this.serverNewestSeq = Math.max(page.newest_seq, this.lastDeliveredSeq)
    this.nextBeforeSeq = page.next_before_seq
    this.nextAfterSeq =
      maxPreservedSeq > (page.next_after_seq ?? 0) ? maxPreservedSeq : page.next_after_seq
    this.hasMoreBefore = page.has_more_before
    this.hasMoreAfter = page.has_more_after
    this.truncated = page.truncated
    this.bufferBytes = page.buffer_bytes
    this.hydrated = true
    return page
  }

  /**
   * Lazy backward pagination (`before_seq`) when the user scrolls up.
   * Deduplicates concurrent scroll-up calls, ignores stale responses across `reset()` /
   * `hydrateTail()` generations, and returns `null` when no older frames remain.
   */
  loadOlder(limit: number = DEFAULT_TAIL_LIMIT, signal?: AbortSignal): Promise<HomeTailPage | null> {
    if (!this.hasMoreBefore || this.nextBeforeSeq === null) {
      return Promise.resolve(null)
    }
    if (this.inFlightOlder) {
      return this.inFlightOlder
    }
    const cursor = this.nextBeforeSeq
    const expectedGeneration = this.generation
    const promise = this.fetchTail({ limit, beforeSeq: cursor, signal })
      .then((page) => {
        if (this.generation !== expectedGeneration) {
          return null
        }
        this.mergeFrames(page.frames)
        this.oldestSeq = page.oldest_seq
        const maxPageSeq = maxFrameSeq(page.frames)
        if (maxPageSeq > this.lastDeliveredSeq) {
          this.lastDeliveredSeq = maxPageSeq
        }
        this.serverNewestSeq = Math.max(this.serverNewestSeq, page.newest_seq, this.lastDeliveredSeq)
        this.nextBeforeSeq = page.next_before_seq
        this.hasMoreBefore = page.has_more_before
        this.bufferBytes = page.buffer_bytes
        if (page.truncated) this.truncated = true
        return page
      })
      .finally(() => {
        if (this.inFlightOlder === promise) {
          this.inFlightOlder = null
        }
      })
    this.inFlightOlder = promise
    return promise
  }

  /** Forward delta catch-up (`after_seq`), merging unseen frames without duplicates. */
  async catchUpAfter(
    afterSeq: number = this.lastDeliveredSeq,
    limit: number = DEFAULT_TAIL_LIMIT,
    signal?: AbortSignal,
    onNewFrame?: (frame: HomeTailFrame) => void
  ): Promise<HomeTailPage> {
    const startResetCount = this.resetCount
    const page = await this.fetchTail({ limit, afterSeq, signal })
    if (this.resetCount !== startResetCount) {
      return page
    }
    const newlyAdded = this.mergeFrames(page.frames)
    this.oldestSeq = page.oldest_seq
    const maxPageSeq = maxFrameSeq(page.frames)
    if (maxPageSeq > this.lastDeliveredSeq) {
      this.lastDeliveredSeq = maxPageSeq
    }
    this.serverNewestSeq = Math.max(this.serverNewestSeq, page.newest_seq, this.lastDeliveredSeq)
    this.nextAfterSeq = page.next_after_seq
    this.hasMoreAfter = page.has_more_after
    this.bufferBytes = page.buffer_bytes
    if (page.truncated) this.truncated = true
    if (onNewFrame && !page.truncated) {
      for (const frame of newlyAdded) {
        onNewFrame(frame)
      }
    }
    return page
  }

  /**
   * Ingests a live WSS or SSE frame in sequence order.
   * Returns `true` if the frame was newly inserted, or `false` if already seen (deduplicated).
   */
  ingestLiveFrame(frame: HomeTailFrame): boolean {
    for (const buf of this.activeHydrateBuffers) {
      buf.push(frame)
    }
    if (this.framesBySeq.has(frame.seq)) return false
    this.framesBySeq.set(frame.seq, frame)
    if (this.sortedFrames.length === 0 || frame.seq > this.sortedFrames[this.sortedFrames.length - 1]!.seq) {
      this.sortedFrames.push(frame)
    } else {
      this.rebuildSortedFrames()
    }
    if (frame.seq > this.lastDeliveredSeq) {
      this.lastDeliveredSeq = frame.seq
      this.nextAfterSeq = frame.seq
    }
    if (frame.seq > this.serverNewestSeq) {
      this.serverNewestSeq = frame.seq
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
      newestSeq: this.lastDeliveredSeq,
      lastDeliveredSeq: this.lastDeliveredSeq,
      serverNewestSeq: this.serverNewestSeq,
      nextBeforeSeq: this.nextBeforeSeq,
      nextAfterSeq: this.nextAfterSeq,
      hasMoreBefore: this.hasMoreBefore,
      hasMoreAfter: this.hasMoreAfter,
      truncated: this.truncated,
      bufferBytes: this.bufferBytes,
      hydrated: this.hydrated
    }
  }

  /** Returns the highest frame `seq` actually delivered/ingested into the client. */
  getLastSeenSeq(): number {
    return this.lastDeliveredSeq
  }

  reset(): void {
    this.generation += 1
    this.resetCount += 1
    this.inFlightOlder = null
    for (const buf of this.activeHydrateBuffers) {
      buf.length = 0
    }
    this.framesBySeq.clear()
    this.sortedFrames = []
    this.oldestSeq = 0
    this.lastDeliveredSeq = 0
    this.serverNewestSeq = 0
    this.nextBeforeSeq = null
    this.nextAfterSeq = null
    this.hasMoreBefore = false
    this.hasMoreAfter = false
    this.truncated = false
    this.bufferBytes = 0
    this.hydrated = false
  }

  private mergeFrames(frames: readonly HomeTailFrame[]): Array<HomeTailFrame> {
    const newlyAdded: Array<HomeTailFrame> = []
    for (const frame of frames) {
      if (!this.framesBySeq.has(frame.seq)) {
        this.framesBySeq.set(frame.seq, frame)
        newlyAdded.push(frame)
      }
    }
    if (newlyAdded.length > 0) {
      this.rebuildSortedFrames()
      newlyAdded.sort((a, b) => a.seq - b.seq)
    }
    return newlyAdded
  }

  private rebuildSortedFrames(): void {
    this.sortedFrames = Array.from(this.framesBySeq.values()).sort((a, b) => a.seq - b.seq)
  }
}
