import { afterEach, describe, expect, it, vi } from "vitest"
import type { Env } from "../src/env.ts"
import { PROVIDERS, sandboxProvider } from "../src/hand-providers.ts"
import { connectEnvelope, connectExitCode, e2bHands } from "../src/providers/e2b/hand.ts"
import { daytonaHands } from "../src/providers/daytona/hand.ts"

/**
 * E2B and Daytona hand adapters against recorded fakes of each vendor's REST API (no live key in
 * the fleet yet: the live create, exec and delete are not run here).
 */
type Seen = { method: string; url: URL; headers: Headers; body: unknown }
const seen: Array<Seen> = []
const fake = (route: (s: Seen) => Response | undefined) =>
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const req = new Request(input, init)
    const raw = await req.arrayBuffer()
    let body: unknown = new Uint8Array(raw)
    try {
      body = JSON.parse(new TextDecoder().decode(raw))
    } catch {}
    const s = { method: req.method, url: new URL(req.url), headers: req.headers, body }
    seen.push(s)
    return route(s) ?? Response.json({ code: "UNMOCKED" }, { status: 500 })
  })
afterEach(() => {
  seen.length = 0
  vi.restoreAllMocks()
})

const input = { name: "cmuxnp-test-hand-a", hand: "hand_a", owner: "user_owner-1", deployment: "https://api.test" }
const stream = (...msgs: Array<[number, unknown]>) => {
  const parts = msgs.map(([flags, m]) => {
    const e = connectEnvelope(m)
    e[0] = flags
    return e
  })
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0))
  let at = 0
  for (const p of parts) (out.set(p, at), (at += p.length))
  return out
}

describe("E2B hand sandboxes", () => {
  const env = { HAND_E2B_API_KEY: "test-only-key", HAND_E2B_API_URL: "https://e2b.test", HAND_E2B_DOMAIN: "e2b.test" } as unknown as Env

  it("is offered only with its key, and Freestyle still comes first", () => {
    expect(e2bHands.ready({} as Env)).toBe(false)
    expect(PROVIDERS.e2b).toBe(e2bHands)
    expect(sandboxProvider(env, "e2b")).toBe(e2bHands)
    expect(sandboxProvider({ ...env, HAND_FREESTYLE_API_KEY: "k", HAND_SANDBOX_SNAPSHOT: "s" } as Env)?.id).toBe("freestyle")
  })

  it("creates from the template with the hand tags", async () => {
    fake((s) => (s.method === "POST" && s.url.pathname === "/sandboxes" ? Response.json({ sandboxID: "sbx1", clientID: "c" }, { status: 201 }) : undefined))
    expect(await e2bHands.create(env, input)).toEqual({ id: "sbx1" })
    expect(seen[0]!.headers.get("x-api-key")).toBe("test-only-key")
    expect(seen[0]!.body).toMatchObject({ templateID: "base", secure: true, metadata: { cmux_name: input.name, cmux_hand: "hand_a", cmux_owner: "user_owner-1" } })
  })

  it("runs a command through envd and reads its exit code", async () => {
    fake((s) => {
      if (s.method === "GET" && s.url.pathname === "/sandboxes/sbx1") return Response.json({ sandboxID: "sbx1", envdAccessToken: "tok" })
      if (s.url.host === "49983-sbx1.e2b.test" && s.url.pathname === "/process.Process/Start")
        return new Response(stream([0, { event: { start: { pid: 7 } } }], [0, { event: { data: { stdout: "aGk=" } } }], [0, { event: { end: { exitCode: 3, exited: true } } }], [2, {}]))
      return undefined
    })
    expect(await e2bHands.exec(env, "sbx1", "curl -fsSL x | sh", 1000)).toBe(3)
    const run = seen[1]!
    expect(run.headers.get("x-access-token")).toBe("tok")
    expect(run.headers.get("content-type")).toBe("application/connect+json")
  })

  it("reads a 0 exit (left out of proto3 JSON) and a stream with no end event", () => {
    expect(connectExitCode(stream([0, { event: { end: { exited: true } } }]))).toBe(0)
    expect(connectExitCode(stream([0, { event: { start: { pid: 1 } } }], [2, { error: { code: "unavailable" } }]))).toBeNull()
  })

  it("pauses, deletes (404 counts) and lists only this deployment's hands", async () => {
    fake((s) => {
      if (s.url.pathname === "/sandboxes/sbx1/pause") return new Response(null, { status: 409 })
      if (s.method === "DELETE") return new Response(null, { status: 404 })
      if (s.url.pathname === "/v2/sandboxes")
        return Response.json([
          { sandboxID: "sbx1", startedAt: "2026-11-29T00:00:00Z", metadata: { cmux_name: "cmuxnp-test-hand-a", cmux_hand: "hand_a", cmux_deployment: "https://api.test" } },
          { sandboxID: "sbx2", metadata: { cmux_name: "other-hand-b", cmux_hand: "hand_b" } },
          { sandboxID: "sbx3", metadata: {} }
        ])
      return undefined
    })
    expect(await e2bHands.pause(env, "sbx1")).toBe(true)
    expect(await e2bHands.remove(env, "sbx1")).toBe(true)
    expect(await e2bHands.list(env, "cmuxnp-test-")).toEqual([{ id: "sbx1", created_at: Date.parse("2026-11-29T00:00:00Z"), hand: "hand_a", deployment: "https://api.test" }])
  })
})

