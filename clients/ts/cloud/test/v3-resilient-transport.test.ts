import { describe, expect, it } from "bun:test"
import {
  CLOUD_V3_RESILIENT_TRANSPORT_ENV,
  CloudV3FeatureDisabledError,
  computeBackoffWithJitter,
  createCloudClient,
  createCloudV3HomeTransport,
  isCloudV3ResilientTransportEnabled,
  type HomeTailFrame,
  type HomeTailPage,
  type SseTruncatedEvent,
  type TransportMode,
  type WebSocketLike
} from "../src/index.ts"

class FakeWebSocket implements WebSocketLike {
  readyState = 0
  sent: Array<string | Uint8Array> = []
  closedWith: { code?: number; reason?: string } | null = null
  private readonly listeners = new Map<string, Set<(...args: Array<unknown>) => void>>()

  addEventListener(type: "open", listener: () => void): void
  addEventListener(type: "message", listener: (event: { readonly data: unknown }) => void): void
  addEventListener(type: "close", listener: (event: { readonly code?: number; readonly reason?: string }) => void): void
  addEventListener(type: "error", listener: (event?: unknown) => void): void
  addEventListener(type: string, listener: (...args: Array<never>) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener as unknown as (...args: Array<unknown>) => void)
  }

  send(data: string | Uint8Array): void {
    this.sent.push(data)
  }

  close(code?: number, reason?: string): void {
    if (this.readyState >= 2) return
    this.readyState = 3
    this.closedWith = { code, reason }
    this.emit("close", { code: code ?? 1000, reason: reason ?? "" })
  }

  emitOpen(): void {
    this.readyState = 1
    this.emit("open")
  }

  emitMessage(data: unknown): void {
    this.emit("message", { data })
  }

  emitError(err?: unknown): void {
    this.emit("error", err)
  }

  emitClose(code: number, reason = ""): void {
    this.readyState = 3
    this.emit("close", { code, reason })
  }

  private emit(type: string, ...args: Array<unknown>): void {
    for (const fn of this.listeners.get(type) ?? []) {
      fn(...args)
    }
  }
}

interface ControlledSseStream {
  readonly response: Response
  push(text: string): void
  end(): void
  error(err: Error): void
}

function createControlledSseStream(): ControlledSseStream {
  const enc = new TextEncoder()
  let ctrl!: ReadableStreamDefaultController<Uint8Array>
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      ctrl = controller
    }
  })
  return {
    response: new Response(stream, {
      status: 200,
      headers: {
        "content-type": "text/event-stream; charset=utf-8",
        "cache-control": "no-cache, no-store"
      }
    }),
    push: (text) => ctrl.enqueue(enc.encode(text)),
    end: () => {
      try {
        ctrl.close()
      } catch {
        // Already closed.
      }
    },
    error: (err) => {
      try {
        ctrl.error(err)
      } catch {
        // Already closed.
      }
    }
  }
}

function createManualTimers() {
  let nextId = 1
  const scheduled: Array<{ id: number; ms: number; fn: () => void; active: boolean }> = []
  return {
    scheduled,
    setTimer: (fn: () => void, ms: number) => {
      const entry = { id: nextId++, ms, fn, active: true }
      scheduled.push(entry)
      return entry.id as unknown as ReturnType<typeof setTimeout>
    },
    clearTimer: (handle: ReturnType<typeof setTimeout>) => {
      const entry = scheduled.find((item) => item.id === (handle as unknown as number))
      if (entry) entry.active = false
    },
    fireNext: () => {
      const entry = scheduled.find((item) => item.active)
      if (!entry) return false
      entry.active = false
      entry.fn()
      return true
    },
    fireByMinDelay: () => {
      const active = scheduled.filter((item) => item.active).sort((a, b) => a.ms - b.ms)
      const entry = active[0]
      if (!entry) return null
      entry.active = false
      entry.fn()
      return entry.ms
    }
  }
}

async function flushMicrotasks(rounds = 6): Promise<void> {
  for (let i = 0; i < rounds; i += 1) {
    await Promise.resolve()
  }
}

