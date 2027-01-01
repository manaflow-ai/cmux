import { describe, expect, it } from "bun:test"
import {
  CAPTIVE_PORTAL_WAITING_MESSAGE,
  CloudV3FeatureDisabledError,
  createCloudClient,
  deriveCloudV3StatusBanner,
  type CaptivePortalInfo,
  type CloudV3ConnectionSnapshot,
  type CloudV3WebviewViewModel,
  type NetworkStatusMonitor,
  type WebSocketLike
} from "../src/index.ts"

class ControllableNetwork implements NetworkStatusMonitor {
  private online: boolean
  private readonly listeners = new Set<(online: boolean) => void>()

  constructor(initial = true) {
    this.online = initial
  }

  isOnline(): boolean {
    return this.online
  }

  subscribe(onChange: (online: boolean) => void): () => void {
    this.listeners.add(onChange)
    return () => {
      this.listeners.delete(onChange)
    }
  }

  setOnline(next: boolean): void {
    if (this.online === next) return
    this.online = next
    for (const listener of Array.from(this.listeners)) {
      listener(next)
    }
  }
}

class StubWebSocket implements WebSocketLike {
  readyState = 0
  private readonly listeners = new Map<string, Set<(arg?: unknown) => void>>()

  send(): void {}

  close(code = 1000, reason = ""): void {
    if (this.readyState === 3) return
    this.readyState = 3
    this.emit("close", { code, reason })
  }

  addEventListener(type: string, listener: (...args: Array<never>) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener as (arg?: unknown) => void)
  }

  removeEventListener(type: string, listener: (...args: Array<never>) => void): void {
    this.listeners.get(type)?.delete(listener as (arg?: unknown) => void)
  }

  emitOpen(): void {
    this.readyState = 1
    this.emit("open")
  }

  emitError(): void {
    this.emit("error", new Error("ws blocked"))
  }

  private emit(type: string, arg?: unknown): void {
    const set = this.listeners.get(type)
    if (!set) return
    for (const listener of Array.from(set)) {
      listener(arg)
    }
  }
}

function jsonRes(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" }
  })
}

function baseSnapshot(overrides: Partial<CloudV3ConnectionSnapshot> = {}): CloudV3ConnectionSnapshot {
  return {
    transportMode: "wss",
    rawTransportMode: "wss",
    modeReason: "wss_connected",
    isOnline: true,
    isConnected: true,
    isDegraded: false,
    resilientEnabled: true,
    lastSeenSeq: 10,
    pendingOutboxCount: 0,
    pendingOutboxEntries: [],
    outboxBanner: null,
    captivePortalBanner: null,
    readCursorSync: {
      defaultSessionId: "default",
      lastReadSeq: 10,
      syncedSeq: 10,
      sessions: { default: 10 },
      syncedSessions: { default: 10 },
      hasUnread: false,
      unreadFrameCount: 0
    },
    historyHydrationState: {
      status: "ready",
      hydrated: true,
      tailLimit: 50,
      frames: [],
      oldestSeq: 1,
      newestSeq: 10,
      lastDeliveredSeq: 10,
      serverNewestSeq: 10,
      nextBeforeSeq: null,
      nextAfterSeq: 10,
      hasMoreBefore: false,
      hasMoreAfter: false,
      loadingOlder: false,
      truncated: false,
      bufferBytes: 128,
      error: null
    },
    fencingEpochStale: false,
    lastError: null,
    ...overrides
  }
}

