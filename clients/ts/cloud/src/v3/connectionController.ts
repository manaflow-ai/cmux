/**
 * UI-Ready Cloud v3 Connection & Recovery Controller (`CloudV3ConnectionController`).
 *
 * Bridges `CloudV3HomeTransport` (`cmux#91680` + `cmux#91714`) into reactive `cmux-next` GUI,
 * webview, and mobile/phone views (`useSyncExternalStore`-compatible):
 *  - `transportMode`: `"wss" | "sse_fallback" | "reconnecting" | "captive_portal" | "offline"`
 *  - `pendingOutboxCount` + human-ready `outboxBanner` for queued offline/captive-portal prompts
 *  - `captivePortalBanner`: sanitized portal URL + `"Waiting for Wi-Fi sign-in…"` non-logout state
 *  - `readCursorSync`: monotonic multi-device cursor state + automatic live remote-cursor merging
 *  - `historyHydrationState`: tail-first (`limit=50`) hydration + `loadOlderHistory()` pagination
 */

import { CaptivePortalError, type CaptivePortalInfo } from "./captivePortal.ts"
import {
  areSnapshotsEqual,
  buildCaptivePortalBanner,
  createBrowserNetworkMonitor,
  formatOutboxQueueMessage,
  isForbiddenProtoKey,
  mapUiTransportMode,
  parseRemoteReadCursorFrame,
  READ_CURSOR_EVENTS,
  sanitizeErrorMessage,
  type CloudV3CaptivePortalBanner,
  type CloudV3ConnectionSnapshot,
  type CloudV3HistoryHydrationState,
  type CloudV3HistoryHydrationStatus,
  type CloudV3OutboxBanner,
  type CloudV3ReadCursorHandle,
  type CloudV3ReadCursorState,
  type NetworkStatusMonitor,
  type UiTransportMode
} from "./connectionControllerHelpers.ts"
import {
  WebStorageOutboxStorage,
  type OutboxEntry,
  type OutboxFlushItem,
  type PromptRpcRequest,
  type PromptRpcResponse,
  type WebStorageLike
} from "./promptOutbox.ts"
import { CloudV3HomeTransport, type CloudV3HomeTransportOptions } from "./resilientTransport.ts"
import {
  assertValidV3Id,
  DEFAULT_SESSION_ID,
  DEFAULT_TAIL_LIMIT,
  StaleFencingEpochError,
  type HomeTailFrame,
  type HomeTailPage
} from "./types.ts"

export * from "./connectionControllerHelpers.ts"

export interface CloudV3ConnectionControllerOptions extends CloudV3HomeTransportOptions {
  /** Default session ID tracked in `readCursorSync` (defaults to `"default"`). */
  readonly defaultSessionId?: string
  /** Optional network online/offline monitor (defaults to browser `navigator.onLine` + window events). */
  readonly networkMonitor?: NetworkStatusMonitor
  /** Fetch authoritative multi-device read cursor automatically after connecting (default `true`). */
  readonly autoSyncReadCursorOnConnect?: boolean
  /** Optional WebStorage instance for persisting queued outbox prompts across reloads. */
  readonly outboxWebStorage?: WebStorageLike
  /** Storage key used with `outboxWebStorage` (defaults to `cmux.v3.outbox.<tenantId>.<vmId>`). */
  readonly outboxStorageKey?: string
  /** Optional subscriber notified synchronously whenever the reactive UI snapshot changes. */
  readonly onSnapshotChange?: (snapshot: CloudV3ConnectionSnapshot) => void
}

/** Raised by `sendPrompt()` when offline; the prompt remains durably queued in `PromptOutbox`. */
export class CloudV3OfflineError extends Error {
  readonly code = "cloud_v3_offline" as const
  readonly retryable = true as const

  constructor(
    readonly clientMsgId: string,
    message = "Offline: prompt queued in outbox and will send automatically when back online"
  ) {
    super(message)
    this.name = "CloudV3OfflineError"
  }
}

export class CloudV3ConnectionController {
  readonly transport: CloudV3HomeTransport
  readonly readCursorSync: CloudV3ReadCursorHandle

