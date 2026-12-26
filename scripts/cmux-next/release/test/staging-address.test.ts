// staging-address.ts: the rehearsal of cmux-api's undo, on a fake Cloudflare. Nothing here reaches a network.
import { afterEach, beforeEach, describe, expect, it } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { API, FRONT, HOST, QUIET_MS, back, front, readable, recover, withAddress, type Deps } from "../staging-address.ts"

const OLD = "a".repeat(40)
const config = (tags: string, routes = "") => `{ // the API Worker\n "env": { "staging": { "name": "${API}", ${routes} "migrations": [${tags}] }, "production": { "name": "cmux-api" } } }`
const TAGS = `{ "tag": "v1" }, { "tag": "v2" }`

let dir: string, apiDir: string, oldDir: string, state: string
let w: { owner: string; tag: Record<string, string>; version: string; at: number; now: number; calls: Array<string>; log: Array<string>; fail: (args: ReadonlyArray<string>) => "" | "before" | "after"; status: (path: string) => number | undefined }
const deps = (): Deps => ({
  owner: async () => w.owner,
  tag: async (worker) => w.tag[worker],
  deployedAt: async () => w.at,
  version: async () => w.version,
  wrangler: (args, cwd) => {
    w.calls.push(args.join(" "))
    const fail = w.fail(args)
    if (fail === "before") return 1
    if (args[0] === "triggers") w.owner = JSON.parse(args.includes("wrangler.front.jsonc") ? `"${FRONT}"` : `"${API}"`)
    if (args[0] === "deploy") {
      expect(cwd).toBe(join(oldDir, "backend/apps/api"))
      w.version = "v-old"
      w.tag[API] = OLD.slice(0, 12)
    }
    if (args[0] === "rollback") w.version = args[1]!
    return fail === "after" ? 1 : 0
  },
  get: async (path) => w.status(path) ?? (/brain|internal/.test(path) ? 401 : 200),
  sleep: async (ms) => void (w.now += ms),
  now: () => w.now,
  log: (line) => void w.log.push(line)
})

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "staging-address-"))
  apiDir = join(dir, "api")
  oldDir = join(dir, "old")
  state = join(dir, "state")
  mkdirSync(apiDir)
  mkdirSync(join(oldDir, "backend/apps/api"), { recursive: true })
  writeFileSync(join(apiDir, "wrangler.jsonc"), config(TAGS))
  writeFileSync(join(oldDir, "backend/apps/api/wrangler.jsonc"), config(TAGS, `"routes": [{ "pattern": "${HOST}", "custom_domain": true }],`))
  w = { owner: FRONT, tag: { [API]: "new", [FRONT]: "new" }, version: "v-new", at: 0, now: QUIET_MS + 1, calls: [], log: [], fail: () => "", status: () => undefined }
})
afterEach(() => rmSync(dir, { recursive: true, force: true }))
const old = () => ({ dir: oldDir, commit: OLD })