describe("Cloud v3 Webview / Mobile Transport Adapter", () => {
  it("enforces default-OFF CLOUD_V3_RESILIENT_TRANSPORT gate on createCloudClient() controller & webview adapter factories", () => {
    const client = createCloudClient({
      baseUrl: "https://mux.cloud.cmux.dev",
      token: () => "tok-gate",
      env: {}
    })

    expect(() =>
      client.createHomeV3ConnectionController({
        vmId: "home-01",
        tenantId: "tenant-1",
        fencingEpoch: () => 1
      })
    ).toThrow(CloudV3FeatureDisabledError)

    expect(() =>
      client.createHomeV3WebviewAdapter({
        vmId: "home-01",
        tenantId: "tenant-1",
        fencingEpoch: () => 1
      })
    ).toThrow(CloudV3FeatureDisabledError)

    const envOptInClient = createCloudClient({
      baseUrl: "https://mux.cloud.cmux.dev",
      token: () => "tok-gate",
      env: { CLOUD_V3_RESILIENT_TRANSPORT: "1" }
    })
    const adapter = envOptInClient.createHomeV3WebviewAdapter({
      vmId: "home-01",
      tenantId: "tenant-1",
      fencingEpoch: () => 1
    })
    expect(adapter.getSnapshot().resilientEnabled).toBe(true)
    adapter.dispose()
  })

  it("derives prioritized status banners across healthy WSS, SSE fallback, offline, reconnecting, captive portal, outbox flushing, and stale fencing epoch", () => {
    // 1. Healthy WSS with empty outbox -> null (zero visual noise)
    expect(deriveCloudV3StatusBanner(baseSnapshot())).toBeNull()

    // 2. Outbox flushing on WSS
    const flushing = deriveCloudV3StatusBanner(
      baseSnapshot({
        pendingOutboxCount: 2,
        outboxBanner: { count: 2, message: "Sending 2 queued messages…", flushing: true }
      })
    )
    expect(flushing?.kind).toBe("outbox_flushing")
    expect(flushing?.title).toBe("Sending 2 queued messages…")
    expect(flushing?.loggedOut).toBe(false)

    // 3. Corporate proxy SSE fallback
    const sse = deriveCloudV3StatusBanner(
      baseSnapshot({ transportMode: "sse_fallback", rawTransportMode: "sse_fallback", isDegraded: true })
    )
    expect(sse?.kind).toBe("sse_fallback")
    expect(sse?.loggedOut).toBe(false)

    // 4. Reconnecting with queued prompt
    const reconnecting = deriveCloudV3StatusBanner(
      baseSnapshot({
        transportMode: "reconnecting",
        rawTransportMode: "reconnecting",
        isConnected: false,
        pendingOutboxCount: 1,
        outboxBanner: {
          count: 1,
          message: "1 message queued — will send automatically when back online",
          flushing: false
        }
      })
    )
    expect(reconnecting?.kind).toBe("reconnecting")
    expect(reconnecting?.detail).toContain("1 message queued")
    expect(reconnecting?.canRetry).toBe(true)

    // 5. Offline (airplane mode) with 2 queued prompts
    const offline = deriveCloudV3StatusBanner(
      baseSnapshot({
        transportMode: "offline",
        isOnline: false,
        isConnected: false,
        pendingOutboxCount: 2,
        outboxBanner: {
          count: 2,
          message: "2 messages queued — will send automatically when back online",
          flushing: false
        }
      })
    )
    expect(offline?.kind).toBe("offline")
    expect(offline?.detail).toBe("2 messages queued — will send automatically when back online")
    expect(offline?.loggedOut).toBe(false)

    // 6. Captive portal takes precedence over reconnecting and NEVER logs user out
    const portal = deriveCloudV3StatusBanner(
      baseSnapshot({
        transportMode: "captive_portal",
        rawTransportMode: "captive_portal",
        isConnected: false,
        pendingOutboxCount: 1,
        outboxBanner: {
          count: 1,
          message: "1 message queued — will send automatically when back online",
          flushing: false
        },
        captivePortalBanner: {
          visible: true,
          message: CAPTIVE_PORTAL_WAITING_MESSAGE,
          detail: "Your session is still signed in.",
          portalUrl: "https://login.cafe.example/auth",
          portalHost: "login.cafe.example",
          reason: "http_511",
          status: 511,
          detectedAtMs: 1_700_000_000_000,
          loggedOut: false
        }
      })
    )
    expect(portal?.kind).toBe("captive_portal")
    expect(portal?.title).toBe(CAPTIVE_PORTAL_WAITING_MESSAGE)
    expect(portal?.portalUrl).toBe("https://login.cafe.example/auth")
    expect(portal?.portalHost).toBe("login.cafe.example")
    expect(portal?.loggedOut).toBe(false)
    expect(portal?.canRetry).toBe(true)

    // 7. Stale fencing epoch overrides everything with error banner
    const stale = deriveCloudV3StatusBanner(
      baseSnapshot({ fencingEpochStale: true, isConnected: false, transportMode: "offline" })
    )
    expect(stale?.kind).toBe("session_superseded")
    expect(stale?.severity).toBe("error")
    expect(stale?.canRetry).toBe(false)
  })

  it("integrates createCloudClient().createHomeV3WebviewAdapter() end-to-end with captive-portal hooks, reactive view model, and read cursors", async () => {
    const portalEvents: Array<CaptivePortalInfo> = []
    let portalClearedCount = 0
    let portalActive = true
    const network = new ControllableNetwork(true)
    const viewModels: Array<CloudV3WebviewViewModel> = []

    const fakeFetch = (async (input: RequestInfo | URL) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (portalActive) {
        return new Response("<html>Sign in to airport Wi-Fi</html>", {
          status: 511,
          headers: {
            "content-type": "text/html",
            location: "https://wifi.sfo.example/portal"
          }
        })
      }
      if (url.includes("/tail")) {
        return jsonRes({
          ok: true,
          vm_id: "home-mobile",
          frames: [{ seq: 21, ts_unix_ms: 1_700_000_021_000, event: "assistant.delta", payload: { text: "hi" } }],
          oldest_seq: 21,
          newest_seq: 21,
          next_after_seq: 21,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 96
        })
      }
      return jsonRes({
        ok: true,
        vm_id: "home-mobile",
        session_id: "default",
        last_read_seq: 20,
        updated_at_unix_ms: 1_700_000_020_000,
        cursors: []
      })
    }) as unknown as typeof fetch

    const client = createCloudClient({
      baseUrl: "https://mux.cloud.cmux.dev",
      token: () => "tok-mobile",
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      onCaptivePortal: (info) => portalEvents.push(info),
      onCaptivePortalCleared: () => {
        portalClearedCount += 1
      }
    })

    const adapter = client.createHomeV3WebviewAdapter({
      vmId: "home-mobile",
      tenantId: "tenant-mobile",
      fencingEpoch: () => 4,
      networkMonitor: network,
      wsRecoveryInitialDelayMs: 60_000,
      sseReconnectInitialDelayMs: 60_000,
      onViewModelChange: (vm) => viewModels.push(vm),
      createWebSocket: () => {
        const ws = new StubWebSocket()
        queueMicrotask(() => ws.emitOpen())
        return ws
      }
    })

    const initialVm = adapter.getSnapshot()
    expect(adapter.getSnapshot()).toBe(initialVm)

    let subCount = 0
    const unsub = adapter.subscribe(() => {
      subCount += 1
    })

    expect(await adapter.start()).toBe("captive_portal")
    expect(portalEvents).toHaveLength(1)
    expect(adapter.getStatusBanner()?.kind).toBe("captive_portal")
    expect(adapter.getStatusBanner()?.title).toBe(CAPTIVE_PORTAL_WAITING_MESSAGE)
    expect(adapter.getStatusBanner()?.portalUrl).toBe("https://wifi.sfo.example/portal")
    expect(adapter.getStatusBanner()?.loggedOut).toBe(false)

    // Portal clears -> retryConnection() restores WSS and fires client-level onCaptivePortalCleared!
    portalActive = false
    expect(await adapter.retryConnection()).toBe("wss")
    await new Promise((r) => setTimeout(r, 10))

    expect(portalClearedCount).toBe(1)
    expect(adapter.getStatusBanner()).toBeNull()
    expect(adapter.historyHydrationState.frames).toHaveLength(1)
    expect(adapter.readCursorState.lastReadSeq).toBe(20)

    // Sync remote read cursor from Desktop B -> clears unread state on Phone!
    expect(adapter.syncRemoteReadCursor(21, 4)).toBe(true)
    expect(adapter.readCursorState.lastReadSeq).toBe(21)
    expect(adapter.readCursorState.hasUnread).toBe(false)
    expect(subCount).toBeGreaterThan(0)
    expect(viewModels.length).toBeGreaterThan(0)

    unsub()
    adapter.dispose()
  })
})