  private readonly defaultSessionId: string
  private readonly tailLimit: number
  private readonly autoSyncReadCursorOnConnect: boolean
  private readonly networkMonitor: NetworkStatusMonitor
  private readonly onSnapshotChange?: (snapshot: CloudV3ConnectionSnapshot) => void
  private readonly listeners = new Set<() => void>()
  private readonly disposeController = new AbortController()

  private unsubscribeNetwork: (() => void) | null = null
  private isOnline: boolean
  private modeReason = "idle"
  private captivePortalInfo: CaptivePortalInfo | null = null
  private hydratingInitial = false
  private activeOlderLoads = 0
  private historyError: string | null = null
  private activeOutboxFlushes = 0
  private fencingEpochStale = false
  private lastError: string | null = null
  private started = false
  private disposed = false
  private cursorSyncedOnCurrentLink = false
  private cachedSnapshot: CloudV3ConnectionSnapshot

  constructor(private readonly options: CloudV3ConnectionControllerOptions) {
    const defaultSessionId = options.defaultSessionId ?? DEFAULT_SESSION_ID
    assertValidV3Id(defaultSessionId, "defaultSessionId")
    if (isForbiddenProtoKey(defaultSessionId)) {
      throw new RangeError("invalid defaultSessionId: reserved prototype property name")
    }
    this.defaultSessionId = defaultSessionId
    this.tailLimit = options.tailLimit ?? DEFAULT_TAIL_LIMIT
    this.autoSyncReadCursorOnConnect = options.autoSyncReadCursorOnConnect ?? true
    this.networkMonitor = options.networkMonitor ?? createBrowserNetworkMonitor()
    this.onSnapshotChange = options.onSnapshotChange
    this.isOnline = this.networkMonitor.isOnline()

    const outboxStorage =
      options.outbox?.storage ??
      (options.outboxWebStorage
        ? new WebStorageOutboxStorage(
            options.outboxWebStorage,
            options.outboxStorageKey ?? `cmux.v3.outbox.${options.tenantId}.${options.vmId}`,
            options.outbox?.onStorageError ? { onStorageError: options.outbox.onStorageError } : undefined
          )
        : undefined)

    this.transport = new CloudV3HomeTransport({
      ...options,
      tailLimit: this.tailLimit,
      outbox: {
        ...options.outbox,
        ...(outboxStorage ? { storage: outboxStorage } : {}),
        onChange: (entries) => {
          options.outbox?.onChange?.(entries)
          if (!this.disposed) this.emit()
        },
        onStaleFencingEpoch: (error) => {
          options.outbox?.onStaleFencingEpoch?.(error)
          this.markFencingEpochStale(error)
        }
      },
      readCursor: {
        ...options.readCursor,
        onCursorChange: (sessionId, lastReadSeq) => {
          options.readCursor?.onCursorChange?.(sessionId, lastReadSeq)
          if (!this.disposed) this.emit()
        },
        onSyncedChange: (sessionId, syncedSeq) => {
          options.readCursor?.onSyncedChange?.(sessionId, syncedSeq)
          if (!this.disposed) this.emit()
        },
        onStaleFencingEpoch: (attempted, active, error) => {
          options.readCursor?.onStaleFencingEpoch?.(attempted, active, error)
          if (error) this.markFencingEpochStale(error)
        }
      },
      onModeChange: (mode, reason) => {
        this.modeReason = reason
        if (mode === "wss" || mode === "sse_fallback") {
          this.captivePortalInfo = null
          this.lastError = null
          this.historyError = null
          this.hydratingInitial = false
          this.maybeSyncReadCursorOnConnect()
        } else if (mode === "reconnecting" || mode === "captive_portal" || mode === "closed") {
          this.cursorSyncedOnCurrentLink = false
        }
        options.onModeChange?.(mode, reason)
        if (!this.disposed) this.emit()
      },
      onTailHydrated: (page) => {
        this.hydratingInitial = false
        this.historyError = null
        options.onTailHydrated?.(page)
        if (!this.disposed) this.emit()
      },
      onFrame: (frame, source) => {
        this.handleIncomingFrame(frame)
        options.onFrame?.(frame, source)
        if (!this.disposed) this.emit()
      },
      onTruncated: (event) => {
        options.onTruncated?.(event)
        if (!this.disposed) this.emit()
      },
      onCaptivePortal: (info) => {
        this.captivePortalInfo = info
        this.hydratingInitial = false
        options.onCaptivePortal?.(info)
        if (!this.disposed) this.emit()
      },
      onCaptivePortalCleared: () => {
        this.captivePortalInfo = null
        options.onCaptivePortalCleared?.()
        if (!this.disposed) this.emit()
      },
      onFencingEpochStale: (error) => {
        this.markFencingEpochStale(error)
        options.onFencingEpochStale?.(error)
      },
      onError: (error) => {
        if (!(error instanceof CaptivePortalError)) {
          this.lastError = sanitizeErrorMessage(error)
        }
        options.onError?.(error)
        if (!this.disposed) this.emit()
      }
    })

    this.readCursorSync = {
      markRead: (lastReadSeq, opts) => {
        const sessionId = opts?.sessionId ?? this.defaultSessionId
        if (isForbiddenProtoKey(sessionId)) {
          throw new RangeError("invalid sessionId: reserved prototype property name")
        }
        const changed = this.transport.readCursor.markRead(lastReadSeq, {
          ...opts,
          sessionId
        })
        if (changed && !this.disposed) this.emit()
        return changed
      },
      applyRemoteCursor: (lastReadSeq, fencingEpoch, sessionId) => {
        const effectiveSessionId = sessionId ?? this.defaultSessionId
        if (isForbiddenProtoKey(effectiveSessionId)) return false
        const effectiveEpoch = fencingEpoch ?? this.options.fencingEpoch()
        const changed = this.transport.readCursor.applyRemoteCursor(
          lastReadSeq,
          effectiveEpoch,
          effectiveSessionId
        )
        if (changed && !this.disposed) this.emit()
        return changed
      },
      fetchCursor: async (sessionId, signal) => {
        const reply = await this.transport.readCursor.fetchCursor(
          sessionId ?? this.defaultSessionId,
          signal ?? this.disposeController.signal
        )
        if (!this.disposed) this.emit()
        return reply
      },
      flush: async (sessionId, signal) => {
        const reply = await this.transport.readCursor.flush(
          sessionId ?? this.defaultSessionId,
          signal ?? this.disposeController.signal
        )
        if (!this.disposed) this.emit()
        return reply
      },
      flushAll: async (signal) => {
        const reply = await this.transport.readCursor.flushAll(signal ?? this.disposeController.signal)
        if (!this.disposed) this.emit()
        return reply
      },
      getLastReadSeq: (sessionId) => this.transport.readCursor.getLastReadSeq(sessionId ?? this.defaultSessionId),
      getSyncedSeq: (sessionId) => this.transport.readCursor.getSyncedSeq(sessionId ?? this.defaultSessionId)
    }

    this.cachedSnapshot = this.buildSnapshot()
    this.unsubscribeNetwork = this.networkMonitor.subscribe((online) => {
      this.handleNetworkOnlineChange(online)
    })
  }

