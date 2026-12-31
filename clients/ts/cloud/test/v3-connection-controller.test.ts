import { describe, expect, it } from "bun:test"
import {
  buildCaptivePortalBanner,
  CAPTIVE_PORTAL_WAITING_MESSAGE,
  CloudV3OfflineError,
  createCloudV3ConnectionController,
  DEFAULT_TAIL_LIMIT,
  formatOutboxQueueMessage,
  parseRemoteReadCursorFrame,
  sanitizeErrorMessage,
  type CaptivePortalInfo,
  type CloudV3ConnectionSnapshot,
  type HomeTailFrame,
  type NetworkStatusMonitor,
  type WebSocketLike,
  type WebStorageLike
} from "../src/index.ts"

class FakeNetworkMonitor implements NetworkStatusMonitor {
  private online: boolean
  private readonly listeners = new Set<(online: boolean) => void>()

  constructor(initialOnline = true) {
    this.online = initialOnline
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

  get listenerCount(): number {
    return this.listeners.size
  }
}

class FakeWebSocket implements WebSocketLike {
  readyState = 0
  readonly sent: Array<string | Uint8Array> = []
  private readonly listeners = new Map<string, Set<(arg?: unknown) => void>>()

  send(data: string | Uint8Array): void {
    this.sent.push(data)
  }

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
    this.emit("error", new Error("ws error"))
  }

  emitMessage(data: unknown): void {
    this.emit("message", { data })
  }

  private emit(type: string, arg?: unknown): void {
    const set = this.listeners.get(type)
    if (!set) return
    for (const listener of Array.from(set)) {
      listener(arg)
    }
  }
}

class FakeStorage implements WebStorageLike {
  readonly data = new Map<string, string>()
  getItem(key: string): string | null {
    return this.data.get(key) ?? null
  }
  setItem(key: string, value: string): void {
    this.data.set(key, value)
  }
}

function makeJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" }
  })
}

function makeSseResponse(chunks: readonly string[]): Response {
  const encoder = new TextEncoder()
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) {
        controller.enqueue(encoder.encode(chunk))
      }
    }
  })
  return new Response(stream, {
    status: 200,
    headers: { "content-type": "text/event-stream" }
  })
}

function makeFrame(seq: number, event = "assistant.delta", payload: unknown = { text: `msg-${seq}` }): HomeTailFrame {
  return { seq, ts_unix_ms: 1_700_000_000_000 + seq, event, payload }
}

function waitForSnapshot(
  controller: { subscribe(listener: () => void): () => void; getSnapshot(): CloudV3ConnectionSnapshot },
  predicate: (snap: CloudV3ConnectionSnapshot) => boolean,
  timeoutMs = 1_000
): Promise<CloudV3ConnectionSnapshot> {
  const current = controller.getSnapshot()
  if (predicate(current)) return Promise.resolve(current)
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      unsub()
      reject(new Error(`Timed out after ${timeoutMs}ms waiting for expected snapshot`))
    }, timeoutMs)
    const unsub = controller.subscribe(() => {
      const snap = controller.getSnapshot()
      if (predicate(snap)) {
        clearTimeout(timer)
        unsub()
        resolve(snap)
      }
    })
  })
}