describe("Cloud v3 webview resume", () => {
  for (const event of ["pageshow", "visibilitychange"]) {
    it(`recovers a missed online event on ${event} through the enabled webview`, async () => {
      const page = new EventTarget()
      const doc = Object.assign(new EventTarget(), { visibilityState: "hidden" })
      let online = false
      let reads = 0
      const globals = {
        navigator: { get onLine() { reads++; return online } },
        document: doc,
        addEventListener: page.addEventListener.bind(page),
        removeEventListener: page.removeEventListener.bind(page)
      }
      const original = Object.getOwnPropertyDescriptors(globalThis)
      const resume = () => (event === "pageshow" ? page : doc).dispatchEvent(new Event(event))
      const requests: string[] = []
      let sockets = 0
      const client = createCloudClient({
        baseUrl: "https://home.invalid",
        token: () => "fixture",
        env: { CLOUD_V3_RESILIENT_TRANSPORT: "1" },
        fetch: (async (input: RequestInfo | URL, init?: RequestInit) => {
          const path = new URL(String(input)).pathname
          requests.push(path)
          if (path.endsWith("/tail")) return jsonRes({
            ok: true, vm_id: "home", frames: [{ seq: 3, ts_unix_ms: 1000, event: "assistant.delta", payload: {} }],
            oldest_seq: 3, newest_seq: 3, next_after_seq: 3, next_before_seq: null,
            has_more_before: false, has_more_after: false, truncated: false, buffer_bytes: 32
          })
          if (path.endsWith("/read-cursor")) {
            return jsonRes({ ok: true, vm_id: "home", session_id: "default", last_read_seq: 3, cursors: [] })
          }
          if (path.endsWith("/rpc")) {
            const id = JSON.parse(String(init?.body)).params.client_msg_id
            requests.push(id)
            if (id === "stale") return jsonRes({ error: "stale_fencing_epoch" }, 409)
            return jsonRes({ ok: true, vm_id: "home" })
          }
          throw new Error("unexpected endpoint")
        }) as typeof fetch
      })
      const options = {
        vmId: "home", tenantId: "team", fencingEpoch: () => 1,
        createWebSocket: () => {
          sockets++
          const socket = new StubWebSocket()
          queueMicrotask(() => socket.emitOpen())
          return socket
        }
      }
      const restored = Promise.withResolvers<void>()
      const views: string[] = []
      for (const [name, value] of Object.entries(globals)) {
        Object.defineProperty(globalThis, name, { configurable: true, value })
      }
      let view: ReturnType<typeof client.createHomeV3WebviewAdapter> | undefined
      try {
        expect(() => client.createHomeV3WebviewAdapter({ ...options, resilientTransportEnabled: false }))
          .toThrow(CloudV3FeatureDisabledError)
        const custom = client.createHomeV3WebviewAdapter({ ...options, networkMonitor: new ControllableNetwork(false) })
        try {
          expect(await custom.start()).toBe("offline")
          doc.visibilityState = "visible"
          online = true
          resume()
          expect(custom.getSnapshot().isOnline).toBe(false)
          expect(reads).toBe(0)
        } finally {
          custom.dispose()
          online = false
          doc.visibilityState = "hidden"
        }
        view = client.createHomeV3WebviewAdapter({
          ...options,
          onViewModelChange(model) {
            views.push(model.statusBanner?.kind ?? model.transportMode)
            if (model.isConnected && !model.pendingOutboxCount && model.readCursorSync.lastReadSeq === 3) {
              restored.resolve()
            }
          }
        })
        expect(await view.start()).toBe("offline")
        await expect(view.sendPrompt({ clientMsgId: "queued", prompt: "continue" })).rejects.toThrow("Offline")
        expect(view.getStatusBanner()?.pendingOutboxCount).toBe(1)
        online = true // the browser suspended delivery of "online"
        resume()
        expect(view.getSnapshot().isOnline).toBe(false)
        expect(requests).toEqual([])
        doc.visibilityState = "visible"
        resume()
        expect(view.getSnapshot().isOnline).toBe(true)
        resume()
        page.dispatchEvent(new Event("online"))
        await restored.promise
        expect(views).toContain("offline")
        expect(view.getStatusBanner()).toBeNull()
        expect(view.historyHydrationState.lastDeliveredSeq).toBe(3)
        expect(requests.toSorted()).toEqual(["/v1/homes/home/read-cursor", "/v1/homes/home/rpc", "/v1/homes/home/tail", "queued"])
        expect(sockets).toBe(1)
        online = false
        resume()
        expect(view.getStatusBanner()?.kind).toBe("offline")
        online = true
        resume()
        await expect(view.sendPrompt({ clientMsgId: "stale", prompt: "superseded" })).rejects.toThrow()
        expect(view.getStatusBanner()?.kind).toBe("session_superseded")
        page.dispatchEvent(new Event("offline"))
        resume()
        expect(view.getSnapshot().isOnline).toBe(false)
        expect(requests.filter(id => id === "stale")).toHaveLength(1)
        view.dispose()
        const before = reads
        resume()
        expect(reads).toBe(before)
        expect(view.getSnapshot().isOnline).toBe(false)
      } finally {
        view?.dispose()
        for (const name of Object.keys(globals)) {
          const descriptor = original[name as keyof typeof original]
          if (descriptor) Object.defineProperty(globalThis, name, descriptor)
          else Reflect.deleteProperty(globalThis, name)
        }
      }
    })
  }
})