  /** React `useSyncExternalStore`-compatible subscription API. */
  readonly subscribe = (listener: () => void): (() => void) => {
    if (this.disposed) return () => undefined
    this.listeners.add(listener)
    return () => {
      this.listeners.delete(listener)
    }
  }

  /** React `useSyncExternalStore`-compatible referentially-stable snapshot getter. */
  readonly getSnapshot = (): CloudV3ConnectionSnapshot => {
    return this.cachedSnapshot
  }

  /** Connects the Cloud v3 transport (tail-first hydration + WSS with SSE fallback & captive-portal resilience). */
  async connect(): Promise<UiTransportMode> {
    if (this.disposed) {
      throw new Error("CloudV3ConnectionController is disposed")
    }
    this.started = true
    if (!this.isOnline) {
      this.modeReason = "network_offline"
      this.emit()
      return this.cachedSnapshot.transportMode
    }
    if (
      this.transport.resilientEnabled &&
      (this.options.hydrateOnConnect ?? true) &&
      !this.transport.tail.getState().hydrated
    ) {
      this.hydratingInitial = true
      this.historyError = null
      this.emit()
    }
    try {
      await this.transport.connect()
    } catch (error) {
      this.hydratingInitial = false
      if (!(error instanceof CaptivePortalError)) {
        this.lastError = sanitizeErrorMessage(error)
      }
      if (!this.disposed) this.emit()
      throw error
    }
    this.hydratingInitial = false
    if (!this.disposed) this.emit()
    return this.cachedSnapshot.transportMode
  }

