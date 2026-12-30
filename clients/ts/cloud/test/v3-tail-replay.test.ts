import { describe, expect, it } from "bun:test"
import {
  CloudV3HttpError,
  StaleFencingEpochError,
  TailReplayClient,
  type HomeTailFrame,
  type HomeTailPage
} from "../src/index.ts"

function makeFrames(startSeq: number, endSeq: number): Array<HomeTailFrame> {
  const frames: Array<HomeTailFrame> = []
  for (let seq = startSeq; seq <= endSeq; seq += 1) {
    frames.push({
      seq,
      ts_unix_ms: 1_700_000_000_000 + seq * 100,
      event: "chat.delta",
      payload: { text: `msg-${seq}` }
    })
  }
  return frames
}

describe("Cloud v3 TailReplayClient (slow-Wi-Fi tail-first replay)", () => {
  it("hydrates the latest tail page first with auth/fencing headers and zero query secrets", async () => {
    const requests: Array<{ url: string; headers: Record<string, string> }> = []
    const page: HomeTailPage = {
      ok: true,
      vm_id: "home-01",
      frames: makeFrames(46, 50),
      oldest_seq: 1,
      newest_seq: 50,
      next_after_seq: 50,
      next_before_seq: 46,
      has_more_before: true,
      has_more_after: false,
      truncated: false,
      buffer_bytes: 2048
    }

    const client = new TailReplayClient({
      baseUrl: "https://mux.test/",
      vmId: "home-01",
      tenantId: "tenant-alpha",
      token: () => "secret-token-xyz",
      fencingEpoch: () => 7,
      fetch: (async (url: string, init?: RequestInit) => {
        requests.push({ url, headers: (init?.headers ?? {}) as Record<string, string> })
        return new Response(JSON.stringify(page), {
          status: 200,
          headers: { "content-type": "application/json" }
        })
      }) as unknown as typeof fetch
    })

    const result = await client.hydrateTail(5)
    expect(result.frames.map((f) => f.seq)).toEqual([46, 47, 48, 49, 50])
    expect(client.getLastSeenSeq()).toBe(50)
    expect(client.getState().hasMoreBefore).toBe(true)
    expect(client.getState().nextBeforeSeq).toBe(46)

    expect(requests).toHaveLength(1)
    expect(requests[0]!.url).toBe("https://mux.test/v1/homes/home-01/tail?limit=5")
    expect(requests[0]!.url).not.toContain("secret-token")
    expect(requests[0]!.headers.authorization).toBe("Bearer secret-token-xyz")
    expect(requests[0]!.headers["x-cmux-tenant-id"]).toBe("tenant-alpha")
    expect(requests[0]!.headers["x-cmux-fencing-epoch"]).toBe("7")
  })

  it("supports lazy backward pagination (before_seq), deduplicates frames, and coalesces concurrent scroll-up loads", async () => {
    const urls: Array<string> = []
    let releaseOlder!: () => void
    const olderGate = new Promise<void>((resolve) => {
      releaseOlder = resolve
    })

    const client = new TailReplayClient({
      baseUrl: "https://mux.test",
      vmId: "home-01",
      tenantId: "tenant-alpha",
      token: () => "tok",
      fencingEpoch: () => 3,
      fetch: (async (url: string) => {
        urls.push(url)
        const parsed = new URL(url)
        const beforeSeq = parsed.searchParams.get("before_seq")
        if (!beforeSeq) {
          const initial: HomeTailPage = {
            ok: true,
            vm_id: "home-01",
            frames: makeFrames(8, 10),
            oldest_seq: 1,
            newest_seq: 10,
            next_after_seq: 10,
            next_before_seq: 8,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 512
          }
          return new Response(JSON.stringify(initial), { status: 200 })
        }
        if (beforeSeq === "8") {
          await olderGate
          // Include overlapping seq 8 to verify deduplication.
          const older: HomeTailPage = {
            ok: true,
            vm_id: "home-01",
            frames: makeFrames(5, 8),
            oldest_seq: 1,
            newest_seq: 10,
            next_after_seq: 10,
            next_before_seq: 5,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 512
          }
          return new Response(JSON.stringify(older), { status: 200 })
        }
        const oldest: HomeTailPage = {
          ok: true,
          vm_id: "home-01",
          frames: makeFrames(1, 4),
          oldest_seq: 1,
          newest_seq: 10,
          next_after_seq: 10,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 512
        }
        return new Response(JSON.stringify(oldest), { status: 200 })
      }) as unknown as typeof fetch
    })

    await client.hydrateTail(3)

    // Fire two concurrent loadOlder() calls — must coalesce into a single HTTP request.
    const p1 = client.loadOlder(4)
    const p2 = client.loadOlder(4)
    releaseOlder()
    const [r1, r2] = await Promise.all([p1, p2])
    expect(r1).toEqual(r2)
    expect(urls).toEqual([
      "https://mux.test/v1/homes/home-01/tail?limit=3",
      "https://mux.test/v1/homes/home-01/tail?limit=4&before_seq=8"
    ])
    expect(client.getState().frames.map((f) => f.seq)).toEqual([5, 6, 7, 8, 9, 10])

    // Next backward page reaches beginning of buffer.
    const finalPage = await client.loadOlder(4)
    expect(finalPage?.has_more_before).toBe(false)
    expect(client.getState().frames.map((f) => f.seq)).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])

    // Once hasMoreBefore is false, loadOlder returns null without firing HTTP.
    expect(await client.loadOlder(4)).toBeNull()
    expect(urls).toHaveLength(3)
  })

  it("supports forward delta catch-up (after_seq), detects truncation, and deduplicates live frames", async () => {
    const client = new TailReplayClient({
      baseUrl: "https://mux.test",
      vmId: "home-02",
      tenantId: "tenant-alpha",
      token: () => "tok",
      fencingEpoch: () => 2,
      fetch: (async (url: string) => {
        const parsed = new URL(url)
        const afterSeq = parsed.searchParams.get("after_seq")
        if (afterSeq === "10") {
          const delta: HomeTailPage = {
            ok: true,
            vm_id: "home-02",
            frames: makeFrames(15, 17),
            oldest_seq: 15,
            newest_seq: 17,
            next_after_seq: 17,
            next_before_seq: 15,
            has_more_before: false,
            has_more_after: false,
            truncated: true,
            buffer_bytes: 256
          }
          return new Response(JSON.stringify(delta), { status: 200 })
        }
        const initial: HomeTailPage = {
          ok: true,
          vm_id: "home-02",
          frames: makeFrames(9, 10),
          oldest_seq: 9,
          newest_seq: 10,
          next_after_seq: 10,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 128
        }
        return new Response(JSON.stringify(initial), { status: 200 })
      }) as unknown as typeof fetch
    })

    await client.hydrateTail(2)
    expect(client.ingestLiveFrame(makeFrames(10, 10)[0]!)).toBe(false)
    expect(client.ingestLiveFrame(makeFrames(11, 11)[0]!)).toBe(true)
    expect(client.getLastSeenSeq()).toBe(11)

    const delta = await client.catchUpAfter(10, 10)
    expect(delta.truncated).toBe(true)
    expect(client.getState().truncated).toBe(true)
    expect(client.getState().frames.map((f) => f.seq)).toEqual([9, 10, 11, 15, 16, 17])
  })

  it("throws StaleFencingEpochError fail-closed on 409", async () => {
    const client = new TailReplayClient({
      baseUrl: "https://mux.test",
      vmId: "home-01",
      tenantId: "tenant-alpha",
      token: () => "tok",
      fencingEpoch: () => 1,
      fetch: (async () =>
        new Response(JSON.stringify({ error: "stale_fencing_epoch" }), {
          status: 409,
          headers: { "content-type": "application/json" }
        })) as unknown as typeof fetch
    })

    await expect(client.hydrateTail(10)).rejects.toBeInstanceOf(StaleFencingEpochError)
  })

  it("never advances lastDeliveredSeq to page.newest_seq during loadOlder() or partial catchUpAfter()", async () => {
    const requestedAfterSeqs: Array<string | null> = []
    const client = new TailReplayClient({
      baseUrl: "https://mux.test",
      vmId: "home-cursor",
      tenantId: "tenant-alpha",
      token: () => "tok",
      fencingEpoch: () => 2,
      fetch: (async (url: string) => {
        const parsed = new URL(url)
        const beforeSeq = parsed.searchParams.get("before_seq")
        const afterSeq = parsed.searchParams.get("after_seq")
        if (beforeSeq === "8") {
          // Server head has moved ahead to 25 while scrolling backward.
          const older: HomeTailPage = {
            ok: true,
            vm_id: "home-cursor",
            frames: makeFrames(5, 7),
            oldest_seq: 1,
            newest_seq: 25,
            next_after_seq: 25,
            next_before_seq: 5,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 512
          }
          return new Response(JSON.stringify(older), { status: 200 })
        }
        if (afterSeq !== null) {
          requestedAfterSeqs.push(afterSeq)
          if (afterSeq === "10") {
            const partial: HomeTailPage = {
              ok: true,
              vm_id: "home-cursor",
              frames: makeFrames(11, 12),
              oldest_seq: 1,
              newest_seq: 25,
              next_after_seq: 12,
              next_before_seq: 11,
              has_more_before: true,
              has_more_after: true,
              truncated: false,
              buffer_bytes: 512
            }
            return new Response(JSON.stringify(partial), { status: 200 })
          }
          const rest: HomeTailPage = {
            ok: true,
            vm_id: "home-cursor",
            frames: makeFrames(13, 14),
            oldest_seq: 1,
            newest_seq: 14,
            next_after_seq: 14,
            next_before_seq: 13,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 512
          }
          return new Response(JSON.stringify(rest), { status: 200 })
        }
        const initial: HomeTailPage = {
          ok: true,
          vm_id: "home-cursor",
          frames: makeFrames(8, 10),
          oldest_seq: 1,
          newest_seq: 10,
          next_after_seq: 10,
          next_before_seq: 8,
          has_more_before: true,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 256
        }
        return new Response(JSON.stringify(initial), { status: 200 })
      }) as unknown as typeof fetch
    })

    await client.hydrateTail(3)
    expect(client.getLastSeenSeq()).toBe(10)

    // Scrolling backward sees server newest_seq=25, but lastDeliveredSeq must stay 10!
    await client.loadOlder(3)
    expect(client.getLastSeenSeq()).toBe(10)
    expect(client.getState().serverNewestSeq).toBe(25)

    // Partial catch-up delivers 11..12 with has_more_after=true and newest_seq=25 -> must advance only to 12!
    await client.catchUpAfter(undefined, 2)
    expect(client.getLastSeenSeq()).toBe(12)
    expect(client.getState().hasMoreAfter).toBe(true)

    // Next default catchUpAfter() resumes at 12, NOT 25!
    await client.catchUpAfter(undefined, 2)
    expect(requestedAfterSeqs).toEqual(["10", "12"])
    expect(client.getLastSeenSeq()).toBe(14)
  })

  it("clears sortedFrames on empty hydrateTail(), preserves concurrent live frames, and ignores stale loadOlder() across generations", async () => {
    let releaseHydrate2!: () => void
    const hydrate2Gate = new Promise<void>((resolve) => {
      releaseHydrate2 = resolve
    })
    let releaseStaleOlder!: () => void
    const staleOlderGate = new Promise<void>((resolve) => {
      releaseStaleOlder = resolve
    })
    let hydrateCall = 0

    const client = new TailReplayClient({
      baseUrl: "https://mux.test",
      vmId: "home-gen",
      tenantId: "tenant-alpha",
      token: () => "tok",
      fencingEpoch: () => 1,
      fetch: (async (url: string) => {
        const parsed = new URL(url)
        if (parsed.searchParams.get("before_seq") === "8") {
          await staleOlderGate
          const stalePage: HomeTailPage = {
            ok: true,
            vm_id: "home-gen",
            frames: makeFrames(1, 7),
            oldest_seq: 1,
            newest_seq: 10,
            next_after_seq: 10,
            next_before_seq: 1,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 512
          }
          return new Response(JSON.stringify(stalePage), { status: 200 })
        }
        hydrateCall += 1
        if (hydrateCall === 1) {
          const p1: HomeTailPage = {
            ok: true,
            vm_id: "home-gen",
            frames: makeFrames(8, 10),
            oldest_seq: 1,
            newest_seq: 10,
            next_after_seq: 10,
            next_before_seq: 8,
            has_more_before: true,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 256
          }
          return new Response(JSON.stringify(p1), { status: 200 })
        }
        if (hydrateCall === 2) {
          await hydrate2Gate
          const p2: HomeTailPage = {
            ok: true,
            vm_id: "home-gen",
            frames: makeFrames(8, 10),
            oldest_seq: 8,
            newest_seq: 10,
            next_after_seq: 10,
            next_before_seq: null,
            has_more_before: false,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 256
          }
          return new Response(JSON.stringify(p2), { status: 200 })
        }
        // Call 3: empty tail page.
        const empty: HomeTailPage = {
          ok: true,
          vm_id: "home-gen",
          frames: [],
          oldest_seq: 0,
          newest_seq: 0,
          next_after_seq: null,
          next_before_seq: null,
          has_more_before: false,
          has_more_after: false,
          truncated: false,
          buffer_bytes: 0
        }
        return new Response(JSON.stringify(empty), { status: 200 })
      }) as unknown as typeof fetch
    })

    await client.hydrateTail(3)
    expect(client.getState().frames.map((f) => f.seq)).toEqual([8, 9, 10])

    // Start loadOlder() in generation 1, then start hydrateTail() and receive live frame 11 while hydrateTail() is in flight!
    const olderPromise = client.loadOlder(7)
    const hydrate2Promise = client.hydrateTail(3)
    expect(client.ingestLiveFrame(makeFrames(11, 11)[0]!)).toBe(true)

    releaseHydrate2()
    await hydrate2Promise
    // Live frame 11 (> page.newest_seq 10) must be preserved and lastDeliveredSeq must not regress!
    expect(client.getState().frames.map((f) => f.seq)).toEqual([8, 9, 10, 11])
    expect(client.getLastSeenSeq()).toBe(11)
    expect(client.getState().hasMoreBefore).toBe(false)

    // Now release the stale loadOlder() from generation 1 -> MUST be ignored!
    releaseStaleOlder()
    expect(await olderPromise).toBeNull()
    expect(client.getState().frames.map((f) => f.seq)).toEqual([8, 9, 10, 11])
    expect(client.getState().hasMoreBefore).toBe(false)
    expect(client.getState().nextBeforeSeq).toBeNull()

    // Empty hydrateTail() MUST clear sortedFrames (no stale frames) while never regressing lastDeliveredSeq.
    await client.hydrateTail(3)
    expect(client.getState().frames).toEqual([])
    expect(client.getLastSeenSeq()).toBe(11)
  })

  it("rejects malformed numeric pagination fields in parseTailPage()", async () => {
    const client = new TailReplayClient({
      baseUrl: "https://mux.test",
      vmId: "home-bad",
      tenantId: "tenant-alpha",
      token: () => "tok",
      fencingEpoch: () => 1,
      fetch: (async () =>
        new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-bad",
            frames: [],
            oldest_seq: -1,
            newest_seq: 10,
            next_after_seq: null,
            next_before_seq: 1.5,
            has_more_before: false,
            has_more_after: false,
            truncated: false,
            buffer_bytes: 0
          }),
          { status: 200 }
        )) as unknown as typeof fetch
    })

    await expect(client.hydrateTail(5)).rejects.toBeInstanceOf(CloudV3HttpError)
  })
})
