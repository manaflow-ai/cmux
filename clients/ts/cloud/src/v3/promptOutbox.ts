/**
 * Idempotent Prompt Outbox (`POST /v1/homes/{vm_id}/rpc`) — `cmux-platform#6021`.
 *
 * Assigns a deterministic UUID `client_msg_id` + canonical SHA-256 `request_hash` to every
 * outbound prompt, persists pending entries across brief disconnects/reloads, retries transient
 * network/5xx failures with the exact same key (zero duplicate guest execution), and fails closed
 * on `409 Conflict` (`request_hash` mismatch or stale fencing epoch).
 */

import { computeIdempotencyRequestHash, generateClientMsgId } from "./canonicalHash.ts"
import {
  CaptivePortalError,
  readJsonResponseOrThrowCaptivePortal,
  type CaptivePortalInfo
} from "./captivePortal.ts"
import {
  assertValidV3Id,
  buildV3Headers,
  CloudV3HttpError,
  extractErrorCode,
  IdempotencyConflictError,
  isFencingEpochErrorBody,
  isIdempotencyConflictBody,
  isRetryableHttpStatus,
  isValidV3Id,
  normalizeBaseUrl,
  StaleFencingEpochError,
  type CloudV3AuthContext
} from "./types.ts"

export const DEFAULT_OUTBOX_MAX_ENTRIES = 256
export const DEFAULT_OUTBOX_MAX_ATTEMPTS = 4
export const DEFAULT_OUTBOX_BASE_DELAY_MS = 250
export const DEFAULT_OUTBOX_MAX_DELAY_MS = 5_000

export interface PromptRpcRequest {
  /** JSON-RPC method (defaults to `"acpmux.chat.send"`). */
  readonly method?: string
  /** Prompt payload (string or structured JSON). */
  readonly prompt?: unknown
  /** Optional tool payload. */
  readonly tool?: unknown
  /** Optional `simulate_llm_wait` payload for testing/benchmarking. */
  readonly simulate_llm_wait?: unknown
  /** Optional extra parameters forwarded in `params` (do not alter canonical idempotency fields). */
  readonly extraParams?: Readonly<Record<string, unknown>>
  /** Optional caller-supplied deterministic `client_msg_id` (UUID generated when omitted). */
  readonly clientMsgId?: string
  /** Optional `refreeze_on_idle` flag passed to `VmRouter`. */
  readonly refreezeOnIdle?: boolean
}

export interface PromptRpcResponse {
  readonly ok: true
  readonly vm_id: string
  readonly chunks: readonly unknown[]
  readonly idempotent_replay: boolean
  readonly woke_from_disk: boolean
  readonly woke_from_frozen: boolean
  readonly client_msg_id: string
  readonly request_hash: string
}

export interface OutboxEntry {
  readonly clientMsgId: string
  readonly requestHash: string
  readonly method: string
  readonly prompt?: unknown
  readonly tool?: unknown
  readonly simulate_llm_wait?: unknown
  readonly extraParams?: Readonly<Record<string, unknown>>
  readonly refreezeOnIdle?: boolean
  readonly createdAtMs: number
  readonly attempts: number
  readonly lastError?: string
}

export interface OutboxStorage {
  load(): readonly OutboxEntry[]
  save(entries: readonly OutboxEntry[]): void
}

export class MemoryOutboxStorage implements OutboxStorage {
  private entries: Array<OutboxEntry> = []
  load(): readonly OutboxEntry[] {
    return this.entries.slice()
  }
  save(entries: readonly OutboxEntry[]): void {
    this.entries = entries.slice()
  }
}

export interface WebStorageLike {
  getItem(key: string): string | null
  setItem(key: string, value: string): void
}

export interface WebStorageOutboxStorageOptions {
  readonly onStorageError?: (error: Error) => void
}

/** Browser/WKWebView `localStorage`-compatible outbox persistence with corrupt-data & quota safety. */
export class WebStorageOutboxStorage implements OutboxStorage {
  constructor(
    private readonly storage: WebStorageLike,
    private readonly key: string,
    private readonly options?: WebStorageOutboxStorageOptions
  ) {}

  load(): readonly OutboxEntry[] {
    try {
      const raw = this.storage.getItem(this.key)
      if (!raw) return []
      const parsed: unknown = JSON.parse(raw)
      if (!Array.isArray(parsed)) return []
      return parsed.filter(isValidOutboxEntry)
    } catch (error) {
      this.options?.onStorageError?.(error instanceof Error ? error : new Error(String(error)))
      return []
    }
  }