  /** Immediately retries transport recovery (e.g. "Retry now" button after hotel Wi-Fi login or online event). */
  async retryNow(): Promise<UiTransportMode> {
    if (this.disposed) {
      throw new Error("CloudV3ConnectionController is disposed")
    }
    this.started = true
    if (!this.isOnline) {
      this.modeReason = "network_offline"
      this.emit()
      return "offline"
    }
    await this.transport.retryRecoveryNow()
    if (!this.disposed) {
      this.emit()
      if (this.cachedSnapshot.isConnected && this.transport.outbox.pending().length > 0) {
        void this.flushOutbox().catch(() => undefined)
      }
    }
    return this.cachedSnapshot.transportMode
  }

  /** Synchronously persists a prompt in `PromptOutbox` (updating `pendingOutboxCount` & `outboxBanner`). */
  enqueuePrompt(request: PromptRpcRequest): OutboxEntry {
    if (this.disposed) {
      throw new Error("CloudV3ConnectionController is disposed")
    }
    return this.transport.outbox.enqueue(request)
  }

  /**
   * Enqueues and dispatches an idempotent prompt (`client_msg_id` + `request_hash`).
   * If currently offline, persists the prompt in `PromptOutbox` and throws `CloudV3OfflineError`
   * so it flushes automatically when back online with zero duplicate execution.
   */
  async sendPrompt(request: PromptRpcRequest, signal?: AbortSignal): Promise<PromptRpcResponse> {
    if (this.disposed) {
      throw new Error("CloudV3ConnectionController is disposed")
    }
    const entry = this.transport.outbox.enqueue(request)
    if (!this.isOnline) {
      this.emit()
      throw new CloudV3OfflineError(entry.clientMsgId)
    }
    this.activeOutboxFlushes += 1
    this.emit()
    try {
      return await this.transport.outbox.dispatchWithRetry(entry.clientMsgId, signal)
    } finally {
      this.activeOutboxFlushes = Math.max(0, this.activeOutboxFlushes - 1)
      if (!this.disposed) this.emit()
    }
  }

  /** Flushes all queued prompts in FIFO order (safe to call on reconnect or manually). */
  async flushOutbox(signal?: AbortSignal): Promise<readonly OutboxFlushItem[]> {
    if (this.disposed || !this.isOnline) return []
    if (this.transport.outbox.pending().length === 0) return []
    this.activeOutboxFlushes += 1
    this.emit()
    try {
      return await this.transport.outbox.flush(signal)
    } finally {
      this.activeOutboxFlushes = Math.max(0, this.activeOutboxFlushes - 1)
      if (!this.disposed) this.emit()
    }
  }

  /** Lazy backward scroll-up pagination (`GET /v1/homes/{vm_id}/tail?before_seq=...`). */
  async loadOlderHistory(limit: number = this.tailLimit, signal?: AbortSignal): Promise<HomeTailPage | null> {
    if (this.disposed) return null
    const tailState = this.transport.tail.getState()
    if (!tailState.hasMoreBefore || tailState.nextBeforeSeq === null) {
      return null
    }
    if (!this.isOnline) {
      this.historyError = "Offline — older history will load once back online"
      this.emit()
      return null
    }
    this.activeOlderLoads += 1
    this.historyError = null
    this.emit()
    try {
      return await this.transport.loadOlder(limit, signal)
    } catch (error) {
      if (error instanceof StaleFencingEpochError) {
        this.markFencingEpochStale(error)
      } else if (!(error instanceof CaptivePortalError)) {
        this.historyError = sanitizeErrorMessage(error)
      }
      throw error
    } finally {
      this.activeOlderLoads = Math.max(0, this.activeOlderLoads - 1)
      if (!this.disposed) this.emit()
    }
  }

