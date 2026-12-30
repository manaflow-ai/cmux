import { describe, expect, it } from "bun:test"
import {
  CaptivePortalError,
  CloudHttpError,
  CloudV3HttpError,
  createCloudClient,
  createCloudV3HomeTransport,
  detectCaptivePortalFromNonJsonBody,
  IdempotencyConflictError,
  inspectResponseForCaptivePortal,
  isCaptivePortalError,
  looksLikeHtml,
  openSseEventStream,
  PromptOutbox,
  ReadCursorSync,
  readJsonResponseOrThrowCaptivePortal,
  sanitizePortalUrl,
  SseStreamTimeoutError,
  StaleFencingEpochError,
  TailReplayClient,
  type CaptivePortalInfo,
  type HomeTailPage,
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

function createControlledSseStream() {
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
        "cache-control": "no-cache"
      }
    }),
    push: (text: string) => ctrl.enqueue(enc.encode(text)),
    end: () => {
      try {
        ctrl.close()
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
    }
  }
}

async function flushMicrotasks(rounds = 10): Promise<void> {
  for (let i = 0; i < rounds; i += 1) {
    await Promise.resolve()
  }
}

describe("Cloud v3 captive-portal & corporate-proxy resilience", () => {
  it("handles 511 Network Authentication Required: enters captive_portal, preserves outbox & cursor, and auto-recovers + flushes once portal clears", async () => {
    const timers = createManualTimers()
    const modes: Array<{ mode: TransportMode; reason: string }> = []
    const portalEvents: Array<CaptivePortalInfo> = []
    let portalClearedCount = 0
    const staleEvents: Array<Error> = []
    const genericErrors: Array<Error> = []
    const deliveredRpc: Array<{ key: string; hash: string; prompt: unknown }> = []
    const deliveredCursors: Array<number> = []
    const receivedFrames: Array<{ seq: number; source: "wss" | "sse" }> = []
    const sseLastEventIds: Array<string | undefined> = []

    let portalActive = true
    let wsAttempts = 0
    const sseStreams: Array<ReturnType<typeof createControlledSseStream>> = []

    const mockFetch = (async (url: string, init?: RequestInit) => {
      // Every v3 HTTP call must disable automatic redirect following so bearer tokens never leak.
      expect(init?.redirect).toBe("manual")

      if (portalActive) {
        return new Response(
          "<html><head><title>Marriott Wi-Fi Sign-In</title></head><body>Please sign in</body></html>",
          {
            status: 511,
            headers: {
              "content-type": "text/html; charset=utf-8",
              location: "https://portal.marriott-wifi.example/login"
            }
          }
        )
      }

      const headers = (init?.headers ?? {}) as Record<string, string>
      if (url.includes("/tail")) {
        const page: HomeTailPage = {
          ok: true,
          vm_id: "home-hotel",
          frames: [
            { seq: 10, ts_unix_ms: 1000, event: "chat.delta", payload: { text: "before-hotel" } },
            { seq: 11, ts_unix_ms: 1100, event: "chat.delta", payload: { text: "while-signing-in" } }
          ],
          oldest_seq: 1,
          newest_seq: 11,
          next_after_seq: 11,
          next_before_seq: 10,
          has_more_before: true,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 256
        }
        return new Response(JSON.stringify(page), {
          status: 200,
          headers: { "content-type": "application/json" }
        })
      }

      if (url.includes("/events")) {
        sseLastEventIds.push(headers["last-event-id"])
        const sse = createControlledSseStream()
        sseStreams.push(sse)
        return sse.response
      }

      if (url.includes("/rpc")) {
        const parsed = JSON.parse(String(init?.body ?? "{}")) as { params: { prompt?: unknown } }
        deliveredRpc.push({
          key: headers["x-cmux-idempotency-key"]!,
          hash: headers["x-cmux-request-hash"]!,
          prompt: parsed.params.prompt
        })
        return new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-hotel",
            chunks: [{ reply: "delivered-after-wifi-login" }],
            idempotent_replay: false,
            woke_from_disk: false,
            woke_from_frozen: false
          }),
          { status: 200, headers: { "content-type": "application/json" } }
        )
      }

      if (url.includes("/read-cursor")) {
        const parsed = JSON.parse(String(init?.body ?? "{}")) as { last_read_seq: number }
        deliveredCursors.push(parsed.last_read_seq)
        return new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-hotel",
            session_id: "default",
            last_read_seq: parsed.last_read_seq,
            previous_seq: 0,
            advanced: true,
            updated_at_unix_ms: 2000
          }),
          { status: 200, headers: { "content-type": "application/json" } }
        )
      }

      return new Response("not found", { status: 404 })
    }) as unknown as typeof fetch

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-hotel",
      tenantId: "tenant-travel",
      token: () => "tok-secret-hotel",
      fencingEpoch: () => 5,
      resilientTransportEnabled: true,
      fetch: mockFetch,
      sseReconnectInitialDelayMs: 400,
      wsRecoveryInitialDelayMs: 10_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      outbox: { maxAttempts: 1, sleep: async () => {} },
      readCursor: { debounceMs: 50 },
      createWebSocket: () => {
        wsAttempts += 1
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("hotel proxy blocks wss")))
        return ws
      },
      onModeChange: (mode, reason) => modes.push({ mode, reason }),
      onCaptivePortal: (info) => portalEvents.push(info),
      onCaptivePortalCleared: () => {
        portalClearedCount += 1
      },
      onFencingEpochStale: (err) => staleEvents.push(err),
      onError: (err) => genericErrors.push(err),
      onFrame: (frame, source) => receivedFrames.push({ seq: frame.seq, source })
    })

    // Initial connect hits 511 on /tail -> immediately transitions to captive_portal!
    const initialMode = await transport.connect()
    expect(initialMode).toBe("captive_portal")
    expect(transport.mode).toBe("captive_portal")
    expect(transport.captivePortalInfo?.reason).toBe("http_511")
    expect(transport.captivePortalInfo?.status).toBe(511)
    expect(transport.captivePortalInfo?.portalUrl).toBe("https://portal.marriott-wifi.example/login")
    expect(portalEvents).toHaveLength(1)
    expect(staleEvents).toHaveLength(0)
    expect(genericErrors).toHaveLength(0)
    expect(wsAttempts).toBe(0) // Skipped hanging WS dial once /tail already confirmed captive portal.

    // User queues a prompt and advances read cursor while hotel portal is still blocking.
    await expect(
      transport.sendPrompt({ clientMsgId: "hotel-msg-1", prompt: "deploy after hotel sign-in" })
    ).rejects.toBeInstanceOf(CaptivePortalError)
    const pendingEntry = transport.outbox.pending()[0]!
    expect(transport.outbox.pending()).toHaveLength(1)
    expect(pendingEntry.clientMsgId).toBe("hotel-msg-1")
    expect(transport.getSnapshot()).toMatchObject({
      mode: "captive_portal",
      pendingOutboxCount: 1,
      lastSeenSeq: 0
    })

    expect(transport.markRead(11)).toBe(true)
    const cursorTimer = timers.scheduled.find((t) => t.active && t.ms === 50)
    expect(cursorTimer).toBeDefined()
    cursorTimer!.active = false
    cursorTimer!.fn()
    await flushMicrotasks()
    expect(deliveredCursors).toEqual([]) // Still blocked by 511, not lost.

    // Backoff retry #1 while portal is STILL active -> stays in captive_portal, arms next retry.
    const retry1 = timers.scheduled.find((t) => t.active && t.ms === 400)
    expect(retry1).toBeDefined()
    retry1!.active = false
    retry1!.fn()
    await flushMicrotasks()
    expect(transport.mode).toBe("captive_portal")
    expect(transport.outbox.pending()).toHaveLength(1)

    // User completes Marriott Wi-Fi sign-in!
    portalActive = false

    // Backoff retry #2 fires -> hydrates tail (seq 10..11), opens SSE with Last-Event-ID: 11,
    // clears captive_portal, flushes queued PromptOutbox entry with identical key+hash, and syncs cursor!
    const retry2 = timers.scheduled.find((t) => t.active && t.ms === 800)
    expect(retry2).toBeDefined()
    retry2!.active = false
    retry2!.fn()
    await flushMicrotasks(32)

    expect(transport.mode).toBe("sse_fallback")
    expect(transport.captivePortalInfo).toBeNull()
    expect(portalClearedCount).toBe(1)
    expect(transport.lastSeenSeq).toBe(11)
    expect(sseLastEventIds).toEqual(["11"])
    expect(transport.outbox.pending()).toHaveLength(0)
    expect(deliveredRpc).toEqual([
      {
        key: pendingEntry.clientMsgId,
        hash: pendingEntry.requestHash,
        prompt: "deploy after hotel sign-in"
      }
    ])
    expect(deliveredCursors).toEqual([11])
    expect(staleEvents).toHaveLength(0)
    expect(genericErrors).toHaveLength(0)

    // Live SSE frame 12 arrives cleanly after recovery.
    sseStreams[0]!.push('id: 12\nevent: frame\ndata: {"seq":12,"ts_unix_ms":1200,"event":"chat.delta","payload":{"text":"live-12"}}\n\n')
    await flushMicrotasks()
    expect(receivedFrames).toEqual([{ seq: 12, source: "sse" }])
    expect(modes.map((m) => m.mode)).toEqual(["connecting", "captive_portal", "sse_fallback"])

    transport.close()
  })

  it("detects 200 text/html login pages on /events, /tail, /rpc, and /read-cursor without JSON parsing or auth failure", async () => {
    const htmlLogin = "<!DOCTYPE html><html><head><title>United Wi-Fi</title></head><body><h1>Sign In</h1></body></html>"
    const portalNotifications: Array<CaptivePortalInfo> = []
    const seenRedirects: Array<RequestRedirect | undefined> = []

    const htmlFetch = (async (_url: string, init?: RequestInit) => {
      seenRedirects.push(init?.redirect)
      return new Response(htmlLogin, {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8" }
      })
    }) as unknown as typeof fetch

    const ctx = {
      baseUrl: "https://mux.united.test",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 2,
      fetch: htmlFetch
    }

    // 1. /tail
    const tail = new TailReplayClient(ctx, { onCaptivePortal: (info) => portalNotifications.push(info) })
    const tailErr = await tail.hydrateTail(20).catch((e: unknown) => e)
    expect(isCaptivePortalError(tailErr)).toBe(true)
    expect(tailErr).not.toBeInstanceOf(CloudV3HttpError)
    expect((tailErr as CaptivePortalError).reason).toBe("html_response")
    expect((tailErr as CaptivePortalError).info.endpoint).toBe("tail")

    // 2. /events (SSE) — must NEVER call onOpen or onFrame!
    let sseOpened = false
    let sseFrames = 0
    const sseErr = await openSseEventStream(ctx, {
      onOpen: () => {
        sseOpened = true
      },
      onFrame: () => {
        sseFrames += 1
      },
      onCaptivePortal: (info) => portalNotifications.push(info)
    }).catch((e: unknown) => e)
    expect(isCaptivePortalError(sseErr)).toBe(true)
    expect((sseErr as CaptivePortalError).reason).toBe("html_response")
    expect((sseErr as CaptivePortalError).info.endpoint).toBe("events")
    expect(sseOpened).toBe(false)
    expect(sseFrames).toBe(0)

    // 3. /rpc (PromptOutbox) — must preserve pending entry and never dead-letter!
    let deadLetters = 0
    const outbox = new PromptOutbox(ctx, {
      maxAttempts: 1,
      onDeadLetter: () => {
        deadLetters += 1
      },
      onCaptivePortal: (info) => portalNotifications.push(info)
    })
    const rpcErr = await outbox.send({ clientMsgId: "html-rpc-1", prompt: "hello" }).catch((e: unknown) => e)
    expect(isCaptivePortalError(rpcErr)).toBe(true)
    expect((rpcErr as CaptivePortalError).info.endpoint).toBe("rpc")
    expect(deadLetters).toBe(0)
    expect(outbox.pending().map((e) => e.clientMsgId)).toEqual(["html-rpc-1"])

    // 4. /read-cursor (GET & PUT) — must never trigger stale fencing or corrupt cursor!
    let staleCalls = 0
    const cursor = new ReadCursorSync(ctx, {
      onStaleFencingEpoch: () => {
        staleCalls += 1
      },
      onCaptivePortal: (info) => portalNotifications.push(info)
    })
    const getErr = await cursor.fetchCursor().catch((e: unknown) => e)
    expect(isCaptivePortalError(getErr)).toBe(true)
    expect((getErr as CaptivePortalError).info.endpoint).toBe("read_cursor")

    expect(cursor.markRead(15)).toBe(true)
    const putErr = await cursor.flush().catch((e: unknown) => e)
    expect(isCaptivePortalError(putErr)).toBe(true)
    expect(staleCalls).toBe(0)
    expect(cursor.getLastReadSeq()).toBe(15)
    expect(cursor.getSyncedSeq()).toBe(0)
    cursor.dispose()

    expect(portalNotifications.map((p) => p.endpoint)).toEqual([
      "tail",
      "events",
      "rpc",
      "read_cursor",
      "read_cursor"
    ])
    expect(seenRedirects).toEqual(["manual", "manual", "manual", "manual", "manual"])

    // 5. Mislabeled `200 text/plain` HTML with <meta http-equiv="refresh"> on /tail and /events!
    const metaRefreshHtml =
      '<!DOCTYPE html><html><head><meta http-equiv="refresh" content="0;url=https://wifi.starbucks.example/accept"></head></html>'
    expect(looksLikeHtml(metaRefreshHtml)).toBe(true)
    const mislabeledCtx = {
      ...ctx,
      fetch: (async () =>
        new Response(metaRefreshHtml, { status: 200, headers: { "content-type": "text/plain" } })) as unknown as typeof fetch
    }
    const mislabeledTailErr = await new TailReplayClient(mislabeledCtx).hydrateTail(10).catch((e: unknown) => e)
    expect(isCaptivePortalError(mislabeledTailErr)).toBe(true)
    expect((mislabeledTailErr as CaptivePortalError).portalUrl).toBe("https://wifi.starbucks.example/accept")

    const mislabeledSseErr = await openSseEventStream(mislabeledCtx, { onFrame: () => {} }).catch((e: unknown) => e)
    expect(isCaptivePortalError(mislabeledSseErr)).toBe(true)
    expect((mislabeledSseErr as CaptivePortalError).portalUrl).toBe("https://wifi.starbucks.example/accept")
  })

  it("distinguishes 401/403/409 text/html captive-portal hijack from real application/json auth & fencing errors", async () => {
    const timersHtml = createManualTimers()
    const htmlPortalEvents: Array<CaptivePortalInfo> = []
    const htmlStaleEvents: Array<Error> = []
    const htmlErrors: Array<Error> = []

    // A. 401 text/html hijack on /events -> captive_portal (NEVER logs out / NEVER fails closed!)
    const transportHtml401 = createCloudV3HomeTransport({
      baseUrl: "https://mux.coffee.test",
      vmId: "home-html-401",
      tenantId: "tenant-1",
      token: () => "tok-valid",
      fencingEpoch: () => 3,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 250,
      wsRecoveryInitialDelayMs: 5_000,
      random: () => 0.5,
      setTimer: timersHtml.setTimer,
      clearTimer: timersHtml.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("blocked")))
        return ws
      },
      fetch: (async () =>
        new Response("<html><body><h1>401 Login to Coffee Shop Wi-Fi</h1></body></html>", {
          status: 401,
          headers: { "content-type": "text/html; charset=utf-8" }
        })) as unknown as typeof fetch,
      onCaptivePortal: (info) => htmlPortalEvents.push(info),
      onFencingEpochStale: (err) => htmlStaleEvents.push(err),
      onError: (err) => htmlErrors.push(err)
    })

    expect(await transportHtml401.connect()).toBe("captive_portal")
    expect(htmlPortalEvents).toHaveLength(1)
    expect(htmlPortalEvents[0]!.reason).toBe("html_auth_interception")
    expect(htmlPortalEvents[0]!.status).toBe(401)
    expect(htmlStaleEvents).toHaveLength(0)
    expect(htmlErrors).toHaveLength(0)
    // Backoff timers are armed to auto-recover once the user finishes signing in!
    expect(timersHtml.scheduled.some((t) => t.active && t.ms === 250)).toBe(true)
    transportHtml401.close()

    // B. Real 401 application/json cmux auth error on /events -> fails closed normally, ZERO captive portal false positives!
    const timersJson = createManualTimers()
    const jsonPortalEvents: Array<CaptivePortalInfo> = []
    const jsonErrors: Array<Error> = []

    const transportJson401 = createCloudV3HomeTransport({
      baseUrl: "https://mux.coffee.test",
      vmId: "home-json-401",
      tenantId: "tenant-1",
      token: () => "tok-expired",
      fencingEpoch: () => 3,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      setTimer: timersJson.setTimer,
      clearTimer: timersJson.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("401")))
        return ws
      },
      fetch: (async () =>
        new Response(JSON.stringify({ error: "unauthorized" }), {
          status: 401,
          headers: { "content-type": "application/json" }
        })) as unknown as typeof fetch,
      onCaptivePortal: (info) => jsonPortalEvents.push(info),
      onError: (err) => jsonErrors.push(err)
    })

    expect(await transportJson401.connect()).toBe("closed")
    expect(jsonPortalEvents).toHaveLength(0)
    expect(jsonErrors).toHaveLength(1)
    expect(jsonErrors[0]).toBeInstanceOf(CloudV3HttpError)
    expect((jsonErrors[0] as CloudV3HttpError).status).toBe(401)
    expect((jsonErrors[0] as CloudV3HttpError).code).toBe("unauthorized")
    expect(timersJson.scheduled.filter((t) => t.active)).toHaveLength(0)
    transportJson401.close()

    // C. PromptOutbox: 401 text/html throws CaptivePortalError (never CloudV3HttpError),
    //    409 text/html throws CaptivePortalError (never StaleFencingEpochError / IdempotencyConflictError),
    //    real 401 application/json throws CloudV3HttpError(401)!
    let nextRes!: () => Response
    let conflicts = 0
    let stales = 0
    let deadLetters = 0
    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.coffee.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 3,
        fetch: (async () => nextRes()) as unknown as typeof fetch
      },
      {
        maxAttempts: 1,
        onConflict: () => {
          conflicts += 1
        },
        onStaleFencingEpoch: () => {
          stales += 1
        },
        onDeadLetter: () => {
          deadLetters += 1
        }
      }
    )

    nextRes = () => new Response("<html>401 Wi-Fi Login</html>", { status: 401, headers: { "content-type": "text/html" } })
    const errHtml401 = await outbox.send({ clientMsgId: "m-html-401", prompt: "a" }).catch((e: unknown) => e)
    expect(errHtml401).toBeInstanceOf(CaptivePortalError)
    expect(errHtml401).not.toBeInstanceOf(CloudV3HttpError)

    nextRes = () => new Response("<html>409 Captive Wall</html>", { status: 409, headers: { "content-type": "text/html" } })
    const errHtml409 = await outbox.send({ clientMsgId: "m-html-409", prompt: "b" }).catch((e: unknown) => e)
    expect(errHtml409).toBeInstanceOf(CaptivePortalError)
    expect(errHtml409).not.toBeInstanceOf(StaleFencingEpochError)
    expect(errHtml409).not.toBeInstanceOf(IdempotencyConflictError)
    expect(conflicts).toBe(0)
    expect(stales).toBe(0)
    expect(deadLetters).toBe(0)
    expect(outbox.pending().map((e) => e.clientMsgId)).toEqual(["m-html-401", "m-html-409"])

    nextRes = () =>
      new Response(JSON.stringify({ error: "auth.unauthenticated" }), {
        status: 401,
        headers: { "content-type": "application/json" }
      })
    const errJson401 = await outbox.send({ clientMsgId: "m-json-401", prompt: "c" }).catch((e: unknown) => e)
    expect(errJson401).toBeInstanceOf(CloudV3HttpError)
    expect(errJson401).not.toBeInstanceOf(CaptivePortalError)
    expect((errJson401 as CloudV3HttpError).status).toBe(401)
  })

  it("detects 302/307 redirects to foreign portal hosts with redirect:manual (zero bearer token leak) and sanitizes unsafe portal URLs", async () => {
    const seenRequests: Array<{ url: string; redirect?: RequestRedirect; auth?: string }> = []

    const redirectFetch = (async (url: string, init?: RequestInit) => {
      const headers = (init?.headers ?? {}) as Record<string, string>
      seenRequests.push({ url, redirect: init?.redirect, auth: headers.authorization })
      // Must NEVER follow redirect to portal.hotel-wifi.example!
      expect(url).toStartWith("https://mux.cloud.cmux.dev/")
      expect(init?.redirect).toBe("manual")
      return new Response(null, {
        status: 302,
        headers: {
          location: "https://portal.hotel-wifi.example/login?next=cmux"
        }
      })
    }) as unknown as typeof fetch

    const ctx = {
      baseUrl: "https://mux.cloud.cmux.dev",
      vmId: "home-redirect",
      tenantId: "tenant-1",
      token: () => "super-secret-bearer-token",
      fencingEpoch: () => 4,
      fetch: redirectFetch
    }

    const tailErr = await new TailReplayClient(ctx).hydrateTail(10).catch((e: unknown) => e)
    expect(tailErr).toBeInstanceOf(CaptivePortalError)
    expect((tailErr as CaptivePortalError).reason).toBe("redirect_foreign_origin")
    expect((tailErr as CaptivePortalError).status).toBe(302)
    expect((tailErr as CaptivePortalError).portalUrl).toBe("https://portal.hotel-wifi.example/login?next=cmux")

    const sseErr = await openSseEventStream(ctx, { onFrame: () => {} }).catch((e: unknown) => e)
    expect(sseErr).toBeInstanceOf(CaptivePortalError)
    expect((sseErr as CaptivePortalError).portalUrl).toBe("https://portal.hotel-wifi.example/login?next=cmux")

    const outbox = new PromptOutbox(ctx, { maxAttempts: 1 })
    const rpcErr = await outbox.send({ clientMsgId: "redir-1", prompt: "secret prompt" }).catch((e: unknown) => e)
    expect(rpcErr).toBeInstanceOf(CaptivePortalError)
    expect(outbox.pending().map((e) => e.clientMsgId)).toEqual(["redir-1"])

    const cursorErr = await new ReadCursorSync(ctx).fetchCursor().catch((e: unknown) => e)
    expect(cursorErr).toBeInstanceOf(CaptivePortalError)

    // Verify zero requests ever left the cmux origin and every call set redirect: "manual".
    expect(seenRequests).toHaveLength(4)
    for (const req of seenRequests) {
      expect(req.redirect).toBe("manual")
      expect(req.url.startsWith("https://mux.cloud.cmux.dev/")).toBe(true)
    }

    // Browser Fetch `opaqueredirect` (status 0, Location hidden by browser) is detected cleanly.
    const opaqueFake = {
      type: "opaqueredirect",
      status: 0,
      ok: false,
      redirected: false,
      url: "",
      headers: new Headers()
    } as unknown as Response
    const opaqueInfo = inspectResponseForCaptivePortal(opaqueFake, {
      requestUrl: "https://mux.cloud.cmux.dev/v1/homes/home-01/events",
      expectedKind: "sse",
      endpoint: "events"
    })
    expect(opaqueInfo?.reason).toBe("opaque_redirect")
    expect(opaqueInfo?.portalUrl).toBeUndefined()

    // Scheme downgrade (`https://` -> `http://` same host) is detected as foreign origin!
    const downgradeRes = new Response(null, {
      status: 307,
      headers: { location: "http://mux.cloud.cmux.dev/login" }
    })
    const downgradeInfo = inspectResponseForCaptivePortal(downgradeRes, {
      requestUrl: "https://mux.cloud.cmux.dev/v1/homes/home-01/tail",
      expectedKind: "json",
      endpoint: "tail"
    })
    expect(downgradeInfo?.reason).toBe("redirect_foreign_origin")
    expect(downgradeInfo?.portalUrl).toBe("http://mux.cloud.cmux.dev/login")

    // Dangerous `javascript:` / `data:` portal URLs are detected as foreign redirects but sanitized away!
    const xssRedirect = new Response(null, {
      status: 302,
      headers: { location: "javascript:alert(document.cookie)" }
    })
    const xssInfo = inspectResponseForCaptivePortal(xssRedirect, {
      requestUrl: "https://mux.cloud.cmux.dev/v1/homes/home-01/tail",
      expectedKind: "json",
      endpoint: "tail"
    })
    expect(xssInfo?.reason).toBe("redirect_foreign_origin")
    expect(xssInfo?.portalUrl).toBeUndefined()
    expect(sanitizePortalUrl("data:text/html,<h1>hi</h1>", "https://mux.cloud.cmux.dev")).toBeUndefined()
  })

  it("handles mid-session captive-portal takeover while on WSS, preserves outbox, and recovers gaplessly via WSS probe", async () => {
    const timers = createManualTimers()
    const sockets: Array<FakeWebSocket> = []
    const receivedFrames: Array<{ seq: number; source: "wss" | "sse" }> = []
    const portalEvents: Array<CaptivePortalInfo> = []
    const deliveredRpcKeys: Array<string> = []
    let portalCleared = 0
    let portalActive = false
    let wsAttempt = 0

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.roam.test",
      vmId: "home-roam",
      tenantId: "tenant-1",
      token: () => "tok-roam",
      fencingEpoch: () => 2,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 5_000,
      wsRecoveryInitialDelayMs: 1_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      outbox: { maxAttempts: 1, sleep: async () => {} },
      createWebSocket: () => {
        wsAttempt += 1
        const ws = new FakeWebSocket()
        sockets.push(ws)
        if (!portalActive) {
          queueMicrotask(() => ws.emitOpen())
        } else {
          queueMicrotask(() => ws.emitError(new Error("captive portal blocks ws")))
        }
        return ws
      },
      fetch: (async (url: string, init?: RequestInit) => {
        if (portalActive) {
          return new Response(null, {
            status: 302,
            headers: { location: "https://wifi.airport.example/signin" }
          })
        }
        const headers = (init?.headers ?? {}) as Record<string, string>
        if (url.includes("/rpc")) {
          deliveredRpcKeys.push(headers["x-cmux-idempotency-key"]!)
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-roam",
              chunks: [{ text: "sent-after-airport-login" }],
              idempotent_replay: false,
              woke_from_disk: false,
              woke_from_frozen: false
            }),
            { status: 200, headers: { "content-type": "application/json" } }
          )
        }
        if (url.includes("/tail")) {
          const parsed = new URL(url)
          expect(parsed.searchParams.get("after_seq")).toBe("20")
          const delta: HomeTailPage = {
            ok: true,
            vm_id: "home-roam",
            frames: [
              { seq: 21, ts_unix_ms: 2100, event: "chat.delta", payload: { text: "missed-21" } },
              { seq: 22, ts_unix_ms: 2200, event: "chat.delta", payload: { text: "missed-22" } }
            ],
            oldest_seq: 1,
            newest_seq: 22,
            next_after_seq: 22,
            next_before_seq: 21,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 256
          }
          return new Response(JSON.stringify(delta), { status: 200, headers: { "content-type": "application/json" } })
        }
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onFrame: (frame, source) => receivedFrames.push({ seq: frame.seq, source }),
      onCaptivePortal: (info) => portalEvents.push(info),
      onCaptivePortalCleared: () => {
        portalCleared += 1
      }
    })

    expect(await transport.connect()).toBe("wss")
    sockets[0]!.emitMessage(JSON.stringify({ seq: 20, ts_unix_ms: 2000, event: "chat.delta", payload: { text: "live-20" } }))
    expect(transport.lastSeenSeq).toBe(20)

    // User opens laptop on airport Wi-Fi (WS is half-open, HTTP hits 302 captive portal!).
    portalActive = true
    await expect(transport.sendPrompt({ clientMsgId: "airport-msg-1", prompt: "run build" })).rejects.toBeInstanceOf(
      CaptivePortalError
    )

    // Stale half-open WS was torn down, transport transitioned to captive_portal, outbox preserved!
    expect(transport.mode).toBe("captive_portal")
    expect(sockets[0]!.closedWith).not.toBeNull()
    expect(portalEvents).toHaveLength(1)
    expect(portalEvents[0]!.portalUrl).toBe("https://wifi.airport.example/signin")
    expect(transport.outbox.pending().map((e) => e.clientMsgId)).toEqual(["airport-msg-1"])

    // Airport sign-in completes! Next WSS recovery probe succeeds, catches up seq 21..22, and flushes outbox!
    portalActive = false
    const wsProbe = timers.scheduled.find((t) => t.active && t.ms === 1_000)
    expect(wsProbe).toBeDefined()
    wsProbe!.active = false
    wsProbe!.fn()
    await flushMicrotasks(14)

    expect(transport.mode).toBe("wss")
    expect(portalCleared).toBe(1)
    expect(wsAttempt).toBe(2)
    expect(receivedFrames).toEqual([
      { seq: 20, source: "wss" },
      { seq: 21, source: "wss" },
      { seq: 22, source: "wss" }
    ])
    expect(transport.lastSeenSeq).toBe(22)
    expect(deliveredRpcKeys).toEqual(["airport-msg-1"])
    expect(transport.outbox.pending()).toHaveLength(0)

    transport.close()
  })

  it("integrates captive-portal hooks cleanly into createCloudClient() (read/mutate/openWire + createHomeV3Transport)", async () => {
    const clientPortals: Array<CaptivePortalInfo> = []
    const homePortals: Array<CaptivePortalInfo> = []
    let clientCleared = 0
    let homeCleared = 0
    let mode: "portal_302" | "portal_401_html" | "real_401_json" | "ok" = "portal_302"
    const seenRedirects: Array<RequestRedirect | undefined> = []

    const client = createCloudClient({
      baseUrl: "https://api.cmux.dev",
      token: () => "tok-cloud",
      resilientTransportEnabled: true,
      onCaptivePortal: (info) => clientPortals.push(info),
      onCaptivePortalCleared: () => {
        clientCleared += 1
      },
      fetch: (async (url: string, init?: RequestInit) => {
        seenRedirects.push(init?.redirect)
        if (mode === "portal_302") {
          return new Response(null, { status: 302, headers: { location: "https://portal.hotel.example/login" } })
        }
        if (mode === "portal_401_html") {
          return new Response("<html><body>Hotel Login</body></html>", {
            status: 401,
            headers: { "content-type": "text/html" }
          })
        }
        if (mode === "real_401_json") {
          return new Response(JSON.stringify({ code: "auth.unauthenticated" }), {
            status: 401,
            headers: { "content-type": "application/json" }
          })
        }
        if (url.includes("/events")) {
          return createControlledSseStream().response
        }
        return new Response(JSON.stringify({ ok: true }), { status: 200, headers: { "content-type": "application/json" } })
      }) as unknown as typeof fetch
    })

    // 1. Cloud API read() hitting 302 foreign portal -> throws CaptivePortalError (NOT CloudHttpError) + invokes onCaptivePortal.
    const err302 = await client.read("install.list", {}).catch((e: unknown) => e)
    expect(err302).toBeInstanceOf(CaptivePortalError)
    expect(err302).not.toBeInstanceOf(CloudHttpError)
    expect(clientPortals).toHaveLength(1)
    expect(clientPortals[0]!.portalUrl).toBe("https://portal.hotel.example/login")

    // 2. Cloud API openWire() hitting 401 text/html -> throws CaptivePortalError (NEVER triggers 401 logout!).
    mode = "portal_401_html"
    const errHtml401 = await client.openWire("user").catch((e: unknown) => e)
    expect(errHtml401).toBeInstanceOf(CaptivePortalError)
    expect(errHtml401).not.toBeInstanceOf(CloudHttpError)
    expect(clientPortals).toHaveLength(2)

    // 3. Real 401 application/json on read() -> still throws CloudHttpError(401) with zero captive-portal false positive!
    mode = "real_401_json"
    const errReal401 = await client.read("install.list", {}).catch((e: unknown) => e)
    expect(errReal401).toBeInstanceOf(CloudHttpError)
    expect(errReal401).not.toBeInstanceOf(CaptivePortalError)
    expect((errReal401 as CloudHttpError).status).toBe(401)
    expect(clientPortals).toHaveLength(2)

    // 4. createHomeV3Transport forwards BOTH client-level and home-level onCaptivePortal + onCaptivePortalCleared!
    const timers = createManualTimers()
    mode = "portal_302"
    const transport = client.createHomeV3Transport({
      vmId: "home-01",
      tenantId: "tenant-1",
      fencingEpoch: () => 1,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 150,
      wsRecoveryInitialDelayMs: 10_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("blocked")))
        return ws
      },
      onCaptivePortal: (info) => homePortals.push(info),
      onCaptivePortalCleared: () => {
        homeCleared += 1
      }
    })

    expect(await transport.connect()).toBe("captive_portal")
    expect(homePortals).toHaveLength(1)
    expect(clientPortals).toHaveLength(3)

    mode = "ok"
    const retry = timers.scheduled.find((t) => t.active && t.ms === 150)
    retry!.active = false
    retry!.fn()
    await flushMicrotasks(12)

    expect(transport.mode).toBe("sse_fallback")
    expect(homeCleared).toBe(1)
    expect(clientCleared).toBe(1)
    expect(seenRedirects.every((r) => r === "manual")).toBe(true)

    transport.close()
  })

  it("does not false-positive on Cloudflare/ALB/nginx 500/502/503/504/52x HTML error pages and preserves healthy live WSS", async () => {
    const portals: Array<CaptivePortalInfo> = []
    const sockets: Array<FakeWebSocket> = []
    let rpcStatus = 502

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.edge.test",
      vmId: "home-edge",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 2,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      outbox: { maxAttempts: 1, sleep: async () => {} },
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        sockets.push(ws)
        queueMicrotask(() => ws.emitOpen())
        return ws
      },
      fetch: (async () =>
        new Response(
          `<!DOCTYPE html><html><head><title>${rpcStatus} Bad Gateway</title></head><body><center>cloudflare</center></body></html>`,
          { status: rpcStatus, headers: { "content-type": "text/html; charset=utf-8" } }
        )) as unknown as typeof fetch,
      onCaptivePortal: (info) => portals.push(info)
    })

    expect(await transport.connect()).toBe("wss")

    // Ordinary 500/502/503/504/520 gateway HTML pages MUST surface as retryable CloudV3HttpError,
    // NEVER fire onCaptivePortal, and NEVER tear down the live WSS connection!
    for (const status of [500, 502, 503, 504, 520]) {
      rpcStatus = status
      const err = await transport.sendPrompt({ clientMsgId: `edge-${status}`, prompt: "ping" }).catch((e: unknown) => e)
      expect(err).toBeInstanceOf(CloudV3HttpError)
      expect(err).not.toBeInstanceOf(CaptivePortalError)
      expect((err as CloudV3HttpError).status).toBe(status)
      expect((err as CloudV3HttpError).retryable).toBe(true)
      expect(transport.mode).toBe("wss")
      expect(sockets[0]!.closedWith).toBeNull()
    }
    expect(portals).toHaveLength(0)

    // Exception: a 502 HTML page WITH a foreign <meta http-equiv="refresh"> IS still detected as a captive portal!
    const metaPortalRes = new Response(
      '<html><head><meta http-equiv="refresh" content="0;url=https://portal.hotel-wifi.example/login"></head><body>Redirecting</body></html>',
      { status: 502, headers: { "content-type": "text/html" } }
    )
    const metaErr = await readJsonResponseOrThrowCaptivePortal(metaPortalRes, {
      requestUrl: "https://mux.edge.test/v1/homes/home-edge/tail",
      endpoint: "tail"
    }).catch((e: unknown) => e)
    expect(metaErr).toBeInstanceOf(CaptivePortalError)
    expect((metaErr as CaptivePortalError).portalUrl).toBe("https://portal.hotel-wifi.example/login")

    // 204 No Content never false-positives as non_json_response.
    const noContentRes = new Response(null, { status: 204 })
    expect(
      detectCaptivePortalFromNonJsonBody(noContentRes, "", {
        requestUrl: "https://mux.edge.test/v1/homes/home-edge/read-cursor",
        expectedKind: "json",
        endpoint: "read_cursor"
      })
    ).toBeNull()
    expect(
      await readJsonResponseOrThrowCaptivePortal(new Response(null, { status: 204 }), {
        requestUrl: "https://mux.edge.test/v1/homes/home-edge/read-cursor",
        endpoint: "read_cursor"
      })
    ).toBeUndefined()

    transport.close()
  })

  it("aborts stalled 200 text/plain SSE peek on close() & connectTimeoutMs, detects >32-char HTML comment preambles, and bounds oversized chunks", async () => {
    const enc = new TextEncoder()

    // 1. Stalled 200 text/plain SSE body peek aborts immediately on transport.close() with zero leaked timers.
    const timersClose = createManualTimers()
    let stalledCancelled = false
    const tClose = createCloudV3HomeTransport({
      baseUrl: "https://mux.peek.test",
      vmId: "home-peek-close",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseConnectTimeoutMs: 4_000,
      setTimer: timersClose.setTimer,
      clearTimer: timersClose.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("blocked")))
        return ws
      },
      fetch: (async () => {
        const stalledStream = new ReadableStream<Uint8Array>({
          cancel() {
            stalledCancelled = true
          }
        })
        return new Response(stalledStream, {
          status: 200,
          headers: { "content-type": "text/plain; charset=utf-8" }
        })
      }) as unknown as typeof fetch
    })

    const connectP = tClose.connect()
    await flushMicrotasks(12)
    expect(timersClose.scheduled.some((t) => t.active && t.ms === 4_000)).toBe(true)

    tClose.close()
    expect(await connectP).toBe("closed")
    expect(stalledCancelled).toBe(true)
    expect(timersClose.scheduled.filter((t) => t.active)).toHaveLength(0)

    // 2. Stalled 200 text/plain SSE body peek trips connectTimeoutMs watchdog (SseStreamTimeoutError).
    const timersTimeout = createManualTimers()
    let timedOutCancelled = false
    const sseTimeoutP = openSseEventStream(
      {
        baseUrl: "https://mux.peek.test",
        vmId: "home-peek-timeout",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1,
        fetch: (async () => {
          const stalledStream = new ReadableStream<Uint8Array>({
            cancel() {
              timedOutCancelled = true
            }
          })
          return new Response(stalledStream, {
            status: 200,
            headers: { "content-type": "text/plain" }
          })
        }) as unknown as typeof fetch
      },
      {
        connectTimeoutMs: 1_500,
        setTimer: timersTimeout.setTimer,
        clearTimer: timersTimeout.clearTimer,
        onFrame: () => {}
      }
    )
    await flushMicrotasks(10)
    const peekTimer = timersTimeout.scheduled.find((t) => t.active && t.ms === 1_500)
    expect(peekTimer).toBeDefined()
    peekTimer!.active = false
    peekTimer!.fn()
    await expect(sseTimeoutP).rejects.toBeInstanceOf(SseStreamTimeoutError)
    expect(timedOutCancelled).toBe(true)
    expect(timersTimeout.scheduled.filter((t) => t.active)).toHaveLength(0)

    // 3. >32-char HTML comment preamble before <html> on 200 text/plain SSE IS detected as captive portal!
    const preambleHtml = `<!-- ${"Marriott Guest Wi-Fi Authentication Gateway ".repeat(4)} -->\n<html><body>Sign In</body></html>`
    const preambleErr = await openSseEventStream(
      {
        baseUrl: "https://mux.peek.test",
        vmId: "home-peek-comment",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1,
        fetch: (async () =>
          new Response(
            new ReadableStream<Uint8Array>({
              start(controller) {
                controller.enqueue(enc.encode(preambleHtml.slice(0, 60)))
                controller.enqueue(enc.encode(preambleHtml.slice(60)))
                controller.close()
              }
            }),
            { status: 200, headers: { "content-type": "text/plain" } }
          )) as unknown as typeof fetch
      },
      { onFrame: () => {} }
    ).catch((e: unknown) => e)
    expect(preambleErr).toBeInstanceOf(CaptivePortalError)
    expect((preambleErr as CaptivePortalError).reason).toBe("html_response")

    // 4. Oversized non-HTML 200 text/plain chunk is bounded at 4 KiB and throws unexpected_sse_content_type.
    const hugeChunk = new Uint8Array(64 * 1024).fill(65) // 64 KiB of 'A'
    let hugeCancelled = false
    const hugeErr = await openSseEventStream(
      {
        baseUrl: "https://mux.peek.test",
        vmId: "home-peek-huge",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1,
        fetch: (async () =>
          new Response(
            new ReadableStream<Uint8Array>({
              start(controller) {
                controller.enqueue(hugeChunk)
              },
              cancel() {
                hugeCancelled = true
              }
            }),
            { status: 200, headers: { "content-type": "text/plain" } }
          )) as unknown as typeof fetch
      },
      { onFrame: () => {} }
    ).catch((e: unknown) => e)
    expect(hugeErr).toBeInstanceOf(CloudV3HttpError)
    expect((hugeErr as CloudV3HttpError).code).toBe("unexpected_sse_content_type")
    expect(hugeCancelled).toBe(true)
  })

  it("rejects userinfo spoofing & oversized URLs in sanitizePortalUrl() and treats same-origin 3xx redirects as captive_portal", async () => {
    // 1. Userinfo spoofing and >2048-char portal URLs are rejected by sanitizePortalUrl().
    expect(sanitizePortalUrl("https://cmux.dev@evil.example/login", "https://mux.cloud.cmux.dev")).toBeUndefined()
    expect(sanitizePortalUrl("https://user:pass@evil.example/login", "https://mux.cloud.cmux.dev")).toBeUndefined()
    expect(sanitizePortalUrl(`https://portal.example/${"a".repeat(2040)}`, "https://mux.cloud.cmux.dev")).toBeUndefined()
    expect(sanitizePortalUrl("https://portal.example/login", "https://mux.cloud.cmux.dev")).toBe(
      "https://portal.example/login"
    )

    const spoofRes = new Response(null, {
      status: 302,
      headers: { location: "https://cmux.dev@evil.example/login" }
    })
    const spoofInfo = inspectResponseForCaptivePortal(spoofRes, {
      requestUrl: "https://mux.cloud.cmux.dev/v1/homes/home-01/events",
      expectedKind: "sse",
      endpoint: "events"
    })
    expect(spoofInfo?.reason).toBe("redirect_foreign_origin")
    expect(spoofInfo?.portalUrl).toBeUndefined()

    // 2. Same-origin `302 Location: /login` (DNS MITM portal) enters captive_portal instead of failClosed("fatal_sse_302")!
    const timers = createManualTimers()
    const portals: Array<CaptivePortalInfo> = []
    const errors: Array<Error> = []
    let sameOriginActive = true

    const transport = createCloudV3HomeTransport({
      baseUrl: "https://mux.mitm.test",
      vmId: "home-mitm",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 200,
      wsRecoveryInitialDelayMs: 10_000,
      random: () => 0.5,
      setTimer: timers.setTimer,
      clearTimer: timers.clearTimer,
      createWebSocket: () => {
        const ws = new FakeWebSocket()
        queueMicrotask(() => ws.emitError(new Error("blocked")))
        return ws
      },
      fetch: (async (url: string) => {
        if (sameOriginActive) {
          return new Response(null, { status: 302, headers: { location: "/login" } })
        }
        if (url.includes("/events")) return createControlledSseStream().response
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onCaptivePortal: (info) => portals.push(info),
      onError: (err) => errors.push(err)
    })

    expect(await transport.connect()).toBe("captive_portal")
    expect(portals).toHaveLength(1)
    expect(portals[0]!.reason).toBe("redirect_same_origin")
    expect(portals[0]!.portalUrl).toBe("https://mux.mitm.test/login")
    expect(errors).toHaveLength(0)

    // Recovers cleanly once MITM portal clears!
    sameOriginActive = false
    const retry = timers.scheduled.find((t) => t.active && t.ms === 200)
    expect(retry).toBeDefined()
    retry!.active = false
    retry!.fn()
    await flushMicrotasks(12)
    expect(transport.mode).toBe("sse_fallback")
    transport.close()
  })

  it("handles concurrent handleCaptivePortalDetected() during connectInternal() dialWebSocket() cleanly on both WS open and WS failure", async () => {
    // Subcase A: concurrent sendPrompt() triggers captive_portal while dialWebSocket() is in flight, then WS OPENS!
    const timersA = createManualTimers()
    let pendingWsA!: FakeWebSocket
    let clearedA = 0
    let portalBlockA = true

    const tA = createCloudV3HomeTransport({
      baseUrl: "https://mux.race.test",
      vmId: "home-race-ws-open",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 300,
      wsRecoveryInitialDelayMs: 5_000,
      random: () => 0.5,
      setTimer: timersA.setTimer,
      clearTimer: timersA.clearTimer,
      createWebSocket: () => {
        pendingWsA = new FakeWebSocket()
        return pendingWsA
      },
      fetch: (async (url: string) => {
        if (portalBlockA) {
          return new Response("<html>Login</html>", { status: 511, headers: { "content-type": "text/html" } })
        }
        if (url.includes("/rpc")) {
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-race-ws-open",
              chunks: [],
              idempotent_replay: false,
              woke_from_disk: false,
              woke_from_frozen: false
            }),
            { status: 200, headers: { "content-type": "application/json" } }
          )
        }
        return new Response("not found", { status: 404 })
      }) as unknown as typeof fetch,
      onCaptivePortalCleared: () => {
        clearedA += 1
      }
    })

    const connectPA = tA.connect()
    await flushMicrotasks()

    // While WS handshake is in flight, sendPrompt() hits 511 -> enters captive_portal & arms backoff timers!
    await expect(tA.sendPrompt({ clientMsgId: "race-msg-1", prompt: "hi" })).rejects.toBeInstanceOf(CaptivePortalError)
    expect(tA.mode).toBe("captive_portal")
    expect(timersA.scheduled.filter((t) => t.active && (t.ms === 300 || t.ms === 5_000))).toHaveLength(2)

    // Portal clears and the in-flight WS opens -> must clear backoff timers, clear captivePortalInfo, and fire onCaptivePortalCleared!
    portalBlockA = false
    pendingWsA.emitOpen()
    expect(await connectPA).toBe("wss")
    await flushMicrotasks(14)

    expect(tA.mode).toBe("wss")
    expect(tA.captivePortalInfo).toBeNull()
    expect(clearedA).toBe(1)
    expect(timersA.scheduled.filter((t) => t.active)).toHaveLength(0)
    expect(tA.outbox.pending()).toHaveLength(0)
    tA.close()

    // Subcase B: concurrent sendPrompt() triggers captive_portal while dialWebSocket() is in flight, then WS FAILS!
    const timersB = createManualTimers()
    let pendingWsB!: FakeWebSocket
    let sseFetchCallsB = 0

    const tB = createCloudV3HomeTransport({
      baseUrl: "https://mux.race.test",
      vmId: "home-race-ws-fail",
      tenantId: "tenant-1",
      token: () => "tok",
      fencingEpoch: () => 1,
      resilientTransportEnabled: true,
      hydrateOnConnect: false,
      sseReconnectInitialDelayMs: 300,
      wsRecoveryInitialDelayMs: 5_000,
      random: () => 0.5,
      setTimer: timersB.setTimer,
      clearTimer: timersB.clearTimer,
      createWebSocket: () => {
        pendingWsB = new FakeWebSocket()
        return pendingWsB
      },
      fetch: (async (url: string) => {
        if (url.includes("/events")) sseFetchCallsB += 1
        return new Response("<html>Login</html>", { status: 511, headers: { "content-type": "text/html" } })
      }) as unknown as typeof fetch
    })

    const connectPB = tB.connect()
    await flushMicrotasks()

    await expect(tB.sendPrompt({ clientMsgId: "race-msg-2", prompt: "hi" })).rejects.toBeInstanceOf(CaptivePortalError)
    expect(tB.mode).toBe("captive_portal")

    // Now in-flight WS fails -> must respect already-armed captive_portal backoff and NOT immediately hammer /events!
    pendingWsB.emitError(new Error("blocked"))
    expect(await connectPB).toBe("captive_portal")
    expect(sseFetchCallsB).toBe(0)
    expect(timersB.scheduled.filter((t) => t.active)).toHaveLength(2)
    tB.close()
  })
})