  save(entries: readonly OutboxEntry[]): void {
    try {
      this.storage.setItem(this.key, JSON.stringify(entries))
    } catch (error) {
      this.options?.onStorageError?.(error instanceof Error ? error : new Error(String(error)))
    }
  }
}

function isPermanentOutboxRejectionStatus(status: number): boolean {
  // Keep auth-refreshable (401, 403) and retryable (408, 429, 5xx) errors in the outbox.
  // Dead-letter deterministic non-retryable 4xx payload/endpoint errors (400, 404, 413, 422, ...).
  if (status < 400 || status >= 500) return false
  if (status === 401 || status === 403 || status === 408 || status === 409 || status === 429) return false
  return true
}

function isValidOutboxEntry(value: unknown): value is OutboxEntry {
  if (!value || typeof value !== "object") return false
  const rec = value as Record<string, unknown>
  return (
    typeof rec.clientMsgId === "string" &&
    isValidV3Id(rec.clientMsgId) &&
    typeof rec.requestHash === "string" &&
    /^[0-9a-f]{64}$/.test(rec.requestHash) &&
    typeof rec.method === "string" &&
    rec.method.length > 0 &&
    typeof rec.createdAtMs === "number" &&
    typeof rec.attempts === "number"
  )
}

export interface PromptOutboxOptions {
  readonly storage?: OutboxStorage
  readonly maxEntries?: number
  readonly maxAttempts?: number
  readonly baseRetryDelayMs?: number
  readonly maxRetryDelayMs?: number
  readonly jitterRatio?: number
  readonly generateId?: () => string
  readonly now?: () => number
  readonly random?: () => number
  readonly sleep?: (ms: number, signal?: AbortSignal) => Promise<void>
  readonly onConflict?: (error: IdempotencyConflictError) => void
  readonly onStaleFencingEpoch?: (error: StaleFencingEpochError) => void
  readonly onCaptivePortal?: (info: CaptivePortalInfo) => void
  readonly onDeadLetter?: (entry: OutboxEntry, error: CloudV3HttpError) => void
  readonly onStorageError?: (error: Error) => void
  readonly onChange?: (entries: readonly OutboxEntry[]) => void
}

export interface OutboxFlushItem {
  readonly clientMsgId: string
  readonly ok: boolean
  readonly response?: PromptRpcResponse
  readonly error?: Error
}

function defaultSleep(ms: number, signal?: AbortSignal): Promise<void> {
  if (ms <= 0) return Promise.resolve()
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(signal.reason ?? new Error("aborted"))
      return
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort)
      resolve()
    }, ms)
    const onAbort = () => {
      clearTimeout(timer)
      reject(signal?.reason ?? new Error("aborted"))
    }
    signal?.addEventListener("abort", onAbort, { once: true })
  })
}

// WebKit on iOS 17.0 lacks AbortSignal.any. Only link signals for the duration of this dispatch.
function linkDispatchSignals(caller?: AbortSignal, lifetime?: AbortSignal): {
  signal?: AbortSignal
  unlink?: () => void
} {
  if (!lifetime || caller?.aborted) return { signal: caller }
  if (!caller || lifetime.aborted) return { signal: lifetime }
  const controller = new AbortController()
  const cancel = () => controller.abort(caller.reason)
  const close = () => controller.abort(lifetime.reason)
  caller.addEventListener("abort", cancel, { once: true })
  lifetime.addEventListener("abort", close, { once: true })
  return {
    signal: controller.signal,
    unlink: () => {
      caller.removeEventListener("abort", cancel)
      lifetime.removeEventListener("abort", close)
    }
  }
}

export class PromptOutbox {
  private readonly baseUrl: string
  private readonly doFetch: typeof fetch
  private readonly storage: OutboxStorage
  private readonly maxEntries: number
  private readonly maxAttempts: number
  private readonly baseRetryDelayMs: number
  private readonly maxRetryDelayMs: number
  private readonly jitterRatio: number
  private readonly generateId: () => string
  private readonly now: () => number
  private readonly random: () => number
  private readonly sleepFn: (ms: number, signal?: AbortSignal) => Promise<void>
  private readonly entries = new Map<string, OutboxEntry>()
  private readonly inFlightByMsgId = new Map<string, Promise<PromptRpcResponse>>()
  private inFlightFlush: Promise<readonly OutboxFlushItem[]> | null = null