  /** Explicit tail-first (`limit=50`) refresh / re-hydration trigger. */
  async refreshTail(limit: number = this.tailLimit, signal?: AbortSignal): Promise<HomeTailPage> {
    if (this.disposed) {
      throw new Error("CloudV3ConnectionController is disposed")
    }
    this.hydratingInitial = true
    this.historyError = null
    this.emit()
    try {
      const page = await this.transport.tail.hydrateTail(limit, signal)
      if (!this.disposed) {
        this.options.onTailHydrated?.(page)
      }
      return page
    } catch (error) {
      if (error instanceof StaleFencingEpochError) {
        this.markFencingEpochStale(error)
      } else if (!(error instanceof CaptivePortalError)) {
        this.historyError = sanitizeErrorMessage(error)
      }
      throw error
    } finally {
      this.hydratingInitial = false
      if (!this.disposed) this.emit()
    }
  }

  /** Convenience shortcut matching `readCursorSync.markRead`. */
  markRead(lastReadSeq: number, options?: { readonly sessionId?: string; readonly fencingEpoch?: number }): boolean {
    return this.readCursorSync.markRead(lastReadSeq, options)
  }

  /** Closes the underlying transport, aborts background syncs, and detaches all listeners cleanly. */
  dispose(): void {
    if (this.disposed) return
    this.disposed = true
    this.disposeController.abort(new Error("CloudV3ConnectionController disposed"))
    this.unsubscribeNetwork?.()
    this.unsubscribeNetwork = null
    this.transport.close()
    this.listeners.clear()
  }

  close(): void {
    this.dispose()
  }

  private handleIncomingFrame(frame: HomeTailFrame): void {
    const parsed = parseRemoteReadCursorFrame(frame, this.defaultSessionId, this.options.fencingEpoch())
    if (parsed) {
      this.transport.readCursor.applyRemoteCursor(parsed.lastReadSeq, parsed.fencingEpoch, parsed.sessionId)
    }
  }

  /** Reconcile network events missed while the webview was suspended. */
  refreshNetworkStatus(): void {
    if (this.disposed || this.fencingEpochStale || !this.transport.resilientEnabled) return
    this.handleNetworkOnlineChange(this.networkMonitor.isOnline())
  }

  private handleNetworkOnlineChange(online: boolean): void {
    if (this.disposed || this.isOnline === online) return
    this.isOnline = online
    if (!online) {
      this.modeReason = "network_offline"
      this.cursorSyncedOnCurrentLink = false
      this.emit()
      return
    }
    this.modeReason = "network_online"
    this.emit()
    if (!this.started) return
    void this.retryNow().catch((error) => {
      if (this.disposed || error instanceof CaptivePortalError) return
      this.lastError = sanitizeErrorMessage(error)
      this.emit()
    })
  }

  private maybeSyncReadCursorOnConnect(): void {
    if (!this.autoSyncReadCursorOnConnect || !this.transport.resilientEnabled || this.cursorSyncedOnCurrentLink) {
      return
    }
    this.cursorSyncedOnCurrentLink = true
    void this.transport.readCursor
      .fetchCursor(this.defaultSessionId, this.disposeController.signal)
      .then(() => {
        if (!this.disposed) this.emit()
      })
      .catch((error) => {
        if (this.disposed || error instanceof CaptivePortalError || error instanceof StaleFencingEpochError) return
        this.cursorSyncedOnCurrentLink = false
      })
  }

  private markFencingEpochStale(error: StaleFencingEpochError): void {
    this.fencingEpochStale = true
    this.lastError = sanitizeErrorMessage(error)
    if (!this.disposed) this.emit()
  }

