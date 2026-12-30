import { describe, expect, it } from "bun:test"
import {
  canonicalJsonStringify,
  CaptivePortalError,
  CloudV3HttpError,
  computeIdempotencyRequestHash,
  IdempotencyConflictError,
  MemoryOutboxStorage,
  PromptOutbox,
  sha256Hex,
  StaleFencingEpochError,
  WebStorageOutboxStorage,
  type CaptivePortalInfo,
  type OutboxEntry,
  type WebStorageLike
} from "../src/index.ts"

function createMockWebStorage(): WebStorageLike {
  const map = new Map<string, string>()
  return {
    getItem: (key) => map.get(key) ?? null,
    setItem: (key, value) => {
      map.set(key, value)
    }
  }
}

describe("Cloud v3 canonical SHA-256 hashing", () => {
  it("matches FIPS 180-4 SHA-256 test vectors", () => {
    expect(sha256Hex("")).toBe("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    expect(sha256Hex("abc")).toBe("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  })

  it("produces deterministic request_hash independent of nested object key order", () => {
    expect(canonicalJsonStringify({ b: 2, a: { z: true, m: "hi" } })).toBe('{"a":{"m":"hi","z":true},"b":2}')
    const h1 = computeIdempotencyRequestHash({
      method: "acpmux.chat.send",
      prompt: { text: "hello", meta: { b: 2, a: 1 } },
      tool: { name: "bash", args: { y: 2, x: 1 } }
    })
    const h2 = computeIdempotencyRequestHash({
      method: "acpmux.chat.send",
      prompt: { meta: { a: 1, b: 2 }, text: "hello" },
      tool: { args: { x: 1, y: 2 }, name: "bash" }
    })
    const hDifferent = computeIdempotencyRequestHash({
      method: "acpmux.chat.send",
      prompt: { text: "different", meta: { a: 1, b: 2 } },
      tool: { name: "bash", args: { x: 1, y: 2 } }
    })
    expect(h1).toBe(h2)
    expect(h1).toMatch(/^[0-9a-f]{64}$/)
    expect(h1).not.toBe(hDifferent)
  })
})

describe("Cloud v3 PromptOutbox (idempotent prompt retry & 409 fail-closed)", () => {
  it("retries across simulated network drop with identical client_msg_id + request_hash and zero duplicate execution", async () => {
    const ledger = new Map<string, { requestHash: string; chunks: Array<unknown> }>()
    let guestExecutions = 0
    let attemptCount = 0
    const seenKeys: Array<string> = []
    const seenHashes: Array<string> = []

    const mockFetch = (async (_url: string, init?: RequestInit) => {
      attemptCount += 1
      const headers = (init?.headers ?? {}) as Record<string, string>
      const body = JSON.parse(String(init?.body ?? "{}")) as {
        method: string
        params: {
          vm_id: string
          client_msg_id: string
          request_hash: string
          prompt?: unknown
        }
      }
      const key = headers["x-cmux-idempotency-key"]!
      const reqHash = headers["x-cmux-request-hash"]!
      seenKeys.push(key)
      seenHashes.push(reqHash)
      expect(body.params.client_msg_id).toBe(key)
      expect(body.params.request_hash).toBe(reqHash)

      const existing = ledger.get(key)
      if (!existing) {
        // Server executes prompt on attempt 1, then TCP connection drops before response reaches client!
        guestExecutions += 1
        ledger.set(key, { requestHash: reqHash, chunks: [{ text: "answer-once" }] })
        if (attemptCount === 1) {
          throw new Error("ECONNRESET: hotel Wi-Fi dropped before HTTP response")
        }
      }

      const cached = ledger.get(key)!
      return new Response(
        JSON.stringify({
          ok: true,
          vm_id: body.params.vm_id,
          chunks: cached.chunks,
          idempotent_replay: attemptCount > 1,
          woke_from_disk: false,
          woke_from_frozen: false
        }),
        { status: 200, headers: { "content-type": "application/json" } }
      )
    }) as unknown as typeof fetch

    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 4,
        fetch: mockFetch
      },
      {
        generateId: () => "11111111-2222-4333-8444-555555555555",
        sleep: async () => {}
      }
    )

    const res = await outbox.send({ prompt: "deploy staging" })
    expect(res.ok).toBe(true)
    expect(res.idempotent_replay).toBe(true)
    expect(res.client_msg_id).toBe("11111111-2222-4333-8444-555555555555")
    expect(res.chunks).toEqual([{ text: "answer-once" }])
    expect(guestExecutions).toBe(1)
    expect(attemptCount).toBe(2)
    expect(seenKeys).toEqual([
      "11111111-2222-4333-8444-555555555555",
      "11111111-2222-4333-8444-555555555555"
    ])
    expect(seenHashes[0]).toBe(seenHashes[1])
    expect(outbox.pending()).toHaveLength(0)
  })

  it("persists pending entries across disconnects/restarts and flushes cleanly with identical keys", async () => {
    const rawStorage = createMockWebStorage()
    const storage1 = new WebStorageOutboxStorage(rawStorage, "cmux:v3:outbox:home-01")
    const seen: Array<{ key: string; hash: string }> = []

    const outbox1 = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 2,
        fetch: (async () => new Response(JSON.stringify({ error: "bad_gateway" }), { status: 502 })) as unknown as typeof fetch
      },
      {
        storage: storage1,
        maxAttempts: 1,
        generateId: () => "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
      }
    )

    await expect(outbox1.send({ prompt: "run tests" })).rejects.toThrow("502")
    expect(outbox1.pending()).toHaveLength(1)
    const persisted = outbox1.pending()[0]!

    // Simulate reload / second instance reading from the same persistent storage.
    const storage2 = new WebStorageOutboxStorage(rawStorage, "cmux:v3:outbox:home-01")
    const outbox2 = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 2,
        fetch: (async (_url: string, init?: RequestInit) => {
          const headers = (init?.headers ?? {}) as Record<string, string>
          seen.push({
            key: headers["x-cmux-idempotency-key"]!,
            hash: headers["x-cmux-request-hash"]!
          })
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              chunks: [{ ok: true }],
              idempotent_replay: false,
              woke_from_disk: false,
              woke_from_frozen: false
            }),
            { status: 200 }
          )
        }) as unknown as typeof fetch
      },
      { storage: storage2 }
    )

    expect(outbox2.pending()).toHaveLength(1)
    const flushed = await outbox2.flush()
    expect(flushed).toHaveLength(1)
    expect(flushed[0]!.ok).toBe(true)
    expect(seen).toEqual([{ key: persisted.clientMsgId, hash: persisted.requestHash }])
    expect(outbox2.pending()).toHaveLength(0)
  })

  it("fails closed on 409 Conflict (request_hash mismatch) with zero retries — both locally and from server", async () => {
    let serverCalls = 0
    const conflicts: Array<IdempotencyConflictError> = []

    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 5,
        fetch: (async () => {
          serverCalls += 1
          return new Response(
            JSON.stringify({
              jsonrpc: "2.0",
              id: "msg-collision-1",
              error: {
                code: -32005,
                message: "client_msg_id was previously used with a different method or payload",
                data: { tag: "idempotency_payload_mismatch" }
              }
            }),
            { status: 409, headers: { "content-type": "application/json" } }
          )
        }) as unknown as typeof fetch
      },
      {
        maxAttempts: 4,
        sleep: async () => {},
        onConflict: (err) => conflicts.push(err)
      }
    )

    // 1. Local fail-closed check before even hitting the wire.
    outbox.enqueue({ clientMsgId: "local-dup-1", prompt: "original prompt" })
    expect(() => outbox.enqueue({ clientMsgId: "local-dup-1", prompt: "tampered prompt" })).toThrow(
      IdempotencyConflictError
    )
    expect(serverCalls).toBe(0)

    // 2. Server-side 409 Conflict fail-closed: zero retries, removes conflicted entry.
    await expect(
      outbox.send({ clientMsgId: "msg-collision-1", prompt: "different payload" })
    ).rejects.toBeInstanceOf(IdempotencyConflictError)

    expect(serverCalls).toBe(1)
    expect(conflicts).toHaveLength(2)
    expect(outbox.pending().some((e) => e.clientMsgId === "msg-collision-1")).toBe(false)
  })

  it("throws StaleFencingEpochError fail-closed on 409 stale_fencing_epoch without retry storm", async () => {
    let calls = 0
    const staleEvents: Array<StaleFencingEpochError> = []
    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 2,
        fetch: (async () => {
          calls += 1
          return new Response(
            JSON.stringify({
              jsonrpc: "2.0",
              id: "msg-stale",
              error: { code: -32003, message: "stale fencing epoch 2", data: { tag: "stale_fencing_epoch" } }
            }),
            { status: 409 }
          )
        }) as unknown as typeof fetch
      },
      {
        maxAttempts: 4,
        onStaleFencingEpoch: (err) => staleEvents.push(err)
      }
    )

    await expect(outbox.send({ clientMsgId: "msg-stale", prompt: "hi" })).rejects.toBeInstanceOf(
      StaleFencingEpochError
    )
    expect(calls).toBe(1)
    expect(staleEvents).toHaveLength(1)
  })

  it("dead-letters deterministic 4xx payload errors (400/404/413/422) while retaining 401 for auth refresh", async () => {
    const deadLettered: Array<{ id: string; status: number }> = []
    let nextStatus = 422
    let fetchCalls = 0
    const rawStorage = createMockWebStorage()
    const storage = new WebStorageOutboxStorage(rawStorage, "cmux:v3:outbox:4xx")

    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 2,
        fetch: (async () => {
          fetchCalls += 1
          return new Response(JSON.stringify({ error: `err_${nextStatus}` }), { status: nextStatus })
        }) as unknown as typeof fetch
      },
      {
        storage,
        maxAttempts: 4,
        sleep: async () => {},
        onDeadLetter: (entry, err) => deadLettered.push({ id: entry.clientMsgId, status: err.status })
      }
    )

    for (const status of [400, 404, 413, 422]) {
      nextStatus = status
      await expect(outbox.send({ clientMsgId: `bad-${status}`, prompt: "bad payload" })).rejects.toBeInstanceOf(
        CloudV3HttpError
      )
    }
    expect(fetchCalls).toBe(4) // Zero retries on permanent 4xx!
    expect(deadLettered).toEqual([
      { id: "bad-400", status: 400 },
      { id: "bad-404", status: 404 },
      { id: "bad-413", status: 413 },
      { id: "bad-422", status: 422 }
    ])
    expect(outbox.pending()).toHaveLength(0)
    expect(storage.load()).toHaveLength(0)

    // 401 Unauthorized is NOT dead-lettered (retained in outbox so caller can refresh token and flush).
    nextStatus = 401
    await expect(outbox.send({ clientMsgId: "auth-401", prompt: "needs refresh" })).rejects.toBeInstanceOf(
      CloudV3HttpError
    )
    expect(fetchCalls).toBe(5)
    expect(outbox.pending().map((e) => e.clientMsgId)).toEqual(["auth-401"])
  })

  it("enforces per-clientMsgId single-flight lock so concurrent send() and flush() never double-dispatch", async () => {
    let postCount = 0
    let tokenCalls = 0
    let releaseRpc!: () => void
    const rpcGate = new Promise<void>((resolve) => {
      releaseRpc = resolve
    })

    const outbox = new PromptOutbox({
      baseUrl: "https://mux.test",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => {
        tokenCalls += 1
        return "tok-once"
      },
      fencingEpoch: () => 2,
      fetch: (async () => {
        postCount += 1
        await rpcGate
        return new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-01",
            chunks: [{ ok: true }],
            idempotent_replay: false,
            woke_from_disk: false,
            woke_from_frozen: false
          }),
          { status: 200 }
        )
      }) as unknown as typeof fetch
    })

    const pSend1 = outbox.send({ clientMsgId: "sf-msg-1", prompt: "hello" })
    const pSend2 = outbox.send({ clientMsgId: "sf-msg-1", prompt: "hello" })
    const pFlush = outbox.flush()
    releaseRpc()

    const [r1, r2, flushRes] = await Promise.all([pSend1, pSend2, pFlush])
    expect(postCount).toBe(1)
    expect(tokenCalls).toBe(1) // ctx.token() called strictly once per sendOnce().
    expect(r1.ok).toBe(true)
    expect(r2.ok).toBe(true)
    expect(flushRes).toHaveLength(1)
    expect(flushRes[0]!.ok).toBe(true)
    expect(outbox.pending()).toHaveLength(0)
  })

  it("survives WebStorage QuotaExceededError after 200 OK and clamps loaded storage entries to maxEntries", async () => {
    const storageErrors: Array<Error> = []
    const quotaStorage: WebStorageLike = {
      getItem: () => null,
      setItem: () => {
        const err = new Error("QuotaExceededError")
        err.name = "QuotaExceededError"
        throw err
      }
    }

    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1,
        fetch: (async () =>
          new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              chunks: [{ text: "saved" }],
              idempotent_replay: false,
              woke_from_disk: false,
              woke_from_frozen: false
            }),
            { status: 200 }
          )) as unknown as typeof fetch
      },
      {
        storage: new WebStorageOutboxStorage(quotaStorage, "cmux:v3:quota", {
          onStorageError: (err) => storageErrors.push(err)
        })
      }
    )

    const reply = await outbox.send({ clientMsgId: "quota-msg-1", prompt: "hello" })
    expect(reply.ok).toBe(true)
    expect(outbox.pending()).toHaveLength(0)
    expect(storageErrors.length).toBeGreaterThanOrEqual(1)

    // Pre-populated storage exceeding maxEntries is clamped to maxEntries on load.
    const mem = new MemoryOutboxStorage()
    const seed: Array<OutboxEntry> = [1, 2, 3, 4].map((n) => ({
      clientMsgId: `seed-${n}`,
      requestHash: computeIdempotencyRequestHash({ method: "acpmux.chat.send", prompt: `p-${n}` }),
      method: "acpmux.chat.send",
      prompt: `p-${n}`,
      createdAtMs: n,
      attempts: 0
    }))
    mem.save(seed)

    const clampedOutbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 1
      },
      { storage: mem, maxEntries: 2 }
    )
    expect(clampedOutbox.pending().map((e) => e.clientMsgId)).toEqual(["seed-1", "seed-2"])
  })

  it("never dead-letters entries on captive-portal responses (511, 302, 200/401/404/409 text/html) and preserves FIFO queue on flush()", async () => {
    const portals: Array<CaptivePortalInfo> = []
    const deadLetters: Array<string> = []
    let conflicts = 0
    let stales = 0
    let fetchCalls = 0
    let portalCleared = false
    const portalResponses: Array<() => Response> = [
      () => new Response("<html>511</html>", { status: 511, headers: { "content-type": "text/html" } }),
      () => new Response(null, { status: 302, headers: { location: "https://portal.hotel-wifi.example/login" } }),
      () => new Response("<html>200 Login</html>", { status: 200, headers: { "content-type": "text/html" } }),
      () => new Response("<html>401 Login</html>", { status: 401, headers: { "content-type": "text/html" } }),
      () => new Response("<html>404 Portal</html>", { status: 404, headers: { "content-type": "text/html" } }),
      () => new Response("<html>409 Portal</html>", { status: 409, headers: { "content-type": "text/html" } })
    ]
    let respIdx = 0
    const delivered: Array<{ key: string; hash: string }> = []

    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 2,
        fetch: (async (_url: string, init?: RequestInit) => {
          fetchCalls += 1
          expect(init?.redirect).toBe("manual")
          if (!portalCleared) {
            const factory = portalResponses[Math.min(respIdx, portalResponses.length - 1)]!
            respIdx += 1
            return factory()
          }
          const headers = (init?.headers ?? {}) as Record<string, string>
          delivered.push({
            key: headers["x-cmux-idempotency-key"]!,
            hash: headers["x-cmux-request-hash"]!
          })
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              chunks: [{ ok: true }],
              idempotent_replay: false,
              woke_from_disk: false,
              woke_from_frozen: false
            }),
            { status: 200, headers: { "content-type": "application/json" } }
          )
        }) as unknown as typeof fetch
      },
      {
        maxAttempts: 1,
        onCaptivePortal: (info) => portals.push(info),
        onDeadLetter: (entry) => deadLetters.push(entry.clientMsgId),
        onConflict: () => {
          conflicts += 1
        },
        onStaleFencingEpoch: () => {
          stales += 1
        }
      }
    )

    for (let i = 0; i < portalResponses.length; i += 1) {
      await expect(outbox.send({ clientMsgId: `portal-msg-${i}`, prompt: `prompt-${i}` })).rejects.toBeInstanceOf(
        CaptivePortalError
      )
    }

    expect(deadLetters).toEqual([])
    expect(conflicts).toBe(0)
    expect(stales).toBe(0)
    expect(portals).toHaveLength(portalResponses.length)
    expect(outbox.pending()).toHaveLength(portalResponses.length)

    // flush() while portal is still active stops on first entry so remaining FIFO entries are not hammered.
    const callsBeforeFlush = fetchCalls
    const blockedFlush = await outbox.flush()
    expect(blockedFlush).toHaveLength(1)
    expect(blockedFlush[0]!.ok).toBe(false)
    expect(blockedFlush[0]!.error).toBeInstanceOf(CaptivePortalError)
    expect(fetchCalls).toBe(callsBeforeFlush + 1)

    // Once portal clears, flush() delivers every preserved entry with its exact original key + hash!
    const expectedKeysAndHashes = outbox.pending().map((e) => ({ key: e.clientMsgId, hash: e.requestHash }))
    portalCleared = true
    const okFlush = await outbox.flush()
    expect(okFlush).toHaveLength(portalResponses.length)
    expect(okFlush.every((item) => item.ok)).toBe(true)
    expect(delivered).toEqual(expectedKeysAndHashes)
    expect(outbox.pending()).toHaveLength(0)
  })

  it("throws CaptivePortalError after 1 attempt even with default maxAttempts=4 (no tight retry storm) while keeping entry queued", async () => {
    let calls = 0
    let portalCallbacks = 0
    let portalCleared = false

    const outbox = new PromptOutbox(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok",
        fencingEpoch: () => 2,
        fetch: (async () => {
          calls += 1
          if (!portalCleared) {
            return new Response("<html>Hotel Wi-Fi</html>", {
              status: 511,
              headers: { "content-type": "text/html" }
            })
          }
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              chunks: [{ ok: true }],
              idempotent_replay: false,
              woke_from_disk: false,
              woke_from_frozen: false
            }),
            { status: 200, headers: { "content-type": "application/json" } }
          )
        }) as unknown as typeof fetch
      },
      {
        // Default maxAttempts (4): must NOT burn 4 attempts in a tight loop on CaptivePortalError!
        sleep: async () => {},
        onCaptivePortal: () => {
          portalCallbacks += 1
        }
      }
    )

    await expect(outbox.send({ clientMsgId: "single-attempt-portal", prompt: "hello" })).rejects.toBeInstanceOf(
      CaptivePortalError
    )
    expect(calls).toBe(1)
    expect(portalCallbacks).toBe(1)
    expect(outbox.pending().map((e) => e.clientMsgId)).toEqual(["single-attempt-portal"])
    expect(outbox.pending()[0]!.attempts).toBe(1)

    portalCleared = true
    const flushed = await outbox.flush()
    expect(flushed).toHaveLength(1)
    expect(flushed[0]!.ok).toBe(true)
    expect(outbox.pending()).toHaveLength(0)
  })
})