  constructor(
    private readonly ctx: CloudV3AuthContext,
    private readonly options: PromptOutboxOptions = {},
    private readonly lifetime?: AbortSignal
  ) {
    assertValidV3Id(ctx.vmId, "vmId")
    assertValidV3Id(ctx.tenantId, "tenantId")
    this.baseUrl = normalizeBaseUrl(ctx.baseUrl)
    this.doFetch = ctx.fetch ?? fetch
    this.storage = options.storage ?? new MemoryOutboxStorage()
    this.maxEntries = Math.max(1, options.maxEntries ?? DEFAULT_OUTBOX_MAX_ENTRIES)
    this.maxAttempts = options.maxAttempts ?? DEFAULT_OUTBOX_MAX_ATTEMPTS
    this.baseRetryDelayMs = options.baseRetryDelayMs ?? DEFAULT_OUTBOX_BASE_DELAY_MS
    this.maxRetryDelayMs = options.maxRetryDelayMs ?? DEFAULT_OUTBOX_MAX_DELAY_MS
    this.jitterRatio = options.jitterRatio ?? 0.25
    this.generateId = options.generateId ?? generateClientMsgId
    this.now = options.now ?? (() => Date.now())
    this.random = options.random ?? (() => Math.random())
    this.sleepFn = options.sleep ?? defaultSleep

    let loaded: readonly OutboxEntry[] = []
    try {
      loaded = this.storage.load()
    } catch (error) {
      this.options.onStorageError?.(error instanceof Error ? error : new Error(String(error)))
    }
    let truncatedOnLoad = false
    for (const entry of loaded) {
      if (this.entries.size >= this.maxEntries && !this.entries.has(entry.clientMsgId)) {
        truncatedOnLoad = true
        break
      }
      this.entries.set(entry.clientMsgId, entry)
    }
    if (truncatedOnLoad) {
      this.persist()
    }
  }

  /**
   * Enqueues a prompt into the persistent outbox with a deterministic `client_msg_id` and
   * canonical SHA-256 `request_hash`. Fails closed if `client_msg_id` is reused with a different
   * `request_hash`.
   */
  enqueue(request: PromptRpcRequest): OutboxEntry {
    this.lifetime?.throwIfAborted()
    const method = request.method ?? "acpmux.chat.send"
    const clientMsgId = request.clientMsgId ?? this.generateId()
    assertValidV3Id(clientMsgId, "clientMsgId")
    const requestHash = computeIdempotencyRequestHash({
      method,
      prompt: request.prompt,
      simulate_llm_wait: request.simulate_llm_wait,
      tool: request.tool
    })

    const existing = this.entries.get(clientMsgId)
    if (existing) {
      if (existing.requestHash !== requestHash) {
        const conflict = new IdempotencyConflictError(clientMsgId, requestHash, {
          error: "idempotency_payload_mismatch",
          existing_request_hash: existing.requestHash,
          attempted_request_hash: requestHash
        })
        this.options.onConflict?.(conflict)
        throw conflict
      }
      return existing
    }

    if (this.entries.size >= this.maxEntries) {
      throw new RangeError(`prompt outbox full (max ${this.maxEntries} pending entries)`)
    }

    const entry: OutboxEntry = {
      clientMsgId,
      requestHash,
      method,
      ...(request.prompt !== undefined ? { prompt: request.prompt } : {}),
      ...(request.tool !== undefined ? { tool: request.tool } : {}),
      ...(request.simulate_llm_wait !== undefined ? { simulate_llm_wait: request.simulate_llm_wait } : {}),
      ...(request.extraParams !== undefined ? { extraParams: request.extraParams } : {}),
      ...(request.refreezeOnIdle !== undefined ? { refreezeOnIdle: request.refreezeOnIdle } : {}),
      createdAtMs: this.now(),
      attempts: 0
    }
    this.entries.set(clientMsgId, entry)
    this.persist()
    return entry
  }

  /** Enqueues and dispatches a prompt with safe idempotent retries across transient drops. */
  async send(request: PromptRpcRequest, signal?: AbortSignal): Promise<PromptRpcResponse> {
    const entry = this.enqueue(request)
    return this.dispatchWithRetry(entry.clientMsgId, signal)
  }