describe("Cloud v3 Connection & Recovery Controller", () => {
  it("hydrates tail-first (limit=50), supports loadOlderHistory() pagination, and keeps useSyncExternalStore snapshots referentially stable", async () => {
    const tailUrls: Array<string> = []
    const sockets: Array<FakeWebSocket> = []
    const network = new FakeNetworkMonitor(true)

    const fakeFetch = (async (input: RequestInfo | URL) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (url.includes("/tail")) {
        tailUrls.push(url)
        if (!url.includes("before_seq=")) {
          return makeJsonResponse({
            ok: true,
            vm_id: "home-01",
            frames: [makeFrame(51), makeFrame(52), makeFrame(53)],
            oldest_seq: 51,
            newest_seq: 53,
            next_after_seq: 53,
            next_before_seq: 51,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 512
          })
        }
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          frames: [makeFrame(49), makeFrame(50)],
          oldest_seq: 49,
          newest_seq: 53,
          next_after_seq: 53,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 768
        })
      }
      if (url.includes("/read-cursor")) {
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          session_id: "default",
          last_read_seq: 51,
          updated_at_unix_ms: 1_700_000_051_000,
          cursors: [{ session_id: "default", last_read_seq: 51, updated_at_unix_ms: 1_700_000_051_000 }]
        })
      }
      return makeJsonResponse({ ok: true })
    }) as unknown as typeof fetch

    const controller = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-secret-123",
      fencingEpoch: () => 5,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      networkMonitor: network,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        sockets.push(ws)
        queueMicrotask(() => ws.emitOpen())
        return ws
      }
    })

    const snapBefore = controller.getSnapshot()
    expect(controller.getSnapshot()).toBe(snapBefore)
    expect(snapBefore.transportMode).toBe("offline")
    expect(snapBefore.historyHydrationState.tailLimit).toBe(DEFAULT_TAIL_LIMIT)
    expect(snapBefore.historyHydrationState.status).toBe("idle")

    let notifications = 0
    const unsub = controller.subscribe(() => {
      notifications += 1
    })

    const mode = await controller.connect()
    expect(mode).toBe("wss")
    expect(notifications).toBeGreaterThan(0)
    expect(tailUrls[0]).toBe("https://mux.cloud.cmux.dev/v1/homes/home-01/tail?limit=50")

    const connectedSnap = await waitForSnapshot(controller, (snap) => snap.readCursorSync.lastReadSeq === 51)
    expect(controller.getSnapshot()).toBe(connectedSnap)
    expect(connectedSnap.transportMode).toBe("wss")
    expect(connectedSnap.isConnected).toBe(true)
    expect(connectedSnap.isDegraded).toBe(false)
    expect(connectedSnap.historyHydrationState.hydrated).toBe(true)
    expect(connectedSnap.historyHydrationState.status).toBe("ready")
    expect(connectedSnap.historyHydrationState.frames.map((f) => f.seq)).toEqual([51, 52, 53])
    expect(connectedSnap.historyHydrationState.hasMoreBefore).toBe(true)
    expect(connectedSnap.readCursorSync.lastReadSeq).toBe(51)
    expect(connectedSnap.readCursorSync.unreadFrameCount).toBe(2)
    expect(connectedSnap.readCursorSync.hasUnread).toBe(true)

    const olderPage = await controller.loadOlderHistory()
    expect(olderPage).not.toBeNull()
    expect(tailUrls[1]).toBe("https://mux.cloud.cmux.dev/v1/homes/home-01/tail?limit=50&before_seq=51")

    const afterOlder = controller.getSnapshot()
    expect(afterOlder.historyHydrationState.frames.map((f) => f.seq)).toEqual([49, 50, 51, 52, 53])
    expect(afterOlder.historyHydrationState.hasMoreBefore).toBe(false)
    expect(afterOlder.historyHydrationState.loadingOlder).toBe(false)

    // Calling loadOlderHistory when hasMoreBefore === false is a clean no-op.
    const noMore = await controller.loadOlderHistory()
    expect(noMore).toBeNull()
    expect(tailUrls).toHaveLength(2)

    unsub()
    controller.dispose()
    expect(network.listenerCount).toBe(0)
  })

  it("queues prompts offline with reactive pendingOutboxCount & banner and flushes idempotently on reconnect", async () => {
    const network = new FakeNetworkMonitor(false)
    const storage = new FakeStorage()
    const rpcDispatches: Array<{ clientMsgId: string; requestHash: string; prompt: unknown }> = []

    const fakeFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (url.includes("/tail")) {
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          frames: [makeFrame(10)],
          oldest_seq: 10,
          newest_seq: 10,
          next_after_seq: 10,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 128
        })
      }
      if (url.includes("/read-cursor")) {
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          session_id: "default",
          last_read_seq: 10,
          updated_at_unix_ms: 1_700_000_010_000,
          cursors: []
        })
      }
      if (url.includes("/rpc")) {
        const parsed = JSON.parse(String(init?.body ?? "{}")) as {
          params?: { client_msg_id?: string; request_hash?: string; prompt?: unknown }
        }
        const clientMsgId = parsed.params?.client_msg_id ?? ""
        const requestHash = parsed.params?.request_hash ?? ""
        rpcDispatches.push({ clientMsgId, requestHash, prompt: parsed.params?.prompt })
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          chunks: [],
          idempotent_replay: false,
          woke_from_disk: false,
          woke_from_frozen: false
        })
      }
      return makeJsonResponse({ ok: true })
    }) as unknown as typeof fetch

    const controller = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-airplane",
      fencingEpoch: () => 2,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      networkMonitor: network,
      outboxWebStorage: storage,
      outbox: { maxAttempts: 1, sleep: async () => undefined },
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitOpen())
        return ws
      }
    })

    expect(await controller.connect()).toBe("offline")
    expect(controller.getSnapshot().transportMode).toBe("offline")

    // Queue 1st prompt via sendPrompt (rejects with CloudV3OfflineError but stays persisted!)
    await expect(controller.sendPrompt({ clientMsgId: "msg-offline-1", prompt: "Fix CI" })).rejects.toBeInstanceOf(
      CloudV3OfflineError
    )
    expect(controller.getSnapshot().pendingOutboxCount).toBe(1)
    expect(controller.getSnapshot().outboxBanner?.message).toBe(
      "1 message queued — will send automatically when back online"
    )

    // Queue 2nd prompt via enqueuePrompt (synchronous UI enqueue)
    controller.enqueuePrompt({ clientMsgId: "msg-offline-2", prompt: "Run tests" })
    expect(controller.getSnapshot().pendingOutboxCount).toBe(2)
    expect(controller.getSnapshot().outboxBanner?.message).toBe(
      "2 messages queued — will send automatically when back online"
    )
    expect(storage.data.size).toBe(1)
    expect(rpcDispatches).toHaveLength(0)

    // Come back online -> automatic reconnect + outbox flush!
    network.setOnline(true)
    await waitForSnapshot(controller, (snap) => snap.transportMode === "wss" && snap.pendingOutboxCount === 0)

    expect(controller.getSnapshot().transportMode).toBe("wss")
    expect(controller.getSnapshot().pendingOutboxCount).toBe(0)
    expect(controller.getSnapshot().outboxBanner).toBeNull()
    expect(rpcDispatches.map((d) => d.clientMsgId)).toEqual(["msg-offline-1", "msg-offline-2"])
    expect(rpcDispatches.every((d) => /^[0-9a-f]{64}$/.test(d.requestHash))).toBe(true)

    controller.dispose()
  })

  it("handles corporate-proxy WSS -> SSE fallback and captive-portal non-logout recovery with safe URL sanitization", async () => {
    const network = new FakeNetworkMonitor(true)
    let portalActive = true
    let blockWss = true
    const observedSnapshots: Array<CloudV3ConnectionSnapshot> = []
    const flushedRpcIds: Array<string> = []

    const fakeFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (portalActive) {
        return new Response("<html><body>Hotel Wi-Fi Login</body></html>", {
          status: 511,
          headers: {
            "content-type": "text/html; charset=utf-8",
            location: "https://portal.hotel-wifi.example/signin?room=402"
          }
        })
      }
      if (url.includes("/tail")) {
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          frames: [makeFrame(1)],
          oldest_seq: 1,
          newest_seq: 1,
          next_after_seq: 1,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 64
        })
      }
      if (url.includes("/events")) {
        return makeSseResponse([
          `id: 2\nevent: frame\ndata: ${JSON.stringify(makeFrame(2))}\n\n`
        ])
      }
      if (url.includes("/rpc")) {
        const parsed = JSON.parse(String(init?.body ?? "{}")) as { params?: { client_msg_id?: string } }
        flushedRpcIds.push(parsed.params?.client_msg_id ?? "")
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          chunks: [],
          idempotent_replay: false,
          woke_from_disk: false,
          woke_from_frozen: false
        })
      }
      return makeJsonResponse({
        ok: true,
        vm_id: "home-01",
        session_id: "default",
        last_read_seq: 0,
        updated_at_unix_ms: 0,
        cursors: []
      })
    }) as unknown as typeof fetch

    const controller = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-hotel",
      fencingEpoch: () => 3,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      networkMonitor: network,
      wsRecoveryInitialDelayMs: 60_000,
      sseReconnectInitialDelayMs: 60_000,
      outbox: { maxAttempts: 1, sleep: async () => undefined },
      onSnapshotChange: (snap) => observedSnapshots.push(snap),
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => {
          if (blockWss) ws.emitError()
          else ws.emitOpen()
        })
        return ws
      }
    })

    const initialMode = await controller.connect()
    expect(initialMode).toBe("captive_portal")

    const portalSnap = controller.getSnapshot()
    expect(portalSnap.transportMode).toBe("captive_portal")
    expect(portalSnap.fencingEpochStale).toBe(false)
    expect(portalSnap.captivePortalBanner).not.toBeNull()
    expect(portalSnap.captivePortalBanner?.message).toBe(CAPTIVE_PORTAL_WAITING_MESSAGE)
    expect(portalSnap.captivePortalBanner?.loggedOut).toBe(false)
    expect(portalSnap.captivePortalBanner?.portalUrl).toBe("https://portal.hotel-wifi.example/signin?room=402")
    expect(portalSnap.captivePortalBanner?.portalHost).toBe("portal.hotel-wifi.example")

    // User queues a prompt while waiting for Wi-Fi login -> kept safe in outbox!
    controller.enqueuePrompt({ clientMsgId: "hotel-prompt-1", prompt: "Deploy after Wi-Fi login" })
    expect(controller.getSnapshot().pendingOutboxCount).toBe(1)

    // Hotel Wi-Fi login completes, corporate proxy still blocks WSS -> falls back to SSE!
    portalActive = false
    const recoveredMode = await controller.retryNow()
    expect(recoveredMode).toBe("sse_fallback")
    await waitForSnapshot(
      controller,
      (snap) => snap.pendingOutboxCount === 0 && snap.historyHydrationState.frames.length === 2
    )

    const sseSnap = controller.getSnapshot()
    expect(sseSnap.transportMode).toBe("sse_fallback")
    expect(sseSnap.isConnected).toBe(true)
    expect(sseSnap.isDegraded).toBe(true)
    expect(sseSnap.captivePortalBanner).toBeNull()
    expect(sseSnap.pendingOutboxCount).toBe(0)
    expect(flushedRpcIds).toEqual(["hotel-prompt-1"])
    expect(sseSnap.historyHydrationState.frames.map((f) => f.seq)).toEqual([1, 2])

    // Proxy unblocks WSS -> manual retry upgrades cleanly to WSS!
    blockWss = false
    const upgradedMode = await controller.retryNow()
    expect(upgradedMode).toBe("wss")
    expect(controller.getSnapshot().isDegraded).toBe(false)
    expect(observedSnapshots.some((s) => s.transportMode === "captive_portal")).toBe(true)

    controller.dispose()
  })

  it("syncs multi-device read cursors (Laptop A <-> Desktop B <-> Phone) via live frames and debounced markRead()", async () => {
    const sockets: Array<FakeWebSocket> = []
    const putCalls: Array<{ session_id: string; last_read_seq: number; fencing_epoch: number; tenant_id: string }> = []

    const fakeFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (url.includes("/tail")) {
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          frames: [makeFrame(10), makeFrame(11), makeFrame(12)],
          oldest_seq: 10,
          newest_seq: 12,
          next_after_seq: 12,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 256
        })
      }
      if (url.includes("/read-cursor") && init?.method === "PUT") {
        const body = JSON.parse(String(init.body ?? "{}")) as { session_id: string; last_read_seq: number; fencing_epoch: number; tenant_id: string }
        putCalls.push(body)
        return makeJsonResponse({
          ok: true,
          vm_id: "home-01",
          session_id: body.session_id,
          last_read_seq: body.last_read_seq,
          previous_seq: 10,
          advanced: true,
          updated_at_unix_ms: 1_700_000_020_000
        })
      }
      return makeJsonResponse({
        ok: true,
        vm_id: "home-01",
        session_id: "default",
        last_read_seq: 10,
        updated_at_unix_ms: 1_700_000_010_000,
        cursors: [{ session_id: "default", last_read_seq: 10, updated_at_unix_ms: 1_700_000_010_000 }]
      })
    }) as unknown as typeof fetch

    const controller = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-multidevice",
      fencingEpoch: () => 7,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      readCursor: { debounceMs: 5 },
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        sockets.push(ws)
        queueMicrotask(() => ws.emitOpen())
        return ws
      }
    })

    await controller.connect()
    await waitForSnapshot(controller, (snap) => snap.readCursorSync.lastReadSeq === 10)
    expect(controller.getSnapshot().readCursorSync.lastReadSeq).toBe(10)
    expect(controller.getSnapshot().readCursorSync.unreadFrameCount).toBe(2)

    // Phone reads through seq 12 -> live read_cursor frame arrives on Laptop A!
    sockets[0]!.emitMessage(
      JSON.stringify({
        seq: 13,
        ts_unix_ms: 1_700_000_013_000,
        event: "read_cursor",
        payload: { session_id: "default", last_read_seq: 12, fencing_epoch: 7 }
      })
    )

    const afterPhoneRead = controller.getSnapshot().readCursorSync
    expect(afterPhoneRead.lastReadSeq).toBe(12)
    expect(afterPhoneRead.syncedSeq).toBe(12)
    expect(afterPhoneRead.unreadFrameCount).toBe(0)
    expect(afterPhoneRead.hasUnread).toBe(false)

    // Stale fencing epoch remote update is strictly ignored.
    sockets[0]!.emitMessage(
      JSON.stringify({
        seq: 14,
        ts_unix_ms: 1_700_000_014_000,
        event: "read_cursor",
        payload: { session_id: "default", last_read_seq: 99, fencing_epoch: 6 }
      })
    )
    expect(controller.getSnapshot().readCursorSync.lastReadSeq).toBe(12)

    // Local Laptop A reads new turn seq 15 and syncs to server.
    sockets[0]!.emitMessage(JSON.stringify(makeFrame(15)))
    expect(controller.getSnapshot().readCursorSync.unreadFrameCount).toBe(1)
    expect(controller.markRead(15)).toBe(true)
    expect(controller.markRead(14)).toBe(false) // regressive ignored
    await controller.readCursorSync.flush()

    expect(putCalls).toEqual([{ session_id: "default", last_read_seq: 15, fencing_epoch: 7, tenant_id: "tenant-1" }])
    expect(controller.getSnapshot().readCursorSync.syncedSeq).toBe(15)
    expect(controller.getSnapshot().readCursorSync.unreadFrameCount).toBe(0)

    controller.dispose()
  })

  it("enforces URL sanitization, bearer token redaction, and strict remote read-cursor frame validation", () => {
    const baseInfo: Omit<CaptivePortalInfo, "portalUrl"> = {
      reason: "http_511",
      status: 511,
      endpoint: "tail",
      requestUrl: "https://mux.cloud.cmux.dev/v1/homes/home-01/tail",
      detectedAtMs: 1_700_000_000_000
    }

    for (const maliciousUrl of [
      "javascript:alert(document.cookie)",
      "data:text/html,<script>alert(1)</script>",
      "vbscript:msgbox(1)",
      "https://admin:secret@phish.example/login",
      `https://portal.example/${"a".repeat(2100)}`
    ]) {
      const banner = buildCaptivePortalBanner({ ...baseInfo, portalUrl: maliciousUrl })
      expect(banner.portalUrl).toBeNull()
      expect(banner.portalHost).toBeNull()
      expect(banner.loggedOut).toBe(false)
      expect(banner.message).toBe(CAPTIVE_PORTAL_WAITING_MESSAGE)
    }

    const validBanner = buildCaptivePortalBanner({
      ...baseInfo,
      portalUrl: "https://wifi.airport.example:8443/portal/login"
    })
    expect(validBanner.portalUrl).toBe("https://wifi.airport.example:8443/portal/login")
    expect(validBanner.portalHost).toBe("wifi.airport.example")

    expect(sanitizeErrorMessage(new Error("Request failed with Bearer secret-jwt-token.abc.123"))).toBe(
      "Request failed with Bearer [REDACTED]"
    )

    expect(formatOutboxQueueMessage(0, false)).toBe("")
    expect(formatOutboxQueueMessage(1, false)).toBe("1 message queued — will send automatically when back online")
    expect(formatOutboxQueueMessage(3, false)).toBe("3 messages queued — will send automatically when back online")
    expect(formatOutboxQueueMessage(1, true)).toBe("Sending 1 queued message…")
    expect(formatOutboxQueueMessage(2, true)).toBe("Sending 2 queued messages…")

    // Invalid remote read-cursor payloads (path-dot sessionId, negative seq) are rejected cleanly.
    expect(
      parseRemoteReadCursorFrame(makeFrame(1, "read_cursor", { session_id: "..", last_read_seq: 5 }), "default", 1)
    ).toBeNull()
    expect(
      parseRemoteReadCursorFrame(makeFrame(1, "read_cursor", { last_read_seq: -1 }), "default", 1)
    ).toBeNull()
    expect(
      parseRemoteReadCursorFrame(
        makeFrame(1, "read_cursor_updated", { session_id: "phone-1", last_read_seq: 42, fencing_epoch: 9 }),
        "default",
        1
      )
    ).toEqual({ sessionId: "phone-1", lastReadSeq: 42, fencingEpoch: 9 })
  })

  it("fails closed on real 409 stale_fencing_epoch without leaking tokens and handles airplane-mode during captive portal", async () => {
    const network = new FakeNetworkMonitor(true)
    let mode: "portal" | "stale_epoch" = "portal"

    const fakeFetch = (async () => {
      if (mode === "portal") {
        return new Response("<html>Airport Wi-Fi</html>", {
          status: 511,
          headers: { "content-type": "text/html", location: "https://wifi.jfk.example/login" }
        })
      }
      return makeJsonResponse({ error: "stale_fencing_epoch", message: "Bearer super-secret-tok rejected" }, 409)
    }) as unknown as typeof fetch

    const controller = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "super-secret-tok",
      fencingEpoch: () => 2,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      networkMonitor: network,
      wsRecoveryInitialDelayMs: 60_000,
      sseReconnectInitialDelayMs: 60_000,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError())
        return ws
      }
    })

    expect(await controller.connect()).toBe("captive_portal")
    expect(controller.getSnapshot().captivePortalBanner?.portalHost).toBe("wifi.jfk.example")

    // Airplane mode turns on -> transportMode switches to offline and captive portal banner hides cleanly.
    network.setOnline(false)
    expect(controller.getSnapshot().transportMode).toBe("offline")
    expect(controller.getSnapshot().captivePortalBanner).toBeNull()
    expect(controller.getSnapshot().fencingEpochStale).toBe(false)

    // Back online, server now returns real JSON 409 stale_fencing_epoch -> fails closed!
    mode = "stale_epoch"
    network.setOnline(true)
    await waitForSnapshot(controller, (snap) => snap.fencingEpochStale)

    const staleSnap = controller.getSnapshot()
    expect(staleSnap.fencingEpochStale).toBe(true)
    expect(staleSnap.captivePortalBanner).toBeNull()
    expect(staleSnap.lastError).not.toContain("super-secret-tok")

    controller.dispose()
  })
})