describe("staging address", () => {
  it("moves the address back, puts the old code behind it, and recovers both", async () => {
    await back(deps(), apiDir, state, old())
    expect([w.owner, w.version, readFileSync(state, "utf8").trim()]).toEqual([API, "v-old", "v-new"])
    expect(w.calls.map((c) => c.split(" ")[0])).toEqual(["triggers", "deploy"])
    expect(w.log.filter((l) => l.includes("15 of 15 answers right"))).toHaveLength(3)
    expect(existsSync(join(apiDir, "wrangler.staging-address.generated.jsonc"))).toBe(false)
    await recover(deps(), apiDir, state)
    expect([w.owner, w.version]).toEqual([FRONT, "v-new"])
  })

  it("refuses, changing nothing, while somebody may be deploying to staging", async () => {
    w.at = w.now - 60_000
    await expect(back(deps(), apiDir, state)).rejects.toThrow("60 s ago")
    w.at = 0
    w.tag[FRONT] = "older"
    await expect(back(deps(), apiDir, state)).rejects.toThrow("half done")
    w.owner = API
    await expect(back(deps(), apiDir, state)).rejects.toThrow("nothing to rehearse")
    expect(w.calls).toEqual([])
  })

  it("puts the address on the front Worker again wherever the first half broke", async () => {
    for (const fail of ["before", "after"] as const) {
      w.owner = FRONT
      w.fail = (args) => (args.includes("wrangler.front.jsonc") ? "" : fail)
      await expect(back(deps(), apiDir, state, old())).rejects.toThrow("could not move")
      expect(w.owner).toBe(fail === "after" ? API : FRONT)
      await recover(deps(), apiDir, state)
      expect([w.owner, w.version]).toEqual([FRONT, "v-new"])
    }
  })

  it("takes back an old upload that broke half way, before the address returns to the front Worker", async () => {
    w.fail = (args) => (args[0] === "deploy" ? "after" : "")
    await expect(back(deps(), apiDir, state, old())).rejects.toThrow("could not upload")
    w.calls = []
    await recover(deps(), apiDir, state)
    expect(w.calls.map((c) => c.split(" ").slice(0, 2).join(" "))).toEqual(["rollback v-new", "triggers deploy"])
    expect([w.owner, w.version]).toEqual([FRONT, "v-new"])
  })

  it("is red when a route answers wrong behind the moved address", async () => {
    w.status = (path) => (w.owner === API && path.includes("models") ? 404 : undefined)
    await expect(back(deps(), apiDir, state)).rejects.toThrow("/v1/inference/models 404, not 200")
  })

  it("refuses old code with other Durable Object migrations, or that would leave the address with nobody", async () => {
    const path = join(oldDir, "backend/apps/api/wrangler.jsonc")
    writeFileSync(path, config(`{ "tag": "v1" }`, `"routes": [{ "pattern": "${HOST}", "custom_domain": true }],`))
    await expect(back(deps(), apiDir, state, old())).rejects.toThrow("Durable Object migrations")
    writeFileSync(path, config(TAGS))
    await expect(back(deps(), apiDir, state, old())).rejects.toThrow("does not name")
    expect(w.calls).toEqual([])
  })

  it("moves the address forward only over the same commit", async () => {
    w.owner = API
    w.tag[API] = "older"
    await expect(front(deps(), apiDir)).rejects.toThrow("target=staging")
    expect(w.calls).toEqual([])
    w.tag[API] = "new"
    await front(deps(), apiDir)
    expect(w.owner).toBe(FRONT)
  })

  it("says whether the token may read the holder, never who it is, and changes nothing", async () => {
    await readable(deps())
    await readable({ ...deps(), owner: async () => undefined })
    await readable({ ...deps(), owner: async () => Promise.reject(new Error("Cloudflare answered 403")) })
    expect(w.log).toEqual(["yes", "no", "no"].map((x) => `may read who holds the staging address: ${x}`))
    expect(w.calls).toEqual([])
    const workflow = Bun.YAML.parse(readFileSync(new URL("../../../../.github/workflows/backend.yml", import.meta.url), "utf8")) as any
    const job = workflow.jobs["staging-address-check"]
    // In deploy-staging's queue it would replace a waiting deploy.
    expect(job.concurrency).toBeUndefined()
    expect(job.if).toContain("github.event_name == 'workflow_dispatch' && inputs.target == 'staging-address-check'")
    expect(JSON.stringify(job.steps)).not.toContain("wrangler")
  })

  it("names staging alone, and only staging's config gets the address", () => {
    const made = JSON.parse(withAddress(config(TAGS)))
    expect(made.env.staging.routes).toEqual([{ pattern: HOST, custom_domain: true }])
    expect(made.env.production.routes).toBeUndefined()
    expect(() => withAddress(config(TAGS).replace(API, "cmux-api"))).toThrow()
  })

  it("runs in deploy-staging's own queue, by dispatch only, and recovers on a failure, a cancel or a timeout", () => {
    const workflow = Bun.YAML.parse(readFileSync(new URL("../../../../.github/workflows/backend.yml", import.meta.url), "utf8")) as any
    const job = workflow.jobs["staging-address"]
    expect(workflow.on.workflow_dispatch.inputs.target.options).toEqual(expect.arrayContaining(["staging-address-back", "staging-address-front"]))
    expect(job.concurrency).toEqual({ group: "cmux-next-deploy-staging", "cancel-in-progress": false })
    expect(job.environment).toBe("cmux-next-staging")
    expect(job.if).toContain("github.event_name == 'workflow_dispatch' && (inputs.target == 'staging-address-back' || inputs.target == 'staging-address-front')")
    const recovery = job.steps.find((s: any) => /staging-address\.ts recover/.test(s.run ?? ""))
    expect(recovery.if).toContain("always()")
    expect(recovery.if).toContain("steps.back.outcome != 'success' && steps.back.outcome != 'skipped'")
    expect(JSON.stringify(job.steps)).not.toContain("production")
  })
})
