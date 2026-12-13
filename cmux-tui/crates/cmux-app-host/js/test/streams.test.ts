// An app reads a stream it opened (FEEDBACK 5: `terminal.attach` items with the cursor).
import { describe, expect, test } from "bun:test"
import { app, FakeHost } from "./fake-host.ts"

const OPEN = { ok: true, body: { value: { stream_id: "stream_00000000000000000000000000000001" } } }

describe("streams", () => {
  test("an op called with an item callback opens a stream and hands items over in order", async () => {
    const host = new FakeHost(app(`
      globalThis.seen = []
      globalThis.open = async () => {
        const s = await cmux.terminal.attach({ terminal: "term_1" }, (item) => seen.push(item.render.cursor.x))
        globalThis.stream = s
        s.ended.then((end) => seen.push("end:" + end.reason))
        return s.value.stream_id
      }
      return {}`))
    host.handlers["terminal.attach"] = () => OPEN
    const id = await (host.global as any).open()
    expect(id).toBe("stream_00000000000000000000000000000001")
    const [sub, open] = [...host.streams][0]!
    expect(open.name).toBe("terminal.attach")
    expect(open.params).toEqual({ terminal: "term_1" })
    // An item is an ordinary call nowhere: the open went out as a stream, never as `call`.
    expect(host.calls.map((c) => c.name)).toEqual(["terminal.attach"])
    host.item(sub, { kind: "patch", render: { cursor: { x: 3, y: 0 } } })
    host.item(sub, { kind: "patch", render: { cursor: { x: 4, y: 0 } } })
    host.end(sub, { reason: "closed" })
    await Promise.resolve()
    expect((host.global as any).seen).toEqual([3, 4, "end:closed"])
  })

  test("close() unsubscribes, settles ended as canceled and drops later items", async () => {
    const host = new FakeHost(app(`
      globalThis.seen = []
      globalThis.open = async () => {
        const s = await cmux.stream("terminal.attach", { terminal: "term_1" }, (item) => seen.push(item))
        s.ended.then((end) => seen.push("end:" + end.reason))
        globalThis.close = () => s.close()
      }
      return {}`))
    host.handlers["terminal.attach"] = () => OPEN
    await (host.global as any).open()
    const [sub] = [...host.streams][0]!
    ;(host.global as any).close()
    expect(host.streams.has(sub)).toBe(false)
    host.global.__cmuxAppEvent(sub, JSON.stringify({ item: "late" }))
    await Promise.resolve()
    expect((host.global as any).seen).toEqual(["end:canceled"])
  })

  test("a refused open rejects and ends the stream with the error", async () => {
    const host = new FakeHost(app(`
      globalThis.open = () => cmux.terminal.attach({ terminal: "term_1" }, () => {}).then(() => "open", (e) => e.code)
      return {}`))
    host.handlers["terminal.attach"] = () => ({ ok: false, body: { code: "scope.missing", message: "no terminal:execute", retryable: false } })
    expect(await (host.global as any).open()).toBe("scope.missing")
    // The refused stream's slot is freed (the VM caps open streams and subscriptions together).
    expect(host.streams.size).toBe(0)
  })

  test("an abort signal closes the stream, and rejects an open still in flight", async () => {
    const host = new FakeHost(app(`
      const listeners = []
      const signal = { aborted: false, addEventListener: (_, fn) => listeners.push(fn), removeEventListener: (_, fn) => listeners.splice(listeners.indexOf(fn), 1) }
      globalThis.controller = { abort: () => { signal.aborted = true; listeners.slice().forEach((fn) => fn()) } }
      globalThis.open = () => cmux.terminal.attach({ terminal: "term_1" }, () => {}, { signal }).then(() => "open", (e) => e.code)
      return {}`))
    let answer: (r: unknown) => void = () => {}
    host.handlers["terminal.attach"] = () => new Promise((resolve) => (answer = resolve))
    const opened = (host.global as any).open()
    expect(host.streams.size).toBe(1)
    ;(host.global as any).controller.abort()
    expect(await opened).toBe("aborted")
    expect(host.streams.size).toBe(0)
    answer(OPEN)
  })

  test("a stream closed before its open is answered resolves already ended, canceled", async () => {
    const host = new FakeHost(app(`
      globalThis.seen = []
      return { render: () => {
        cmux.terminal.attach({ terminal: "term_1" }, () => {}).then(
          (s) => s.ended.then((end) => seen.push("ended:" + end.reason)),
          (e) => seen.push("rejected:" + e.code))
        return Text("x")
      } }`))
    let answer: (r: unknown) => void = () => {}
    host.handlers["terminal.attach"] = () => new Promise((resolve) => (answer = resolve))
    host.mount("m1", "render")
    host.global.__cmuxAppUnmount("m1")
    expect(host.streams.size).toBe(0)
    answer({ ok: false, body: { code: "aborted", message: "the app closed the stream", retryable: false } })
    for (let i = 0; i < 5; i++) await Promise.resolve()
    expect((host.global as any).seen).toEqual(["ended:canceled"])
  })

  test("a stream opened in a mount closes with the mount", async () => {
    const host = new FakeHost(app(`
      return { render: () => { cmux.terminal.attach({ terminal: "term_1" }, () => {}); return Text("x") } }`))
    host.handlers["terminal.attach"] = () => OPEN
    host.mount("m1", "render")
    await Promise.resolve()
    expect(host.streams.size).toBe(1)
    host.global.__cmuxAppUnmount("m1")
    expect(host.streams.size).toBe(0)
  })
})