describe("Cloud v3 default-OFF feature gate", () => {
  it("defaults to OFF and requires explicit flag or CLOUD_V3_RESILIENT_TRANSPORT env opt-in", () => {
    expect(isCloudV3ResilientTransportEnabled({ env: {} })).toBe(false)
    expect(isCloudV3ResilientTransportEnabled({ env: { [CLOUD_V3_RESILIENT_TRANSPORT_ENV]: "0" } })).toBe(false)
    expect(isCloudV3ResilientTransportEnabled({ env: { [CLOUD_V3_RESILIENT_TRANSPORT_ENV]: "1" } })).toBe(true)
    expect(isCloudV3ResilientTransportEnabled({ env: { [CLOUD_V3_RESILIENT_TRANSPORT_ENV]: "TRUE" } })).toBe(true)
    // Explicit false always wins over env var.
    expect(
      isCloudV3ResilientTransportEnabled({
        resilientTransportEnabled: false,
        env: { [CLOUD_V3_RESILIENT_TRANSPORT_ENV]: "1" }
      })
    ).toBe(false)

    const client = createCloudClient({
      baseUrl: "https://mux.test",
      token: () => "tok",
      env: {}
    })
    expect(client.resilientTransportEnabled).toBe(false)
    expect(() =>
      client.createHomeV3Transport({
        vmId: "home-01",
        tenantId: "tenant-1",
        fencingEpoch: () => 1
      })
    ).toThrow(CloudV3FeatureDisabledError)

    const optedIn = client.createHomeV3Transport({
      vmId: "home-01",
      tenantId: "tenant-1",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true
    })
    expect(optedIn.resilientEnabled).toBe(true)
    optedIn.close()
  })

  it("does not fall back to SSE or hydrate /tail when resilientTransportEnabled is false", async () => {
    let fetchCalls = 0
    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.test",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      env: {},
      fetch: (async () => {
        fetchCalls += 1
        return new Response("unexpected", { status: 500 })
      }) as unknown as typeof fetch,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("403 corporate proxy")))
        return ws
      }
    })

    expect(transport.resilientEnabled).toBe(false)
    await expect(transport.connect()).rejects.toThrow("WebSocket handshake error")
    expect(fetchCalls).toBe(0)
    transport.close()
  })
})

