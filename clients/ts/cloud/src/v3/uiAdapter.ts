/**
 * Webview & Mobile Client Transport Adapter for Cloud v3 (`CloudV3WebviewAdapter`).
 *
 * Wraps `CloudV3ConnectionController` into a single UI-ready reactive adapter for `cmux-next`
 * desktop webviews, mobile/phone views, and native WKWebView bridges:
 *  - Computes a prioritized `statusBanner` view model (session superseded > captive portal >
 *    offline > reconnecting > SSE corporate-proxy fallback > outbox flushing > null when healthy)
 *  - Preserves referential snapshot stability for React `useSyncExternalStore`
 *  - Enforces the default-OFF `CLOUD_V3_RESILIENT_TRANSPORT` feature gate when created via
 *    `createCloudClient().createHomeV3WebviewAdapter(...)`
 */

import {
  CloudV3ConnectionController,
  type CloudV3CaptivePortalBanner,
  type CloudV3ConnectionControllerOptions,
  type CloudV3ConnectionSnapshot,
  type CloudV3HistoryHydrationState,
  type CloudV3OutboxBanner,
  type CloudV3ReadCursorHandle,
  type CloudV3ReadCursorState,
  type UiTransportMode
} from "./connectionController.ts"
import type { OutboxEntry, OutboxFlushItem, PromptRpcRequest, PromptRpcResponse } from "./promptOutbox.ts"
import type { ReadCursorGetResponse } from "./readCursorSync.ts"
import type { HomeTailPage } from "./types.ts"

export type CloudV3StatusBannerKind =
  | "session_superseded"
  | "captive_portal"
  | "offline"
  | "reconnecting"
  | "sse_fallback"
  | "outbox_flushing"

export type CloudV3StatusBannerSeverity = "info" | "warning" | "error"

export interface CloudV3StatusBanner {
  readonly kind: CloudV3StatusBannerKind
  readonly severity: CloudV3StatusBannerSeverity
  readonly title: string
  readonly detail: string
  readonly pendingOutboxCount: number
  /** Safe sanitized `http:`/`https:` captive-portal URL when `kind === "captive_portal"`, else `null`. */
  readonly portalUrl: string | null
  readonly portalHost: string | null
  /** Explicit non-logout guarantee for transient network & captive-portal states. */
  readonly loggedOut: boolean
  readonly canRetry: boolean
}

export interface CloudV3WebviewViewModel extends CloudV3ConnectionSnapshot {
  /** Prioritized single status banner for top-of-chat / mobile header bars (`null` when healthy). */
  readonly statusBanner: CloudV3StatusBanner | null
}

export interface CloudV3WebviewAdapterOptions extends CloudV3ConnectionControllerOptions {
  /** Optional callback invoked whenever the derived webview view-model changes. */
  readonly onViewModelChange?: (viewModel: CloudV3WebviewViewModel) => void
}

export function deriveCloudV3StatusBanner(snapshot: CloudV3ConnectionSnapshot): CloudV3StatusBanner | null {
  if (snapshot.fencingEpochStale) {
    return {
      kind: "session_superseded",
      severity: "error",
      title: "Session updated on another device",
      detail: "Reconnect to resume with the latest fencing epoch.",
      pendingOutboxCount: snapshot.pendingOutboxCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      canRetry: false
    }
  }

  if (snapshot.captivePortalBanner !== null) {
    const portal: CloudV3CaptivePortalBanner = snapshot.captivePortalBanner
    const detail = snapshot.outboxBanner ? `${portal.detail} (${snapshot.outboxBanner.message})` : portal.detail
    return {
      kind: "captive_portal",
      severity: "warning",
      title: portal.message,
      detail,
      pendingOutboxCount: snapshot.pendingOutboxCount,
      portalUrl: portal.portalUrl,
      portalHost: portal.portalHost,
      loggedOut: false,
      canRetry: true
    }
  }

  if (snapshot.transportMode === "offline") {
    return {
      kind: "offline",
      severity: "warning",
      title: "Offline",
      detail: snapshot.outboxBanner?.message ?? "Waiting for network connection…",
      pendingOutboxCount: snapshot.pendingOutboxCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      canRetry: true
    }
  }

  if (snapshot.transportMode === "reconnecting") {
    return {
      kind: "reconnecting",
      severity: "info",
      title: "Reconnecting…",
      detail: snapshot.outboxBanner?.message ?? "Restoring live connection…",
      pendingOutboxCount: snapshot.pendingOutboxCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      canRetry: true
    }
  }

  if (snapshot.transportMode === "sse_fallback") {
    const detail = snapshot.outboxBanner
      ? `${snapshot.outboxBanner.message} Live updates are streaming over HTTP fallback while checking for WebSocket upgrade.`
      : "Corporate proxy or firewall blocked WebSockets. Live streaming is active over HTTP fallback."
    return {
      kind: "sse_fallback",
      severity: "info",
      title: "Connected via HTTP fallback",
      detail,
      pendingOutboxCount: snapshot.pendingOutboxCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      canRetry: false
    }
  }

  if (snapshot.outboxBanner !== null) {
    const banner: CloudV3OutboxBanner = snapshot.outboxBanner
    return {
      kind: "outbox_flushing",
      severity: "info",
      title: banner.message,
      detail: "Queued prompts are being delivered in order with idempotent deduplication.",
      pendingOutboxCount: snapshot.pendingOutboxCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      canRetry: false
    }
  }

  return null
}

