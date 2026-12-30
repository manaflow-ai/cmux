import { describe, expect, it } from "bun:test"
import {
  canonicalJsonStringify,
  computeIdempotencyRequestHash,
  IdempotencyConflictError,
  PromptOutbox,
  sha256Hex,
  StaleFencingEpochError,
  WebStorageOutboxStorage,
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
})
