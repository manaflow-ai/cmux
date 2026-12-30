import { describe, expect, it } from "bun:test"
import {
  CaptivePortalError,
  CLOUD_V3_RESILIENT_TRANSPORT_ENV,
  CloudV3FeatureDisabledError,
  CloudV3HttpError,
  computeBackoffWithJitter,
  createCloudClient,
  createCloudV3HomeTransport,
  isCloudV3ResilientTransportEnabled,
  isValidV3Id,
  openSseEventStream,
  SseBufferOverflowError,
  SseStreamParser,
  SseStreamTimeoutError,
  StaleFencingEpochError,
  type CaptivePortalInfo,
  type HomeTailFrame,
  type HomeTailPage,
  type SseRawEvent,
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

  removeEventListener(type: string, listener: (...args: Array<never>) => void): void {
    this.listeners.get(type)?.delete(listener as unknown as (...args: Array<unknown>) => void)
  }

  listenerCount(type?: string): number {
    if (type !== undefined) {
      return this.listeners.get(type)?.size ?? 0
    }
    let total = 0
    for (const set of this.listeners.values()) total += set.size
    return total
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
    expect(timers.scheduled.filter((t) => t.active)).toHaveLength(0)
    transport.close()
  })

  it("recovers from active WSS disconnect during transient SSE outage instead of wedging in wss mode", async () => {
    const timers = createManualTimers()
    const sockets: Array<FakeWebSocket> = []
    const errors: Array<Error> = []
    const received: Array<{ seq: number; source: "wss" | "sse" }> = []
    let sseCalls = 0
    const sseStreams: Array<ControlledSseStream> = []

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.outage.test",
      vmId: "home-outage",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 2,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 300,
      wsRecoveryInitialDelayMs: 10_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        sockets.push(ws)
        if (sockets.length === 1) {
          queueMicrotask(() => ws.emitOpen())
        } else {
          queueMicrotask(() => ws.emitError(new Error("still down")))
        }
        return ws
      },
      fetch: (async (url: string) => {
        if (url.includes("/events")) {
          sseCalls += 1
          if (sseCalls === 1) {
            return new Response(JSON.stringify({ error: "service_unavailable" }), { status: 503 })
          }
          const sse = createControlledSseStream()
          sseStreams.push(sse)
          return sse.response
        }
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onError: (err) => errors.push(err),
      onFrame: (frame, source) => received.push({ seq: frame.seq, source })
    })

    // Single-flight connect() guard: concurrent connect() calls only dial 1 socket.
    const [m1, m2] = await Promise.all([transport.connect(), transport.connect()])
    expect(m1).toBe("wss")
    expect(m2).toBe("wss")
    expect(sockets).toHaveLength(1)

    // Active WSS drops while SSE endpoint is transiently returning 503.
    sockets[0]!.emitClose(1006, "network_drop")
    await flushMicrotasks(10)

    // Must NOT stay wedged in "wss" with zero timers!
    expect(transport.mode).toBe("reconnecting")
    expect(errors).toHaveLength(1)
    expect(errors[0]).toBeInstanceOf(CloudV3HttpError)
    const sseRetryTimer = timers.scheduled.find((t) => t.active && t.ms === 300)
    const wsProbeTimer = timers.scheduled.find((t) => t.active && t.ms === 10_000)
    expect(sseRetryTimer).toBeDefined()
    expect(wsProbeTimer).toBeDefined()

    // SSE reconnect succeeds once outage clears.
    sseRetryTimer!.active = false
    sseRetryTimer!.fn()
    await flushMicrotasks(10)

    expect(transport.mode).toBe("sse_fallback")
    sseStreams[0]!.push('id: 4\nevent: frame\ndata: {"seq":4,"ts_unix_ms":400,"event":"chat.delta","payload":{"ok":true}}\n\n')
    await flushMicrotasks()
    expect(received).toEqual([{ seq: 4, source: "sse" }])

    transport.close()
    expect(timers.scheduled.filter((t) => t.active)).toHaveLength(0)
  })

  it("handles initial connect() SSE transient failure and fails closed on WSS->SSE 409 stale_fencing_epoch", async () => {
    // 1. Initial connect: WSS blocked + SSE 503 -> transitions to reconnecting with timers (never wedged in connecting).
    const timers1 = createManualTimers()
    const errs1: Array<Error> = []
    const t1 = createCloudV3HomeTransport({
      baseUrl: "https://mux.outage.test",
      vmId: "home-init-outage",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 250,
      wsRecoveryInitialDelayMs: 5_000,
      random: () => 0.5,
      setTimer: timers1.setTimer,
      clearTimer: timers1.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("403")))
        return ws
      },
      fetch: (async () => new Response(JSON.stringify({ error: "bad_gateway" }), { status: 502 })) as unknown as typeof fetch,
      onError: (err) => errs1.push(err)
    })

    const mode1 = await t1.connect()
    expect(mode1).toBe("reconnecting")
    expect(errs1).toHaveLength(1)
    expect(timers1.scheduled.some((t) => t.active && t.ms === 250)).toBe(true)
    expect(timers1.scheduled.some((t) => t.active && t.ms === 5_000)).toBe(true)
    t1.close()
    expect(timers1.scheduled.filter((t) => t.active)).toHaveLength(0)

    // 2. Active WSS drop -> SSE 409 stale_fencing_epoch -> fails closed with zero timers.
    const timers2 = createManualTimers()
    const stale2: Array<StaleFencingEpochError> = []
    const errs2: Array<Error> = []
    let ws2!: FakeWebSocket
    const t2 = createCloudV3HomeTransport({
      baseUrl: "https://mux.outage.test",
      vmId: "home-stale-drop",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 3,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      setTimer: timers2.setTimer,
      clearTimer: timers2.clearTimer,
      createWebSocket: () => {
        ws2 = new FakeWebSocket()
        queueMicrotask(() => ws2.emitOpen())
        return ws2
      },
      fetch: (async () =>
        new Response(JSON.stringify({ error: "stale_fencing_epoch" }), { status: 409 })) as unknown as typeof fetch,
      onFencingEpochStale: (err) => stale2.push(err),
      onError: (err) => errs2.push(err)
    })

    expect(await t2.connect()).toBe("wss")
    ws2.emitClose(1006, "dropped")
    await flushMicrotasks(10)

    expect(t2.mode).toBe("closed")
    expect(stale2).toHaveLength(1)
    expect(errs2).toHaveLength(1)
    expect(timers2.scheduled.filter((t) => t.active)).toHaveLength(0)
  })

  it("performs gapless multi-page catch-up on WSS recovery and buffers early WS frames without drops", async () => {
    const timers = createManualTimers()
    const sseStreams: Array<ControlledSseStream> = []
    const afterSeqQueries: Array<string | null> = []
    const received: Array<{ seq: number; source: "wss" | "sse" }> = []
    let wsAttempts = 0
    let releasePage1!: () => void
    const page1Gate = new Promise<void>((resolve) => {
      releasePage1 = resolve
    })
    const sockets: Array<FakeWebSocket> = []

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.catchup.test",
      vmId: "home-catchup",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      tailLimit: 2,
      wsRecoveryInitialDelayMs: 1_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        wsAttempts += 1
        const ws = new FakeWebSocket()
        sockets.push(ws)
        if (wsAttempts === 1) {
          queueMicrotask(() => ws.emitError(new Error("blocked")))
        } else {
          queueMicrotask(() => ws.emitOpen())
        }
        return ws
      },
      fetch: (async (url: string) => {
        if (url.includes("/events")) {
          const sse = createControlledSseStream()
          sseStreams.push(sse)
          return sse.response
        }
        if (url.includes("/tail")) {
          const parsed = new URL(url)
          const afterSeq = parsed.searchParams.get("after_seq")
          afterSeqQueries.push(afterSeq)
          if (afterSeq === "12") {
            await page1Gate
            const page1: HomeTailPage = {
              ok: true,
              vm_id: "home-catchup",
              frames: [
                { seq: 13, ts_unix_ms: 1300, event: "chat.delta", payload: { text: "13" } },
                { seq: 14, ts_unix_ms: 1400, event: "chat.delta", payload: { text: "14" } }
              ],
              oldest_seq: 1,
              newest_seq: 16,
              next_after_seq: 14,
              next_before_seq: 13,
              has_more_before: true,
              has_more_after: true,
              truncated: false,
              buffer_bytes: 256
            }
            return new Response(JSON.stringify(page1), { status: 200 })
          }
          if (afterSeq === "14") {
            const page2: HomeTailPage = {
              ok: true,
              vm_id: "home-catchup",
              frames: [
                { seq: 15, ts_unix_ms: 1500, event: "chat.delta", payload: { text: "15" } },
                { seq: 16, ts_unix_ms: 1600, event: "chat.delta", payload: { text: "16" } }
              ],
              oldest_seq: 1,
              newest_seq: 16,
              next_after_seq: 16,
              next_before_seq: 15,
              has_more_before: true,
              has_more_after: false,
              truncated: false,
              buffer_bytes: 256
            }
            return new Response(JSON.stringify(page2), { status: 200 })
          }
        }
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onFrame: (frame, source) => received.push({ seq: frame.seq, source })
    })

    expect(await transport.connect()).toBe("sse_fallback")
    sseStreams[0]!.push('id: 12\nevent: frame\ndata: {"seq":12,"ts_unix_ms":1200,"event":"chat.delta","payload":{"text":"12"}}\n\n')
    await flushMicrotasks()
    expect(transport.lastSeenSeq).toBe(12)

    // Trigger WSS recovery probe -> WS opens and immediately pushes early frames 16 (dup) and 17 BEFORE catch-up resolves.
    const probeTimer = timers.scheduled.find((t) => t.active && t.ms === 1_000)
    expect(probeTimer).toBeDefined()
    probeTimer!.active = false
    probeTimer!.fn()
    await flushMicrotasks(6)

    expect(transport.mode).toBe("wss")
    const recoveredWs = sockets[1]!
    recoveredWs.emitMessage(JSON.stringify({ seq: 17, ts_unix_ms: 1700, event: "chat.delta", payload: { text: "17" } }))
    recoveredWs.emitMessage(JSON.stringify({ seq: 16, ts_unix_ms: 1600, event: "chat.delta", payload: { text: "16-dup" } }))
    // Early WS frames must stay buffered until catch-up finishes so lastSeenSeq doesn't jump ahead!
    expect(transport.lastSeenSeq).toBe(12)

    releasePage1()
    await flushMicrotasks(14)

    expect(afterSeqQueries).toEqual(["12", "14"])
    expect(received).toEqual([
      { seq: 12, source: "sse" },
      { seq: 13, source: "wss" },
      { seq: 14, source: "wss" },
      { seq: 15, source: "wss" },
      { seq: 16, source: "wss" },
      { seq: 17, source: "wss" }
    ])
    expect(transport.lastSeenSeq).toBe(17)
    transport.close()
  })

  it("cleans up WS listeners, handshake timers, and in-flight SSE header fetches immediately on close() and times out blackholed SSE headers", async () => {
    // 1. close() during hanging WS handshake cancels timer, closes socket, and removes all WS listeners.
    const timers1 = createManualTimers()
    let pendingWs!: FakeWebSocket
    const t1 = createCloudV3HomeTransport({
      baseUrl: "https://mux.leak.test",
      vmId: "home-leak-1",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      wsHandshakeTimeoutMs: 3_000,
      setTimer: timers1.setTimer,
      clearTimer: timers1.clearTimer,
      createWebSocket: () => {
        pendingWs = new FakeWebSocket()
        return pendingWs
      }
    })

    const connectP1 = t1.connect()
    await flushMicrotasks()
    expect(pendingWs.listenerCount()).toBe(3) // open, error, close
    expect(timers1.scheduled.filter((t) => t.active)).toHaveLength(1)

    t1.close()
    expect(await connectP1).toBe("closed")
    expect(pendingWs.listenerCount()).toBe(0)
    expect(pendingWs.closedWith).not.toBeNull()
    expect(timers1.scheduled.filter((t) => t.active)).toHaveLength(0)

    // 2. Active WS listeners are removed cleanly on close().
    let activeWs!: FakeWebSocket
    const t2 = createCloudV3HomeTransport({
      baseUrl: "https://mux.leak.test",
      vmId: "home-leak-2",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      createWebSocket: () => {
        activeWs = new FakeWebSocket()
        queueMicrotask(() => activeWs.emitOpen())
        return activeWs
      }
    })
    expect(await t2.connect()).toBe("wss")
    expect(activeWs.listenerCount("open")).toBe(0)
    expect(activeWs.listenerCount("error")).toBe(0)
    expect(activeWs.listenerCount("message")).toBe(1)
    expect(activeWs.listenerCount("close")).toBe(1)
    t2.close()
    expect(activeWs.listenerCount()).toBe(0)

    // 3. close() during in-flight SSE header fetch immediately aborts fetch signal and clears header watchdog.
    const timers3 = createManualTimers()
    let sseFetchSignal: AbortSignal | undefined
    const t3 = createCloudV3HomeTransport({
      baseUrl: "https://mux.leak.test",
      vmId: "home-leak-3",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseConnectTimeoutMs: 5_000,
      setTimer: timers3.setTimer,
      clearTimer: timers3.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("403")))
        return ws
      },
      fetch: ((_url: string, init?: RequestInit) => {
        sseFetchSignal = init?.signal ?? undefined
        return new Promise<Response>((_resolve, reject) => {
          init?.signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true })
        })
      }) as unknown as typeof fetch
    })

    const connectP3 = t3.connect()
    await flushMicrotasks(8)
    expect(sseFetchSignal).toBeDefined()
    expect(sseFetchSignal!.aborted).toBe(false)
    expect(timers3.scheduled.some((t) => t.active && t.ms === 5_000)).toBe(true)

    t3.close()
    expect(await connectP3).toBe("closed")
    expect(sseFetchSignal!.aborted).toBe(true)
    expect(timers3.scheduled.filter((t) => t.active)).toHaveLength(0)

    // 4. Blackholed SSE header fetch trips connectTimeoutMs watchdog (SseStreamTimeoutError) and never hangs forever.
    const timers4 = createManualTimers()
    const sseOpenP = openSseEventStream(
      {
        baseUrl: "https://mux.leak.test",
        vmId: "home-leak-4",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1,
        fetch: ((_url: string, init?: RequestInit) =>
          new Promise<Response>((_resolve, reject) => {
            init?.signal?.addEventListener("abort", () => reject(init.signal?.reason ?? new Error("aborted")), { once: true })
          })) as unknown as typeof fetch
      },
      {
        connectTimeoutMs: 1_200,
        setTimer: timers4.setTimer,
        clearTimer: timers4.clearTimer,
        onFrame: () => {}
      }
    )
    await flushMicrotasks()
    const connectWatchdog = timers4.scheduled.find((t) => t.active && t.ms === 1_200)
    expect(connectWatchdog).toBeDefined()
    connectWatchdog!.active = false
    connectWatchdog!.fn()
    await expect(sseOpenP).rejects.toBeInstanceOf(SseStreamTimeoutError)
    expect(timers4.scheduled.filter((t) => t.active)).toHaveLength(0)
  })

  it("aborts and ignores in-flight SSE dial (both resolve and reject) when runWsRecoveryProbe promotes to wss during reconnecting", async () => {
    // Subcase A: in-flight SSE fetch ignores AbortSignal and resolves AFTER WSS recovery already promoted to "wss".
    const timersA = createManualTimers()
    const errorsA: Array<Error> = []
    const receivedA: Array<{ seq: number; source: "wss" | "sse" }> = []
    let sseCallA = 0
    let wsCallA = 0
    let dialSignalA: AbortSignal | undefined
    let resolveLateSseA!: (res: Response) => void
    const lateSseA = createControlledSseStream()

    const tA = createCloudV3HomeTransport({
      baseUrl: "https://mux.race.test",
      vmId: "home-race-a",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 200,
      wsRecoveryInitialDelayMs: 1_000,
      random: () => 0.5,
      setTimer: timersA.setTimer,
      clearTimer: timersA.clearTimer,
      createWebSocket: () => {
        wsCallA += 1
        const ws = new FakeWebSocket()
        if (wsCallA === 1) {
          queueMicrotask(() => ws.emitError(new Error("initial blocked")))
        } else {
          queueMicrotask(() => ws.emitOpen())
        }
        return ws
      },
      fetch: ((url: string, init?: RequestInit) => {
        if (url.includes("/events")) {
          sseCallA += 1
          if (sseCallA === 1) {
            return Promise.resolve(new Response(JSON.stringify({ error: "unavailable" }), { status: 503 }))
          }
          dialSignalA = init?.signal ?? undefined
          // Deliberately ignore abort signal and resolve late with 200 SSE stream after WSS wins!
          return new Promise<Response>((resolve) => {
            resolveLateSseA = resolve
          })
        }
        return Promise.resolve(new Response("not found", { status: 404 }))
      }) as unknown as typeof fetch,
      onError: (err) => errorsA.push(err),
      onFrame: (frame, source) => receivedA.push({ seq: frame.seq, source })
    })

    expect(await tA.connect()).toBe("reconnecting")
    expect(errorsA).toHaveLength(1)

    // Fire SSE reconnect timer -> SSE dial #2 is now in flight.
    const sseTimerA = timersA.scheduled.find((t) => t.active && t.ms === 200)
    expect(sseTimerA).toBeDefined()
    sseTimerA!.active = false
    sseTimerA!.fn()
    await flushMicrotasks(6)
    expect(dialSignalA).toBeDefined()
    expect(dialSignalA!.aborted).toBe(false)

    // While SSE dial #2 is in flight, WSS recovery probe succeeds and promotes to "wss"!
    const wsProbeA = timersA.scheduled.find((t) => t.active && t.ms === 1_000)
    expect(wsProbeA).toBeDefined()
    wsProbeA!.active = false
    wsProbeA!.fn()
    await flushMicrotasks(8)

    expect(tA.mode).toBe("wss")
    expect(dialSignalA!.aborted).toBe(true)

    // Now the late SSE dial resolves anyway -> must close the stale stream, keep mode "wss", and schedule zero timers!
    resolveLateSseA(lateSseA.response)
    await flushMicrotasks(10)

    expect(tA.mode).toBe("wss")
    expect(errorsA).toHaveLength(1) // No spurious error from aborted/superseded SSE dial.
    expect(timersA.scheduled.filter((t) => t.active)).toHaveLength(0)
    lateSseA.push('id: 99\nevent: frame\ndata: {"seq":99,"ts_unix_ms":9900,"event":"chat.delta","payload":{}}\n\n')
    await flushMicrotasks()
    expect(receivedA).toEqual([])
    tA.close()

    // Subcase B: in-flight SSE fetch rejects with a 503 / network error AFTER WSS recovery already promoted to "wss".
    const timersB = createManualTimers()
    const errorsB: Array<Error> = []
    let sseCallB = 0
    let wsCallB = 0
    let dialSignalB: AbortSignal | undefined
    let rejectLateSseB!: (err: Error) => void

    const tB = createCloudV3HomeTransport({
      baseUrl: "https://mux.race.test",
      vmId: "home-race-b",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 200,
      wsRecoveryInitialDelayMs: 1_000,
      random: () => 0.5,
      setTimer: timersB.setTimer,
      clearTimer: timersB.clearTimer,
      createWebSocket: () => {
        wsCallB += 1
        const ws = new FakeWebSocket()
        if (wsCallB === 1) {
          queueMicrotask(() => ws.emitError(new Error("initial blocked")))
        } else {
          queueMicrotask(() => ws.emitOpen())
        }
        return ws
      },
      fetch: ((url: string, init?: RequestInit) => {
        if (url.includes("/events")) {
          sseCallB += 1
          if (sseCallB === 1) {
            return Promise.resolve(new Response(JSON.stringify({ error: "unavailable" }), { status: 503 }))
          }
          dialSignalB = init?.signal ?? undefined
          return new Promise<Response>((_resolve, reject) => {
            rejectLateSseB = reject
          })
        }
        return Promise.resolve(new Response("not found", { status: 404 }))
      }) as unknown as typeof fetch,
      onError: (err) => errorsB.push(err)
    })

    expect(await tB.connect()).toBe("reconnecting")
    expect(errorsB).toHaveLength(1)

    const sseTimerB = timersB.scheduled.find((t) => t.active && t.ms === 200)
    sseTimerB!.active = false
    sseTimerB!.fn()
    await flushMicrotasks(6)
    expect(dialSignalB!.aborted).toBe(false)

    const wsProbeB = timersB.scheduled.find((t) => t.active && t.ms === 1_000)
    wsProbeB!.active = false
    wsProbeB!.fn()
    await flushMicrotasks(8)

    expect(tB.mode).toBe("wss")
    expect(dialSignalB!.aborted).toBe(true)

    // Late rejection from stale SSE dial must NOT regress "wss" to "reconnecting" or arm timers!
    rejectLateSseB(new Error("ECONNRESET"))
    await flushMicrotasks(10)

    expect(tB.mode).toBe("wss")
    expect(errorsB).toHaveLength(1)
    expect(timersB.scheduled.filter((t) => t.active)).toHaveLength(0)
    tB.close()
  })

  it("delivers eagerly-enqueued first SSE chunk (frame + truncated) without dropping before activeSse assignment", async () => {
    const enc = new TextEncoder()
    const received: Array<{ seq: number; source: "wss" | "sse" }> = []
    const truncated: Array<SseTruncatedEvent> = []
    let tailHydrateCalls = 0

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.eager.test",
      vmId: "home-eager",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("403 proxy")))
        return ws
      },
      fetch: (async (url: string) => {
        if (url.includes("/events")) {
          // Synchronously enqueue initial replay frame + truncated event inside start(controller).
          const eagerStream = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(
                enc.encode(
                  'id: 1\nevent: frame\ndata: {"seq":1,"ts_unix_ms":100,"event":"chat.delta","payload":{"text":"eager-1"}}\n\n' +
                    'event: truncated\ndata: {"vm_id":"home-eager","requested_after_seq":0,"oldest_seq":1,"newest_seq":1}\n\n'
                )
              )
            }
          })
          return new Response(eagerStream, {
            status: 200,
            headers: { "content-type": "text/event-stream; charset=utf-8" }
          })
        }
        if (url.includes("/tail")) {
          tailHydrateCalls += 1
          const page: HomeTailPage = {
            ok: true,
            vm_id: "home-eager",
            frames: [{ seq: 1, ts_unix_ms: 100, event: "chat.delta", payload: { text: "eager-1" } }],
            oldest_seq: 1,
            newest_seq: 1,
            next_after_seq: 1,
            next_before_seq: null,
            has_more_before: false,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 64
          }
          return new Response(JSON.stringify(page), { status: 200 })
        }
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onFrame: (frame, source) => received.push({ seq: frame.seq, source }),
      onTruncated: (evt) => truncated.push(evt)
    })

    expect(await transport.connect()).toBe("sse_fallback")
    await flushMicrotasks(10)

    expect(received).toEqual([{ seq: 1, source: "sse" }])
    expect(truncated).toHaveLength(1)
    expect(tailHydrateCalls).toBe(1)
    expect(transport.lastSeenSeq).toBe(1)
    transport.close()
  })

  it("clears captive_portal timers and snapshot state cleanly on close() without firing onCaptivePortalCleared", async () => {
    const timers = createManualTimers()
    const portals: Array<CaptivePortalInfo> = []
    let clearedCalls = 0

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.portal-close.test",
      vmId: "home-portal-close",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 300,
      wsRecoveryInitialDelayMs: 5_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("blocked")))
        return ws
      },
      fetch: (async () =>
        new Response("<html><body>Hotel Login</body></html>", {
          status: 511,
          headers: { "content-type": "text/html" }
        })) as unknown as typeof fetch,
      onCaptivePortal: (info) => portals.push(info),
      onCaptivePortalCleared: () => {
        clearedCalls += 1
      }
    })

    expect(await transport.connect()).toBe("captive_portal")
    expect(portals).toHaveLength(1)
    expect(transport.captivePortalInfo?.reason).toBe("http_511")
    expect(timers.scheduled.filter((t) => t.active)).toHaveLength(2)

    // Re-entrant connect() while in captive_portal returns current mode without spawning extra timers.
    expect(await transport.connect()).toBe("captive_portal")
    expect(timers.scheduled.filter((t) => t.active)).toHaveLength(2)

    transport.close()
    expect(transport.mode).toBe("closed")
    expect(transport.captivePortalInfo).toBeNull()
    expect(transport.getSnapshot().captivePortal).toBeNull()
    expect(clearedCalls).toBe(0)
    expect(timers.scheduled.filter((t) => t.active)).toHaveLength(0)

    // Verify openSseEventStream throws CaptivePortalError directly on 511 as well.
    await expect(
      openSseEventStream(
        {
          baseUrl: "https://mux.portal-close.test",
          vmId: "home-portal-close",
          tenantId: "tenant-1",
          token: () => "tok",
          fencingEpoch: () => 1,
          fetch: (async () => new Response("<html>Login</html>", { status: 511 })) as unknown as typeof fetch
        },
        { onFrame: () => {} }
      )
    ).rejects.toBeInstanceOf(CaptivePortalError)
  })
})

