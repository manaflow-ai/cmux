import { describe, expect, it } from "bun:test"
import { CloudV3HttpError, ReadCursorSync, StaleFencingEpochError } from "../src/index.ts"

function createManualClock() {
  let nextId = 1
  const timers = new Map<number, { fn: () => void; ms: number }>()
  return {
    setTimer: (fn: () => void, ms: number) => {
      const id = nextId++
      timers.set(id, { fn, ms })
      return id as unknown as ReturnType<typeof setTimeout>
    },
    clearTimer: (handle: ReturnType<typeof setTimeout>) => {
      timers.delete(handle as unknown as number)
    },
    pendingCount: () => timers.size,
    runAll: () => {
      const list = Array.from(timers.entries())
      timers.clear()
      for (const [, entry] of list) {
        entry.fn()
      }
    }
  }
}

describe("Cloud v3 ReadCursorSync (multi-device monotonic read-cursor)", () => {
  it("debounces rapid read advances into one monotonic request and ignores regressive seqs", async () => {
    const clock = createManualClock()
    const calls: Array<{ method: string; url: string; headers: Record<string, string>; body: Record<string, unknown> }> = []
    const changes: Array<{ sessionId: string; seq: number }> = []

    const sync = new ReadCursorSync(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok-1",
        fencingEpoch: () => 5,
        fetch: (async (url: string, init?: RequestInit) => {
          const body = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>
          calls.push({
            method: init?.method ?? "GET",
            url,
            headers: (init?.headers ?? {}) as Record<string, string>,
            body
          })
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              session_id: body.session_id,
              last_read_seq: body.last_read_seq,
              previous_seq: 0,
              advanced: true,
              updated_at_unix_ms: 1_700_000_000_000
            }),
            { status: 200 }
          )
        }) as unknown as typeof fetch
      },
      {
        debounceMs: 250,
        setTimer: clock.setTimer,
        clearTimer: clock.clearTimer,
        onCursorChange: (sessionId, seq) => changes.push({ sessionId, seq })
      }
    )

    expect(sync.markRead(10)).toBe(true)
    expect(sync.markRead(15)).toBe(true)
    expect(sync.markRead(12)).toBe(false) // Regressive seq ignored!
    expect(sync.markRead(15)).toBe(false) // Duplicate seq ignored!
    expect(sync.markRead(28)).toBe(true)
    expect(calls).toHaveLength(0) // Still inside debounce window.
    expect(clock.pendingCount()).toBe(1)

    clock.runAll()
    for (let i = 0; i < 8; i += 1) {
      await Promise.resolve()
    }

    expect(calls).toHaveLength(1)
    expect(calls[0]!.method).toBe("PUT")
    expect(calls[0]!.url).toBe("https://mux.test/v1/homes/home-01/read-cursor")
    expect(calls[0]!.headers["x-cmux-fencing-epoch"]).toBe("5")
    expect(calls[0]!.body).toEqual({
      session_id: "default",
      last_read_seq: 28,
      fencing_epoch: 5,
      tenant_id: "tenant-1"
    })
    expect(sync.getLastReadSeq()).toBe(28)
    expect(sync.getSyncedSeq()).toBe(28)
    expect(changes).toEqual([
      { sessionId: "default", seq: 10 },
      { sessionId: "default", seq: 15 },
      { sessionId: "default", seq: 28 }
    ])
    sync.dispose()
  })

  it("rejects stale fencing_epoch locally and on server 409 without regressing cursor state", async () => {
    let epoch = 6
    let httpCalls = 0
    const staleReports: Array<{ attempted: number; active: number; hasErr: boolean }> = []

    const sync = new ReadCursorSync(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok-1",
        fencingEpoch: () => epoch,
        fetch: (async () => {
          httpCalls += 1
          return new Response(JSON.stringify({ error: "stale_fencing_epoch" }), { status: 409 })
        }) as unknown as typeof fetch
      },
      {
        debounceMs: 0,
        onStaleFencingEpoch: (attempted, active, err) => {
          staleReports.push({ attempted, active, hasErr: Boolean(err) })
        }
      }
    )

    // Local stale epoch (< 6) is rejected before any network call.
    expect(sync.markRead(40, { fencingEpoch: 5 })).toBe(false)
    expect(sync.applyRemoteCursor(42, 4)).toBe(false)
    expect(httpCalls).toBe(0)
    expect(sync.getLastReadSeq()).toBe(0)
    expect(staleReports).toEqual([
      { attempted: 5, active: 6, hasErr: false },
      { attempted: 4, active: 6, hasErr: false }
    ])

    // Valid local epoch that server rejects with 409 fails closed with StaleFencingEpochError.
    expect(sync.markRead(50, { fencingEpoch: 6 })).toBe(true)
    await expect(sync.flush()).rejects.toBeInstanceOf(StaleFencingEpochError)
    expect(httpCalls).toBe(1)
    expect(staleReports[2]?.hasErr).toBe(true)

    // Advance epoch after fence renewal; earlier pending epoch must not overwrite.
    epoch = 7
    expect(sync.applyRemoteCursor(65, 7)).toBe(true)
    expect(sync.getLastReadSeq()).toBe(65)
    sync.dispose()
  })

  it("merges higher multi-device cursors from server GET and PUT responses and supports POST proxy method", async () => {
    const methods: Array<string> = []
    const sync = new ReadCursorSync(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok-1",
        fencingEpoch: () => 3,
        fetch: (async (_url: string, init?: RequestInit) => {
          methods.push(init?.method ?? "GET")
          if (init?.method === "GET") {
            return new Response(
              JSON.stringify({
                ok: true,
                vm_id: "home-01",
                session_id: "default",
                last_read_seq: 42,
                updated_at_unix_ms: 100,
                cursors: [
                  { session_id: "default", last_read_seq: 42, updated_at_unix_ms: 100 },
                  { session_id: "thread-b", last_read_seq: 19, updated_at_unix_ms: 100 }
                ]
              }),
              { status: 200 }
            )
          }
          // Another device (phone) already reached seq 80!
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              session_id: "default",
              last_read_seq: 80,
              previous_seq: 80,
              advanced: false,
              updated_at_unix_ms: 200
            }),
            { status: 200 }
          )
        }) as unknown as typeof fetch
      },
      { method: "POST" }
    )

    await sync.fetchCursor()
    expect(sync.getLastReadSeq("default")).toBe(42)
    expect(sync.getLastReadSeq("thread-b")).toBe(19)

    expect(sync.markRead(55)).toBe(true)
    const reply = await sync.flush()
    expect(reply?.last_read_seq).toBe(80)
    expect(sync.getLastReadSeq("default")).toBe(80)
    expect(sync.getSyncedSeq("default")).toBe(80)
    expect(methods).toEqual(["GET", "POST"])
    sync.dispose()
  })

  it("re-arms retry timer when a newer markRead() arrives while an older flush() is in flight and fails", async () => {
    const clock = createManualClock()
    const sentSeqs: Array<number> = []
    let releaseFirst!: () => void
    const firstGate = new Promise<void>((resolve) => {
      releaseFirst = resolve
    })
    let callNum = 0

    const sync = new ReadCursorSync(
      {
        baseUrl: "https://mux.test",
        vmId: "home-01",
        tenantId: "tenant-1",
        token: () => "tok-1",
        fencingEpoch: () => 3,
        fetch: (async (_url: string, init?: RequestInit) => {
          callNum += 1
          const body = JSON.parse(String(init?.body ?? "{}")) as { last_read_seq: number }
          sentSeqs.push(body.last_read_seq)
          if (callNum === 1) {
            await firstGate
            return new Response(JSON.stringify({ error: "service_unavailable" }), { status: 503 })
          }
          return new Response(
            JSON.stringify({
              ok: true,
              vm_id: "home-01",
              session_id: "default",
              last_read_seq: body.last_read_seq,
              previous_seq: 0,
              advanced: true,
              updated_at_unix_ms: 200
            }),
            { status: 200 }
          )
        }) as unknown as typeof fetch
      },
      {
        debounceMs: 100,
        setTimer: clock.setTimer,
        clearTimer: clock.clearTimer
      }
    )

    // Start flushing seq 10.
    expect(sync.markRead(10)).toBe(true)
    const firstFlush = sync.flush()

    // While seq 10 is in flight, user advances to seq 20 and its debounce timer fires into the in-flight flush.
    expect(sync.markRead(20)).toBe(true)
    expect(clock.pendingCount()).toBe(1)
    clock.runAll()
    expect(clock.pendingCount()).toBe(0)

    // First flush (seq 10) fails with 503 -> retry timer MUST be re-armed for seq 20!
    releaseFirst()
    await expect(firstFlush).rejects.toBeInstanceOf(CloudV3HttpError)
    for (let i = 0; i < 6; i += 1) {
      await Promise.resolve()
    }
    expect(clock.pendingCount()).toBe(1)

    // Firing the re-armed timer sends seq 20 and succeeds!
    clock.runAll()
    for (let i = 0; i < 8; i += 1) {
      await Promise.resolve()
    }
    expect(sentSeqs).toEqual([10, 20])
    expect(sync.getLastReadSeq()).toBe(20)
    expect(sync.getSyncedSeq()).toBe(20)
    sync.dispose()
  })

  it("guards fetchCursor() against null/malformed entries and rejects non-safe-int server last_read_seq", async () => {
    const sync1 = new ReadCursorSync({
      baseUrl: "https://mux.test",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-1",
      fencingEpoch: () => 2,
      fetch: (async () =>
        new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-01",
            session_id: "default",
            last_read_seq: 12,
            updated_at_unix_ms: 100,
            cursors: [
              null,
              "corrupt",
              { session_id: "..", last_read_seq: 99 },
              { session_id: "bad-seq", last_read_seq: -5 },
              { session_id: "float-seq", last_read_seq: 3.14 },
              { session_id: "good-thread", last_read_seq: 27, updated_at_unix_ms: 101 }
            ]
          }),
          { status: 200 }
        )) as unknown as typeof fetch
    })

    const res = await sync1.fetchCursor()
    expect(res.cursors).toEqual([{ session_id: "good-thread", last_read_seq: 27, updated_at_unix_ms: 101 }])
    expect(sync1.getLastReadSeq("default")).toBe(12)
    expect(sync1.getLastReadSeq("good-thread")).toBe(27)
    sync1.dispose()

    // Malformed top-level last_read_seq on GET and PUT must reject with 502 CloudV3HttpError without corrupting state.
    const sync2 = new ReadCursorSync({
      baseUrl: "https://mux.test",
      vmId: "home-01",
      tenantId: "tenant-1",
      token: () => "tok-1",
      fencingEpoch: () => 2,
      fetch: (async () =>
        new Response(
          JSON.stringify({
            ok: true,
            vm_id: "home-01",
            session_id: "default",
            last_read_seq: -3,
            updated_at_unix_ms: 100
          }),
          { status: 200 }
        )) as unknown as typeof fetch
    })

    await expect(sync2.fetchCursor()).rejects.toBeInstanceOf(CloudV3HttpError)
    expect(sync2.markRead(5)).toBe(true)
    await expect(sync2.flush()).rejects.toBeInstanceOf(CloudV3HttpError)
    expect(sync2.getLastReadSeq("default")).toBe(5)
    expect(sync2.getSyncedSeq("default")).toBe(0)
    sync2.dispose()
  })
})