  /** Dispatches a single persisted entry by `clientMsgId` with per-ID single-flight & bounded retries. */
  dispatchWithRetry(clientMsgId: string, signal?: AbortSignal): Promise<PromptRpcResponse> {
    const existing = this.inFlightByMsgId.get(clientMsgId)
    if (existing) {
      return existing
    }
    const dispatch = linkDispatchSignals(signal, this.lifetime)
    const run = this.dispatchWithRetryInternal(clientMsgId, dispatch.signal).finally(() => {
      dispatch.unlink?.()
      if (this.inFlightByMsgId.get(clientMsgId) === run) {
        this.inFlightByMsgId.delete(clientMsgId)
      }
    })
    this.inFlightByMsgId.set(clientMsgId, run)
    return run
  }

  private async dispatchWithRetryInternal(clientMsgId: string, signal?: AbortSignal): Promise<PromptRpcResponse> {
    for (let attempt = 1; attempt <= this.maxAttempts; attempt += 1) {
      const current = this.entries.get(clientMsgId)
      if (!current) {
        throw new Error(`outbox entry "${clientMsgId}" no longer exists`)
      }
      try {
        return await this.sendOnce(current, signal)
      } catch (error) {
        // A replacement webview may already own the same storage. Even recording a
        // failed attempt would overwrite its newer queue with our old snapshot.
        this.lifetime?.throwIfAborted()
        if (error instanceof IdempotencyConflictError || error instanceof StaleFencingEpochError) {
          throw error
        }
        if (error instanceof CloudV3HttpError && isPermanentOutboxRejectionStatus(error.status)) {
          this.entries.delete(clientMsgId)
          this.persist()
          this.options.onDeadLetter?.(current, error)
          throw error
        }
        const retryable =
          error instanceof CaptivePortalError
            ? false
            : error instanceof CloudV3HttpError
              ? error.retryable
              : !(signal?.aborted ?? false)
        const updated: OutboxEntry = {
          ...current,
          attempts: current.attempts + 1,
          lastError: error instanceof Error ? error.message : String(error)
        }
        if (this.entries.has(clientMsgId)) {
          this.entries.set(clientMsgId, updated)
          this.persist()
        }
        if (!retryable || attempt >= this.maxAttempts) {
          throw error
        }
        await this.sleepFn(this.computeRetryDelayMs(attempt - 1), signal)
      }
    }
    throw new Error(`outbox dispatch exhausted retries for "${clientMsgId}"`)
  }

  /** Flushes all persisted pending outbox entries in FIFO order (single-flight guarded). */
  flush(signal?: AbortSignal): Promise<readonly OutboxFlushItem[]> {
    if (this.inFlightFlush) return this.inFlightFlush
    const run = (async (): Promise<readonly OutboxFlushItem[]> => {
      const snapshot = Array.from(this.entries.values())
      const results: Array<OutboxFlushItem> = []
      for (const entry of snapshot) {
        if (this.lifetime?.aborted) break
        if (!this.entries.has(entry.clientMsgId)) continue
        try {
          const response = await this.dispatchWithRetry(entry.clientMsgId, signal)
          results.push({ clientMsgId: entry.clientMsgId, ok: true, response })
        } catch (error) {
          const err = error instanceof Error ? error : new Error(String(error))
          results.push({ clientMsgId: entry.clientMsgId, ok: false, error: err })
          if (err instanceof StaleFencingEpochError || err instanceof CaptivePortalError) {
            break
          }
        }
      }
      return results
    })().finally(() => {
      this.inFlightFlush = null
    })
    this.inFlightFlush = run
    return run
  }

  pending(): readonly OutboxEntry[] {
    return Array.from(this.entries.values())
  }

  remove(clientMsgId: string): boolean {
    if (this.lifetime?.aborted) return false
    const removed = this.entries.delete(clientMsgId)
    if (removed) this.persist()
    return removed
  }

  clear(): void {
    if (this.lifetime?.aborted) return
    this.entries.clear()
    this.persist()
  }