describe("Cloud v3 security & SSE parser hardening", () => {
  it("rejects path-dot segments ('.', '..', '...') in isValidV3Id and transport constructors", () => {
    expect(isValidV3Id(".")).toBe(false)
    expect(isValidV3Id("..")).toBe(false)
    expect(isValidV3Id("...")).toBe(false)
    expect(isValidV3Id("home-01.v3")).toBe(true)
    expect(isValidV3Id("a..b")).toBe(true)

    expect(() =>
      createCloudV3HomeTransport({
        baseUrl: "https://mux.test",
        vmId: "..",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1
      })
    ).toThrow(RangeError)

    expect(() =>
      createCloudV3HomeTransport({
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: ".",
        token: () => "tok",
        fencingEpoch: () => 1
      })
    ).toThrow(RangeError)
  })

  it("does not dispatch unterminated SSE events on EOF without blank line and enforces maxBufferBytes", () => {
    const events: Array<SseRawEvent> = []
    const parser = new SseStreamParser({
      maxBufferBytes: 64,
      onEvent: (ev) => events.push(ev)
    })

    // Complete event terminated by blank line IS dispatched.
    parser.feed('event: frame\ndata: {"seq":1}\n\n')
    expect(events).toHaveLength(1)

    // Unterminated trailing event (no blank line before EOF) MUST NOT be dispatched on flush().
    parser.feed('event: frame\ndata: {"seq":2}\n')
    parser.flush()
    expect(events).toHaveLength(1)

    // Bare-CR terminated blank line (\r\r) held at chunk boundary IS dispatched on flush().
    parser.feed('data: {"seq":3}\r\r')
    parser.flush()
    expect(events).toHaveLength(2)
    expect(events[1]!.data).toBe('{"seq":3}')

    // Newline-free stream exceeding maxBufferBytes throws SseBufferOverflowError.
    const bounded = new SseStreamParser({
      maxBufferBytes: 32,
      onEvent: () => {}
    })
    bounded.feed("data: 1234567890")
    expect(() => bounded.feed("12345678901234567890")).toThrow(SseBufferOverflowError)

    // Multi-line unterminated data exceeding maxBufferBytes throws SseBufferOverflowError.
    const boundedMulti = new SseStreamParser({
      maxBufferBytes: 20,
      onEvent: () => {}
    })
    boundedMulti.feed("data: 1234567890\n")
    expect(() => boundedMulti.feed("data: 1234567890\n")).toThrow(SseBufferOverflowError)
  })
})
