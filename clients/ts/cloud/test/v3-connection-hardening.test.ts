import { describe, expect, it } from "bun:test"
import {
  areNumberRecordsEqual,
  buildCaptivePortalBanner,
  createCloudV3ConnectionController,
  createCloudV3HomeTransport,
  parseRemoteReadCursorFrame,
  ReadCursorSync,
  sanitizeErrorMessage,
  sanitizePortalUrl,
  type CaptivePortalInfo,
  type HomeTailFrame,
  type NetworkStatusMonitor,
  type WebSocketLike
} from "../src/index.ts"

class FakeNetwork implements NetworkStatusMonitor {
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

class DeferredWebSocket implements WebSocketLike {
  readyState = 0
  closedCount = 0
  private readonly listeners = new Map<string, Set<(arg?: unknown) => void>>()

  send(): void {}

  close(code = 1000, reason = ""): void {
    if (this.readyState === 3) return
    this.readyState = 3
    this.closedCount += 1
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

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" }
  })
}

function makeFrame(seq: number, event = "read_cursor", payload: unknown = {}): HomeTailFrame {
  return { seq, ts_unix_ms: 1_700_000_000_000 + seq, event, payload }
}

describe("Wave 367B v2 adversarial hardening", () => {
  it("redacts cookies, auth headers, URL query secrets, provider tokens, JWTs, and key-value secrets in sanitizeErrorMessage()", () => {
    const cases: ReadonlyArray<{ readonly input: string; readonly leaked: readonly string[] }> = [
      {
        input: "HTTP failed\nCookie: sid=super-secret-cookie; csrf=csrf-999\nRetry later",
        leaked: ["super-secret-cookie", "csrf-999"]
      },
      {
        input: "Set-Cookie: __Host-session=topsecretvalue; Path=/; HttpOnly",
        leaked: ["topsecretvalue"]
      },
      {
        input: "Authorization: Basic dXNlcjpzZWNyZXRwYXNz",
        leaked: ["dXNlcjpzZWNyZXRwYXNz"]
      },
      {
        input: "Authorization: Bearer \"quoted-bearer-secret-42\"",
        leaked: ["quoted-bearer-secret-42"]
      },
      {
        input: "Authorization: CustomScheme custom-secret-token",
        leaked: ["custom-secret-token"]
      },
      {
        input: "Failed Basic dXNlcjpwYXNz and Bearer 'single-quoted-tok'",
        leaked: ["dXNlcjpwYXNz", "single-quoted-tok"]
      },
      {
        input:
          "GET https://api.example/v1?token=tok111&access_token=acc222&api_key=key333&key=raw444&sig=sig555 failed",
        leaked: ["tok111", "acc222", "key333", "raw444", "sig555"]
      },
      {
        input:
          "leaks: sk-live1234567890 sk-proj-projSecret12345 sk-ant-antSecret12345 gho_ghoSecret1234 ghp_ghpSecret1234 ghr_ghrSecret1234 ghs_ghsSecret1234 ghu_ghuSecret1234 github_pat_patSecret12345",
        leaked: [
          "sk-live1234567890",
          "sk-proj-projSecret12345",
          "sk-ant-antSecret12345",
          "gho_ghoSecret1234",
          "ghp_ghpSecret1234",
          "ghr_ghrSecret1234",
          "ghs_ghsSecret1234",
          "ghu_ghuSecret1234",
          "github_pat_patSecret12345"
        ]
      },
      {
        input:
          "slack/google/jwt: xoxb-1234567890-abc xoxa-1234567890-abc xoxp-1234567890-abc xoxr-1234567890-abc xoxs-1234567890-abc AIzaSyD1234567890xyz ya29.a0AfH6SMB1234567890 eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyLTEifQ.sigSecret9999",
        leaked: [
          "xoxb-1234567890-abc",
          "xoxa-1234567890-abc",
          "xoxp-1234567890-abc",
          "xoxr-1234567890-abc",
          "xoxs-1234567890-abc",
          "AIzaSyD1234567890xyz",
          "ya29.a0AfH6SMB1234567890",
          "sigSecret9999"
        ]
      },
      {
        input: "payload token=kvTok999 secret=\"kvSec888\" password=hunter2 api_key:kvApi777",
        leaked: ["kvTok999", "kvSec888", "hunter2", "kvApi777"]
      }
    ]

    for (const c of cases) {
      const sanitized = sanitizeErrorMessage(new Error(c.input))
      for (const secret of c.leaked) {
        expect(sanitized).not.toContain(secret)
      }
    }
  })

  it("blocks prototype pollution and reserved keys (__proto__, constructor, prototype, arrays, inherited props)", () => {
    for (const badKey of ["__proto__", "constructor", "prototype"]) {
      const payload = JSON.parse(`{"session_id":"${badKey}","last_read_seq":10,"fencing_epoch":1}`) as unknown
      expect(parseRemoteReadCursorFrame(makeFrame(1, "read_cursor", payload), "default", 1)).toBeNull()
      expect(parseRemoteReadCursorFrame(makeFrame(1, "read_cursor", { last_read_seq: 10 }), badKey, 1)).toBeNull()
    }

    // Reject array payloads & inherited prototype properties.
    expect(parseRemoteReadCursorFrame(makeFrame(1, "read_cursor", [1, 2, 3]), "default", 1)).toBeNull()
    const inherited = Object.create({ last_read_seq: 42, session_id: "default" }) as Record<string, unknown>
    expect(parseRemoteReadCursorFrame(makeFrame(1, "read_cursor", inherited), "default", 1)).toBeNull()

    // ReadCursorSync.getAllCursors() and getAllSyncedCursors() must return null-prototype objects.
    const rc = new ReadCursorSync({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      fetch: (async () => jsonResponse({ ok: true, last_read_seq: 5 })) as unknown as typeof fetch
    })
    rc.applyRemoteCursor(5, 1, "default")
    expect(Object.getPrototypeOf(rc.getAllCursors())).toBeNull()
    expect(Object.getPrototypeOf(rc.getAllSyncedCursors())).toBeNull()
    rc.dispose()

    // areNumberRecordsEqual guards against inherited prototype keys via Object.hasOwn.
    const a: Record<string, number> = Object.create(null) as Record<string, number>
    a["toString"] = 1
    const b: Record<string, number> = { default: 1 }
    expect(areNumberRecordsEqual(a, b)).toBe(false)

    // Controller constructor rejects reserved defaultSessionId and applyRemoteCursor ignores them.
    for (const badKey of ["__proto__", "constructor", "prototype"]) {
      expect(() =>
        createCloudV3ConnectionController({
          baseUrl: "https://mux.cloud.cmux.dev",
          vmId: "home-01",
          tenantId: "tenant-1",
          token: () => "tok",
          fencingEpoch: () => 1,
          defaultSessionId: badKey
        })
      ).toThrow(RangeError)
    }

    const ctrl = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1
    })
    expect(ctrl.readCursorSync.applyRemoteCursor(10, 1, "__proto__")).toBe(false)
    expect(ctrl.readCursorSync.applyRemoteCursor(10, 1, "constructor")).toBe(false)
    expect(ctrl.readCursorSync.applyRemoteCursor(10, 1, "prototype")).toBe(false)
    expect(() => ctrl.markRead(10, { sessionId: "__proto__" })).toThrow(RangeError)
    ctrl.dispose()
  })

  it("rejects ASCII control chars and embedded whitespace in sanitizePortalUrl() and buildCaptivePortalBanner()", () => {
    const base = "https://mux.cloud.cmux.dev/v1/homes/home-01/tail"
    const baseInfo: Omit<CaptivePortalInfo, "portalUrl"> = {
      reason: "http_511",
      status: 511,
      endpoint: "tail",
      requestUrl: base,
      detectedAtMs: 1_700_000_000_000
    }

    const dirtyUrls = [
      "java\tscript:alert(1)",
      "https://portal.example/\r\nSet-Cookie: a=1",
      "https://portal.example/login\n",
      "https://portal.example/login\r",
      "https://portal.example/login\t",
      "https://portal.example/\u0000login",
      "https://portal.example/\u001flogin",
      "https://portal.example/\u007flogin",
      "https://portal.example/sign in",
      "\thttps://portal.example/login",
      "https://portal.example/login\u00a0"
    ]

    for (const dirty of dirtyUrls) {
      expect(sanitizePortalUrl(dirty, base)).toBeUndefined()
      const banner = buildCaptivePortalBanner({ ...baseInfo, portalUrl: dirty })
      expect(banner.portalUrl).toBeNull()
      expect(banner.portalHost).toBeNull()
    }

    // Benign leading/trailing ASCII spaces remain accepted after stripping.
    expect(sanitizePortalUrl("  https://portal.hotel.example/login  ", base)).toBe(
      "https://portal.hotel.example/login"
    )
    expect(
      buildCaptivePortalBanner({ ...baseInfo, portalUrl: "  https://portal.hotel.example/login  " }).portalUrl
    ).toBe("https://portal.hotel.example/login")
  })

  it("coalesces concurrent retryRecoveryNow() onto a single WSS probe and recovers SSE when SSE drops mid-probe", async () => {
    const sockets: Array<DeferredWebSocket> = []
    const sseControllers: Array<ReadableStreamDefaultController<Uint8Array>> = []
    let sseConnectCount = 0

    const fakeFetch = (async (input: RequestInfo | URL) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (url.includes("/tail")) {
        return jsonResponse({
          ok: true,
          vm_id: "home-01",
          frames: [],
          oldest_seq: 0,
          newest_seq: 0,
          next_after_seq: null,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 0
        })
      }
      if (url.includes("/events")) {
        sseConnectCount += 1
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            sseControllers.push(controller)
          }
        })
        return new Response(stream, {
          status: 200,
          headers: { "content-type": "text/event-stream" }
        })
      }
      return jsonResponse({ ok: true })
    }) as unknown as typeof fetch

    const scheduledTimers: Array<{ fn: () => void; ms: number; cleared: boolean }> = []
    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-race",
      fencingEpoch: () => 1,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      wsRecoveryInitialDelayMs: 5_000,
      sseReconnectInitialDelayMs: 60_000,
      setTimer: (fn, ms) => {
        const entry = { fn, ms, cleared: false }
        scheduledTimers.push(entry)
        return entry as unknown as ReturnType<typeof setTimeout>
      },
      clearTimer: (handle) => {
        const entry = handle as unknown as { cleared: boolean }
        entry.cleared = true
      },
      createWebSocket: () => {
        const ws = new DeferredWebSocket()
        sockets.push(ws)
        return ws
      }
    })

    // Initial connect: fail WS #0 so we enter sse_fallback.
    const connectPromise = transport.connect()
    await new Promise((r) => setTimeout(r, 10))
    expect(sockets).toHaveLength(1)
    sockets[0]!.emitError()
    expect(await connectPromise).toBe("sse_fallback")
    expect(sseConnectCount).toBe(1)

    // Fire the scheduled background WSS probe timer -> dials WS #1 (still pending!).
    const recoveryTimer = scheduledTimers.find((t) => !t.cleared && t.ms >= 3_000 && t.ms <= 10_000)
    expect(recoveryTimer).toBeDefined()
    recoveryTimer!.fn()
    await Promise.resolve()
    expect(sockets).toHaveLength(2)

    // Concurrently call retryRecoveryNow() while WS #1 is still in flight -> must coalesce onto WS #1 (no WS #2)!
    const retryPromise = transport.retryRecoveryNow()
    await Promise.resolve()
    expect(sockets).toHaveLength(2)

    // Now SSE stream #1 drops MID-PROBE while WS #1 is still dialing!
    sseControllers[0]!.close()
    await new Promise((r) => setTimeout(r, 10))
    expect(transport.mode).toBe("reconnecting")

    // WS #1 probe fails -> retryRecoveryNow() checks live !activeSse && mode !== "sse_fallback" AFTER await
    // and immediately re-establishes SSE stream #2!
    sockets[1]!.emitError()
    const finalMode = await retryPromise
    expect(finalMode).toBe("sse_fallback")
    expect(sseConnectCount).toBe(2)

    transport.close()
  })

  it("clears historyError on reconnect and aborts in-flight fetchCursor immediately on dispose()", async () => {
    const network = new FakeNetwork(true)
    let cursorFetchAborted = false
    let resolveCursorFetch!: (res: Response) => void
    let failOlderOnce = true

    const fakeFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
      if (url.includes("/tail") && !url.includes("before_seq=")) {
        return jsonResponse({
          ok: true,
          vm_id: "home-01",
          frames: [{ seq: 20, ts_unix_ms: 1_700_000_020_000, event: "msg", payload: { text: "hi" } }],
          oldest_seq: 20,
          newest_seq: 20,
          next_after_seq: 20,
          next_before_seq: 20,
          has_more_before: true,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 64
        })
      }
      if (url.includes("before_seq=") && failOlderOnce) {
        failOlderOnce = false
        return jsonResponse({ error: "temporary_backend_blip" }, 503)
      }
      if (url.includes("/events")) {
        const stream = new ReadableStream<Uint8Array>({ start() {} })
        return new Response(stream, {
          status: 200,
          headers: { "content-type": "text/event-stream" }
        })
      }
      if (url.includes("/read-cursor")) {
        return await new Promise<Response>((resolve, reject) => {
          resolveCursorFetch = resolve
          const sig = init?.signal
          if (sig?.aborted) {
            cursorFetchAborted = true
            reject(sig.reason ?? new Error("aborted"))
            return
          }
          sig?.addEventListener(
            "abort",
            () => {
              cursorFetchAborted = true
              reject(sig.reason ?? new Error("aborted"))
            },
            { once: true }
          )
        })
      }
      return jsonResponse({ ok: true })
    }) as unknown as typeof fetch

    const sockets: Array<DeferredWebSocket> = []
    const controller = createCloudV3ConnectionController({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-polish",
      fencingEpoch: () => 3,
      fetch: fakeFetch,
      resilientTransportEnabled: true,
      networkMonitor: network,
      createWebSocket: () => {
        const ws = new DeferredWebSocket()
        sockets.push(ws)
        queueMicrotask(() => ws.emitOpen())
        return ws
      }
    })

    expect(await controller.connect()).toBe("wss")
    await expect(controller.loadOlderHistory()).rejects.toThrow()
    expect(controller.getSnapshot().historyHydrationState.error).not.toBeNull()

    // Drop WSS so it reconnects via SSE -> historyError must clear automatically upon reconnect!
    sockets[0]!.close(1006, "drop")
    await new Promise((r) => setTimeout(r, 15))
    expect(controller.getSnapshot().transportMode).toBe("sse_fallback")
    expect(controller.getSnapshot().historyHydrationState.error).toBeNull()

    // In-flight fetchCursor started on connect must be aborted immediately by dispose()!
    expect(typeof resolveCursorFetch).toBe("function")
    expect(cursorFetchAborted).toBe(false)
    controller.dispose()
    expect(cursorFetchAborted).toBe(true)
  })
})