  private async sendOnce(entry: OutboxEntry, signal?: AbortSignal): Promise<PromptRpcResponse> {
    signal?.throwIfAborted()
    const tenantToken = await this.ctx.token()
    signal?.throwIfAborted()
    const epoch = this.ctx.fencingEpoch()
    const headers = await buildV3Headers(this.ctx, {
      bearerOverride: this.ctx.rpcBearerToken ?? (() => tenantToken),
      fencingEpochOverride: epoch,
      extra: {
        "content-type": "application/json",
        "x-cmux-idempotency-key": entry.clientMsgId,
        "x-cmux-request-hash": entry.requestHash
      }
    })

    signal?.throwIfAborted()
    const params: Record<string, unknown> = {
      ...entry.extraParams,
      vm_id: this.ctx.vmId,
      tenant_id: this.ctx.tenantId,
      auth_token: tenantToken,
      fencing_epoch: epoch,
      client_msg_id: entry.clientMsgId,
      request_hash: entry.requestHash
    }
    if (entry.prompt !== undefined) params.prompt = entry.prompt
    if (entry.tool !== undefined) params.tool = entry.tool
    if (entry.simulate_llm_wait !== undefined) params.simulate_llm_wait = entry.simulate_llm_wait
    if (entry.refreezeOnIdle !== undefined) params.refreeze_on_idle = entry.refreezeOnIdle

    const rpcBody = {
      jsonrpc: "2.0",
      id: entry.clientMsgId,
      method: entry.method,
      params
    }

    const url = `${this.baseUrl}/v1/homes/${encodeURIComponent(this.ctx.vmId)}/rpc`
    const res = await this.doFetch(url, {
      method: "POST",
      headers,
      body: JSON.stringify(rpcBody),
      redirect: "manual",
      signal
    })
    this.lifetime?.throwIfAborted()
    let body: unknown
    try {
      body = await readJsonResponseOrThrowCaptivePortal(res, { requestUrl: url, endpoint: "rpc" })
    } catch (error) {
      this.lifetime?.throwIfAborted()
      if (error instanceof CaptivePortalError) {
        this.options.onCaptivePortal?.(error.info)
      }
      throw error
    }

    this.lifetime?.throwIfAborted()
    if (!res.ok) {
      if (res.status === 409) {
        if (isFencingEpochErrorBody(body)) {
          const epochErr = new StaleFencingEpochError(epoch, body)
          this.options.onStaleFencingEpoch?.(epochErr)
          throw epochErr
        }
        // Fail-closed on 409 Conflict (`request_hash` mismatch or ambiguous 409 idempotency collision).
        this.entries.delete(entry.clientMsgId)
        this.persist()
        const conflictErr = new IdempotencyConflictError(
          entry.clientMsgId,
          entry.requestHash,
          body,
          isIdempotencyConflictBody(body)
            ? `server rejected client_msg_id "${entry.clientMsgId}" with 409 idempotency request_hash mismatch`
            : `server rejected client_msg_id "${entry.clientMsgId}" with 409 Conflict`
        )
        this.options.onConflict?.(conflictErr)
        throw conflictErr
      }
      throw new CloudV3HttpError(
        res.status,
        extractErrorCode(body, res.statusText || "rpc_failed"),
        body,
        isRetryableHttpStatus(res.status)
      )
    }

    const rec = (body && typeof body === "object" ? body : {}) as Record<string, unknown>
    if (rec.ok !== true) {
      throw new CloudV3HttpError(502, "invalid_rpc_response", body, true)
    }

    this.entries.delete(entry.clientMsgId)
    this.persist()
    return {
      ok: true,
      vm_id: typeof rec.vm_id === "string" ? rec.vm_id : this.ctx.vmId,
      chunks: Array.isArray(rec.chunks) ? rec.chunks : [],
      idempotent_replay: Boolean(rec.idempotent_replay),
      woke_from_disk: Boolean(rec.woke_from_disk),
      woke_from_frozen: Boolean(rec.woke_from_frozen),
      client_msg_id: entry.clientMsgId,
      request_hash: entry.requestHash
    }
  }

  private computeRetryDelayMs(retryIndex: number): number {
    const exp = Math.min(this.maxRetryDelayMs, this.baseRetryDelayMs * 2 ** retryIndex)
    const spread = exp * this.jitterRatio
    const jittered = exp - spread / 2 + this.random() * spread
    return Math.max(0, Math.round(jittered))
  }

  private persist(): void {
    const snapshot = Array.from(this.entries.values())
    try {
      this.storage.save(snapshot)
    } catch (error) {
      this.options.onStorageError?.(error instanceof Error ? error : new Error(String(error)))
    }
    this.options.onChange?.(snapshot)
  }
}