export class CloudV3WebviewAdapter {
  readonly controller: CloudV3ConnectionController
  private readonly ownsController: boolean
  private readonly onViewModelChange?: (viewModel: CloudV3WebviewViewModel) => void
  private readonly listeners = new Set<() => void>()
  private unsubscribeResume?: () => void
  private unsubscribeController: (() => void) | null = null
  private cachedViewModel: CloudV3WebviewViewModel
  private disposed = false

  constructor(
    controllerOrOptions: CloudV3ConnectionController | CloudV3WebviewAdapterOptions,
    options?: { readonly onViewModelChange?: (viewModel: CloudV3WebviewViewModel) => void }
  ) {
    if (controllerOrOptions instanceof CloudV3ConnectionController) {
      this.controller = controllerOrOptions
      this.ownsController = false
      this.onViewModelChange = options?.onViewModelChange
    } else {
      this.controller = new CloudV3ConnectionController(controllerOrOptions)
      this.ownsController = true
      const doc = globalThis.document
      if (
        this.controller.transport.resilientEnabled && !controllerOrOptions.networkMonitor &&
        typeof doc?.addEventListener === "function" && typeof doc.removeEventListener === "function" &&
        typeof globalThis.addEventListener === "function" && typeof globalThis.removeEventListener === "function"
      ) {
        // WKWebView can suspend before "online" fires. Re-sample only on a visible
        // return. The controller ignores unchanged state and owns reconnect/flush.
        const resume = () => {
          if (doc.visibilityState === "visible" && typeof globalThis.navigator?.onLine === "boolean") {
            this.controller.refreshNetworkStatus()
          }
        }
        doc.addEventListener("visibilitychange", resume)
        globalThis.addEventListener("pageshow", resume)
        this.unsubscribeResume = () => {
          doc.removeEventListener("visibilitychange", resume)
          globalThis.removeEventListener("pageshow", resume)
        }
      }
      this.onViewModelChange = controllerOrOptions.onViewModelChange ?? options?.onViewModelChange
    }

    this.cachedViewModel = this.project(this.controller.getSnapshot())
    this.unsubscribeController = this.controller.subscribe(() => {
      if (this.disposed) return
      const next = this.project(this.controller.getSnapshot())
      this.cachedViewModel = next
      this.onViewModelChange?.(next)
      for (const listener of Array.from(this.listeners)) {
        listener()
      }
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

  /** React `useSyncExternalStore`-compatible referentially-stable view-model getter. */
  readonly getSnapshot = (): CloudV3WebviewViewModel => {
    return this.cachedViewModel
  }

  getStatusBanner(): CloudV3StatusBanner | null {
    return this.cachedViewModel.statusBanner
  }

  get readCursorSync(): CloudV3ReadCursorHandle {
    return this.controller.readCursorSync
  }

  get historyHydrationState(): CloudV3HistoryHydrationState {
    return this.cachedViewModel.historyHydrationState
  }

  get readCursorState(): CloudV3ReadCursorState {
    return this.cachedViewModel.readCursorSync
  }

  start(): Promise<UiTransportMode> {
    return this.controller.connect()
  }

  retryConnection(): Promise<UiTransportMode> {
    return this.controller.retryNow()
  }

  enqueuePrompt(request: PromptRpcRequest): OutboxEntry {
    return this.controller.enqueuePrompt(request)
  }

  sendPrompt(request: PromptRpcRequest, signal?: AbortSignal): Promise<PromptRpcResponse> {
    return this.controller.sendPrompt(request, signal)
  }

  flushOutbox(signal?: AbortSignal): Promise<readonly OutboxFlushItem[]> {
    return this.controller.flushOutbox(signal)
  }

  loadOlderHistory(limit?: number, signal?: AbortSignal): Promise<HomeTailPage | null> {
    return this.controller.loadOlderHistory(limit, signal)
  }

  refreshTail(limit?: number, signal?: AbortSignal): Promise<HomeTailPage> {
    return this.controller.refreshTail(limit, signal)
  }

  markTurnRead(lastReadSeq: number, sessionId?: string): boolean {
    return this.controller.readCursorSync.markRead(lastReadSeq, sessionId ? { sessionId } : undefined)
  }

  syncRemoteReadCursor(lastReadSeq: number, fencingEpoch?: number, sessionId?: string): boolean {
    return this.controller.readCursorSync.applyRemoteCursor(lastReadSeq, fencingEpoch, sessionId)
  }

  refreshReadCursors(sessionId?: string, signal?: AbortSignal): Promise<ReadCursorGetResponse> {
    return this.controller.readCursorSync.fetchCursor(sessionId, signal)
  }

  dispose(): void {
    if (this.disposed) return
    this.disposed = true
    this.unsubscribeResume?.()
    this.unsubscribeResume = undefined
    this.unsubscribeController?.()
    this.unsubscribeController = null
    this.listeners.clear()
    if (this.ownsController) {
      this.controller.dispose()
    }
  }

  private project(snapshot: CloudV3ConnectionSnapshot): CloudV3WebviewViewModel {
    return {
      ...snapshot,
      statusBanner: deriveCloudV3StatusBanner(snapshot)
    }
  }
}

export function createCloudV3WebviewAdapter(
  controllerOrOptions: CloudV3ConnectionController | CloudV3WebviewAdapterOptions,
  options?: { readonly onViewModelChange?: (viewModel: CloudV3WebviewViewModel) => void }
): CloudV3WebviewAdapter {
  return new CloudV3WebviewAdapter(controllerOrOptions, options)
}