describe("Cloud v3 corporate-proxy WSS -> SSE + POST fallback & backoff recovery", () => {
  it("hydrates tail first, falls back to SSE with Last-Event-ID on WSS proxy block, handles : keepalive + truncated + POST prompt, and recovers to WSS with exponential backoff + jitter", async () => {
    const timers = createManualTimers()
    const modes: Array<{ mode: TransportMode; reason: string }> = []
    const receivedFrames: Array<{ seq: number; source: "wss" | "sse" }> = []
    const keepalives: Array<string> = []
    const truncatedEvents: Array<SseTruncatedEvent> = []
    const sseLastEventIds: Array<string | undefined> = []
    const rpcPosts: Array<{ key: string; prompt: unknown }> = []

    const sseStreams: Array<ControlledSseStream> = []
    let tailCalls = 0
    let wsAttempts = 0
    const sockets: Array<FakeWebSocket> = []

    const mockFetch = (async (url: string, init?: RequestInit) => {
      const headers = (init?.headers ?? {}) as Record<string, string>
      if (url.includes("/tail")) {
        tailCalls += 1
        const parsed = new URL(url)
        const afterSeq = parsed.searchParams.get("after_seq")
        if (afterSeq === "12") {
          // Gapless catch-up on WSS recovery: seq 13 arrived during switchover, seq 12 already seen.
          const delta: HomeTailPage = {
            ok: true,
            vm_id: "home-01",
            frames: [
              { seq: 13, ts_unix_ms: 1300, event: "chat.delta", payload: { text: "gap-frame-13" } }
            ],
            oldest_seq: 1,
            newest_seq: 13,
            next_after_seq: 13,
            next_before_seq: 13,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 128
          }
          return new Response(JSON.stringify(delta), { status: 200 })
        }
        const hydratedFrames: Array<HomeTailFrame> =
          tailCalls === 1
            ? [
                { seq: 9, ts_unix_ms: 900, event: "chat.delta", payload: { text: "tail-9" } },
                { seq: 10, ts_unix_ms: 1000, event: "chat.delta", payload: { text: "tail-10" } }
              ]
            : [
                { seq: 9, ts_unix_ms: 900, event: "chat.delta", payload: { text: "tail-9" } },
                { seq: 10, ts_unix_ms: 1000, event: "chat.delta", payload: { text: "tail-10" } },
                { seq: 11, ts_unix_ms: 1100, event: "chat.delta", payload: { text: "live-11" } },
                { seq: 12, ts_unix_ms: 1200, event: "chat.delta", payload: { text: "live-12" } }
              ]
        const newest = hydratedFrames[hydratedFrames.length - 1]!.seq
        const initial: HomeTailPage = {
          ok: true,
          vm_id: "home-01",
          frames: hydratedFrames,
          oldest_seq: 1,
          newest_seq: newest,
          next_after_seq: newest,
          next_before_seq: 9,
          has_more_before: true,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 256
        }
        return new Response(JSON.stringify(initial), { status: 200 })
      }

      if (url.includes("/events")) {
        sseLastEventIds.push(headers["last-event-id"])
        expect(headers.authorization).toBe("Bearer tok-proxy")
        expect(headers["x-cmux-tenant-id"]).toBe("tenant-corp")
        expect(headers["x-cmux-fencing-epoch"]).toBe("9")
        const sse = createControlledSseStream()
        sseStreams.push(sse)
        return sse.response
      }

      if (url.includes("/rpc")) {
        const body = JSON.parse(String(init?.body ?? "{}")) as { params: { prompt?: unknown } }
        rpcPosts.push({ key: headers["x-cmux-idempotency-key"]!, prompt: body.params.prompt })
        return new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-01",
            chunks: [{ reply: "ok-over-post" }],
            idempotent_replay: false,
            woke_from_disk: false,
            woke_from_frozen: false
          }),
          { status: 200 }
        )
      }

      return new Response("not found", { status: 404 })
    }) as unknown as typeof fetch

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.corp.test",
      vmId: "home-01",
      tenantId: "tenant-corp",
      token: () => "tok-proxy",
      fencingEpoch: () => 9,
      resilientTransportEnabled: true,
      fetch: mockFetch,
      wsHandshakeTimeoutMs: 1_000,
      wsRecoveryInitialDelayMs: 5_000,
      wsRecoveryMaxDelayMs: 40_000,
      wsRecoveryMultiplier: 2,
      wsRecoveryJitterRatio: 0.2,
      sseKeepaliveTimeoutMs: 30_000,
      sseReconnectInitialDelayMs: 100,
      random: () => 0.75, // Deterministic jitter (+5% over base)
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        wsAttempts += 1
        const ws = new FakeWebSocket()
        sockets.push(ws)
        if (wsAttempts === 1) {
          // Initial connect blocked by TLS-inspecting proxy (403 -> error before open).
          queueMicrotask(() => ws.emitError(new Error("403 Forbidden")))
        } else if (wsAttempts === 2) {
          // First recovery probe still blocked (502 -> close before open).
          queueMicrotask(() => ws.emitClose(1006, "502 Bad Gateway"))
        } else {
          // Second recovery probe succeeds!
          queueMicrotask(() => ws.emitOpen())
        }
        return ws
      },
      onModeChange: (mode, reason) => modes.push({ mode, reason }),
      onFrame: (frame, source) => receivedFrames.push({ seq: frame.seq, source }),
      onKeepalive: (comment) => keepalives.push(comment),
      onTruncated: (evt) => truncatedEvents.push(evt)
    })

    const mode = await transport.connect()
    expect(mode).toBe("sse_fallback")
    expect(tailCalls).toBe(1)
    // SSE stream resumed gaplessly right after hydrated tail newest_seq (10).
    expect(sseLastEventIds).toEqual(["10"])

    // Push split-chunk SSE frame (seq 11) + `: keepalive` comment.
    const sse1 = sseStreams[0]!
    sse1.push("id: 11\nevent: frame\ndata: {\"event\":\"chat.delta\",\"pay")
    sse1.push("load\":{\"text\":\"live-11\"},\"seq\":11,\"ts_unix_ms\":1100}\n\n")
    sse1.push(": keepalive\n\n")
    await flushMicrotasks()

    expect(receivedFrames).toEqual([{ seq: 11, source: "sse" }])
    expect(keepalives).toEqual(["keepalive"])
    expect(transport.lastSeenSeq).toBe(11)

    // Outbound prompt dispatches cleanly over POST /v1/homes/{vm_id}/rpc while in SSE fallback.
    const rpcReply = await transport.sendPrompt({ clientMsgId: "msg-sse-1", prompt: "hello behind proxy" })
    expect(rpcReply.ok).toBe(true)
    expect(rpcPosts).toEqual([{ key: "msg-sse-1", prompt: "hello behind proxy" }])

    // Verify first recovery probe delay = 5000 * (1 - 0.1 + 0.75 * 0.2) = 5250ms.
    const expectedDelay0 = computeBackoffWithJitter(0, 5_000, 40_000, 2, 0.2, () => 0.75)
    expect(expectedDelay0).toBe(5_250)
    const probe0 = timers.scheduled.find((t) => t.active && t.ms === 5_250)
    expect(probe0).toBeDefined()

    // Trigger probe #1 -> fails (502), SSE remains live & uninterrupted, schedules probe #2 at 10500ms!
    probe0!.active = false
    probe0!.fn()
    await flushMicrotasks()
    expect(transport.mode).toBe("sse_fallback")
    const expectedDelay1 = computeBackoffWithJitter(1, 5_000, 40_000, 2, 0.2, () => 0.75)
    expect(expectedDelay1).toBe(10_500)
    const probe1 = timers.scheduled.find((t) => t.active && t.ms === 10_500)
    expect(probe1).toBeDefined()

    // Simulate corporate proxy idle disconnect on SSE -> auto reconnects with Last-Event-ID: 11!
    sse1.end()
    await flushMicrotasks()
    expect(transport.mode).toBe("reconnecting")
    const reconnectTimer = timers.scheduled.find((t) => t.active && t.ms < 1_000)
    expect(reconnectTimer).toBeDefined()
    reconnectTimer!.active = false
    reconnectTimer!.fn()
    await flushMicrotasks()

    expect(transport.mode).toBe("sse_fallback")
    expect(sseLastEventIds).toEqual(["10", "11"])

    // Push frame 12 + event: truncated on the resumed SSE stream.
    const sse2 = sseStreams[1]!
    sse2.push('id: 12\nevent: frame\ndata: {"event":"chat.delta","payload":{"text":"live-12"},"seq":12,"ts_unix_ms":1200}\n\n')
    sse2.push('event: truncated\ndata: {"newest_seq":12,"oldest_seq":8,"requested_after_seq":1,"vm_id":"home-01"}\n\n')
    await flushMicrotasks()

    expect(receivedFrames).toEqual([
      { seq: 11, source: "sse" },
      { seq: 12, source: "sse" }
    ])
    expect(truncatedEvents).toHaveLength(1)
    expect(tailCalls).toBe(2) // Truncation triggered automatic tail re-hydration!

    // Trigger recovery probe #2 -> succeeds, promotes seamlessly to WSS and catches up seq 13!
    probe1!.active = false
    probe1!.fn()
    await flushMicrotasks(10)

    expect(transport.mode).toBe("wss")
    expect(receivedFrames).toEqual([
      { seq: 11, source: "sse" },
      { seq: 12, source: "sse" },
      { seq: 13, source: "wss" }
    ])

    // Live WSS frame (seq 14) arrives cleanly; duplicate seq 13 is deduplicated.
    const activeWs = sockets[sockets.length - 1]!
    activeWs.emitMessage(JSON.stringify({ seq: 13, ts_unix_ms: 1300, event: "chat.delta", payload: { text: "dup" } }))
    activeWs.emitMessage(JSON.stringify({ seq: 14, ts_unix_ms: 1400, event: "chat.delta", payload: { text: "ws-14" } }))
    expect(receivedFrames).toEqual([
      { seq: 11, source: "sse" },
      { seq: 12, source: "sse" },
      { seq: 13, source: "wss" },
      { seq: 14, source: "wss" }
    ])
    expect(modes.map((m) => m.mode)).toEqual(["connecting", "sse_fallback", "reconnecting", "sse_fallback", "wss"])

    transport.close()
    expect(transport.mode).toBe("closed")
  })

  it("falls back to SSE automatically when WSS handshake hangs past wsHandshakeTimeoutMs", async () => {
    const timers = createManualTimers()
    const sse = createControlledSseStream()

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.hotel.test",
      vmId: "home-02",
      tenantId: "tenant-hotel",
      token: () => "tok-hotel",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      wsHandshakeTimeoutMs: 1_500,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => new FakeWebSocket(), // Never opens or errors (captive portal blackhole)
      fetch: (async (url: string) => {
        if (url.includes("/events")) return sse.response
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch
    })

    const connectPromise = transport.connect()
    await flushMicrotasks()
    const handshakeTimer = timers.scheduled.find((t) => t.active && t.ms === 1_500)
    expect(handshakeTimer).toBeDefined()
    handshakeTimer!.active = false
    handshakeTimer!.fn()

    const mode = await connectPromise
    expect(mode).toBe("sse_fallback")
    transport.close()
  })

  it("resets SSE watchdog on : keepalive, reconnects with Last-Event-ID on silent stall, and fails closed on 409 stale epoch", async () => {
    const timers = createManualTimers()
    const sseStreams: Array<ControlledSseStream> = []
    const lastEventIds: Array<string | undefined> = []
    const staleErrors: Array<Error> = []
    let eventRequests = 0

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.corp.test",
      vmId: "home-03",
      tenantId: "tenant-corp",
      token: () => "tok-corp",
      fencingEpoch: () => 4,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseKeepaliveTimeoutMs: 45_000,
      sseReconnectInitialDelayMs: 200,
      wsRecoveryInitialDelayMs: 60_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("403")))
        return ws
      },
      fetch: (async (url: string, init?: RequestInit) => {
        if (url.includes("/events")) {
          eventRequests += 1
          const headers = (init?.headers ?? {}) as Record<string, string>
          lastEventIds.push(headers["last-event-id"])
          if (eventRequests === 2) {
            return new Response(JSON.stringify({ error: "stale_fencing_epoch" }), {
              status: 409,
              headers: { "content-type": "application/json" }
            })
          }
          const sse = createControlledSseStream()
          sseStreams.push(sse)
          return sse.response
        }
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onFencingEpochStale: (err) => staleErrors.push(err)
    })

    expect(await transport.connect()).toBe("sse_fallback")
    const sse1 = sseStreams[0]!
    const initialWatchdog = timers.scheduled.find((t) => t.active && t.ms === 45_000)
    expect(initialWatchdog).toBeDefined()

    // Receiving `: keepalive` resets the watchdog timer cleanly.
    sse1.push('id: 5\nevent: frame\ndata: {"event":"chat.delta","payload":{"t":"a"},"seq":5,"ts_unix_ms":500}\n\n')
    sse1.push(": keepalive\n\n")
    await flushMicrotasks()
    expect(initialWatchdog!.active).toBe(false)

    // Firing the refreshed watchdog aborts the stalled SSE stream and schedules reconnect.
    const refreshedWatchdog = timers.scheduled.find((t) => t.active && t.ms === 45_000)
    expect(refreshedWatchdog).toBeDefined()
    refreshedWatchdog!.active = false
    refreshedWatchdog!.fn()
    await flushMicrotasks()

    expect(transport.mode).toBe("reconnecting")
    const reconnectTimer = timers.scheduled.find((t) => t.active && t.ms === 200)
    expect(reconnectTimer).toBeDefined()
    reconnectTimer!.active = false
    reconnectTimer!.fn()
    await flushMicrotasks(10)

    // Second SSE connect passed Last-Event-ID: 5 and failed closed on 409 stale_fencing_epoch.
    expect(lastEventIds).toEqual([undefined, "5"])
    expect(staleErrors).toHaveLength(1)
    expect(transport.mode).toBe("closed")
    transport.close()
  })
})