  private buildSnapshot(): CloudV3ConnectionSnapshot {
    const rawMode = this.transport.mode
    const transportMode = mapUiTransportMode(rawMode, this.isOnline)
    const isConnected = transportMode === "wss" || transportMode === "sse_fallback"
    const isDegraded = transportMode === "sse_fallback"
    const pendingEntries = this.transport.outbox.pending()
    const pendingOutboxCount = pendingEntries.length
    const isFlushing = this.activeOutboxFlushes > 0 && isConnected && pendingOutboxCount > 0
    const outboxBanner: CloudV3OutboxBanner | null =
      pendingOutboxCount > 0
        ? {
            count: pendingOutboxCount,
            message: formatOutboxQueueMessage(pendingOutboxCount, isFlushing),
            flushing: isFlushing
          }
        : null

    const effectivePortalInfo = this.captivePortalInfo ?? this.transport.captivePortalInfo
    const captivePortalBanner: CloudV3CaptivePortalBanner | null =
      this.isOnline &&
      rawMode !== "closed" &&
      !this.fencingEpochStale &&
      effectivePortalInfo !== null &&
      !isConnected
        ? buildCaptivePortalBanner(effectivePortalInfo)
        : null

    const tailState = this.transport.tail.getState()
    const isLoadingOlder = this.activeOlderLoads > 0
    const historyStatus: CloudV3HistoryHydrationStatus = isLoadingOlder
      ? "loading_older"
      : this.hydratingInitial
        ? "hydrating"
        : this.historyError !== null && !tailState.hydrated
          ? "error"
          : tailState.hydrated
            ? "ready"
            : "idle"

    const historyHydrationState: CloudV3HistoryHydrationState = {
      status: historyStatus,
      hydrated: tailState.hydrated,
      tailLimit: this.tailLimit,
      frames: tailState.frames,
      oldestSeq: tailState.oldestSeq,
      newestSeq: tailState.newestSeq,
      lastDeliveredSeq: tailState.lastDeliveredSeq,
      serverNewestSeq: tailState.serverNewestSeq,
      nextBeforeSeq: tailState.nextBeforeSeq,
      nextAfterSeq: tailState.nextAfterSeq,
      hasMoreBefore: tailState.hasMoreBefore,
      hasMoreAfter: tailState.hasMoreAfter,
      loadingOlder: isLoadingOlder,
      truncated: tailState.truncated,
      bufferBytes: tailState.bufferBytes,
      error: this.historyError
    }

    const sessions = this.transport.readCursor.getAllCursors()
    const syncedSessions = this.transport.readCursor.getAllSyncedCursors()
    const lastReadSeq = this.transport.readCursor.getLastReadSeq(this.defaultSessionId)
    const syncedSeq = this.transport.readCursor.getSyncedSeq(this.defaultSessionId)
    let unreadFrameCount = 0
    for (const frame of tailState.frames) {
      if (frame.seq > lastReadSeq && !READ_CURSOR_EVENTS.has(frame.event)) {
        unreadFrameCount += 1
      }
    }
    const lastSeenSeq = this.transport.lastSeenSeq
    const hasUnread =
      tailState.frames.length > 0
        ? unreadFrameCount > 0 || tailState.serverNewestSeq > Math.max(lastReadSeq, tailState.lastDeliveredSeq)
        : lastSeenSeq > lastReadSeq
    const readCursorSync: CloudV3ReadCursorState = {
      defaultSessionId: this.defaultSessionId,
      lastReadSeq,
      syncedSeq,
      sessions,
      syncedSessions,
      hasUnread,
      unreadFrameCount
    }

    return {
      transportMode,
      rawTransportMode: rawMode,
      modeReason: this.modeReason,
      isOnline: this.isOnline,
      isConnected,
      isDegraded,
      resilientEnabled: this.transport.resilientEnabled,
      lastSeenSeq,
      pendingOutboxCount,
      pendingOutboxEntries: pendingEntries,
      outboxBanner,
      captivePortalBanner,
      readCursorSync,
      historyHydrationState,
      fencingEpochStale: this.fencingEpochStale,
      lastError: this.lastError
    }
  }

  private emit(): void {
    const next = this.buildSnapshot()
    if (areSnapshotsEqual(this.cachedSnapshot, next)) {
      return
    }
    this.cachedSnapshot = next
    this.onSnapshotChange?.(next)
    for (const listener of Array.from(this.listeners)) {
      listener()
    }
  }
}

export function createCloudV3ConnectionController(
  options: CloudV3ConnectionControllerOptions
): CloudV3ConnectionController {
  return new CloudV3ConnectionController(options)
}