describe("Daytona hand sandboxes", () => {
  const env = { HAND_DAYTONA_API_KEY: "test-only-key", HAND_DAYTONA_API_URL: "https://daytona.test/api", HAND_DAYTONA_SNAPSHOT: "cmux-hand-v1" } as unknown as Env

  it("creates with the snapshot, labels and auto-stop", async () => {
    fake((s) => (s.method === "POST" && s.url.pathname === "/api/sandbox" ? Response.json({ id: "dt1", state: "creating" }) : undefined))
    expect(await daytonaHands.create(env, input)).toEqual({ id: "dt1" })
    expect(seen[0]!.headers.get("authorization")).toBe("Bearer test-only-key")
    expect(seen[0]!.body).toMatchObject({ name: input.name, snapshot: "cmux-hand-v1", public: false, labels: { cmux_hand: "hand_a", cmux_owner: "user_owner-1" } })
  })

  it("waits for started, then runs the command and returns its exit code", async () => {
    daytonaHands.startStepMs = 1
    let reads = 0
    fake((s) => {
      if (s.method === "GET" && s.url.pathname === "/api/sandbox/dt1") return Response.json({ id: "dt1", state: ++reads < 3 ? "starting" : "started" })
      if (s.url.pathname === "/api/toolbox/dt1/toolbox/process/execute") return Response.json({ exitCode: 0, result: "ok" })
      return undefined
    })
    expect(await daytonaHands.exec(env, "dt1", "echo 'hi'", 5000)).toBe(0)
    expect(reads).toBe(3)
    expect(seen.at(-1)!.body).toEqual({ command: `bash -lc "echo 'hi'"`, timeout: 5 })
  })

  it("answers null when the sandbox fails to start", async () => {
    daytonaHands.startStepMs = 1
    fake((s) => (s.url.pathname === "/api/sandbox/dt1" ? Response.json({ id: "dt1", state: "error" }) : undefined))
    expect(await daytonaHands.exec(env, "dt1", "true", 1000)).toBeNull()
    expect(seen.some((s) => s.url.pathname.includes("/toolbox/"))).toBe(false)
  })

  it("stops, deletes and lists only this deployment's hands", async () => {
    fake((s) => {
      if (s.url.pathname === "/api/sandbox/dt1/stop") return new Response(null, { status: 200 })
      if (s.method === "DELETE") return new Response(null, { status: 404 })
      if (s.method === "GET" && s.url.pathname === "/api/sandbox")
        return Response.json([
          { id: "dt1", createdAt: "2026-11-29T00:00:00Z", labels: { cmux_name: "cmuxnp-test-hand-a", cmux_hand: "hand_a" } },
          { id: "dt2", labels: { cmux_name: "cmuxnp-test-other", cmux_hand: "hand_b" } }
        ])
      return undefined
    })
    expect(await daytonaHands.pause(env, "dt1")).toBe(true)
    expect(await daytonaHands.remove(env, "dt1")).toBe(true)
    expect(await daytonaHands.list(env, "cmuxnp-test-")).toEqual([{ id: "dt1", created_at: Date.parse("2026-11-29T00:00:00Z"), hand: "hand_a", deployment: undefined }])
  })
})
