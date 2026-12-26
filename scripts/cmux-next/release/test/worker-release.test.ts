/** worker-release.ts with a fake Worker (Bun.serve) and a fake wrangler (a script that logs its argv). */
import { execFileSync } from "node:child_process"
import { afterAll, describe, expect, it } from "bun:test"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { advanceDecision, currentVersion, gitFetchRetrying, globRegex, guardDecision, main, selectRoutes, type Route } from "../worker-release.ts"

const dir = mkdtempSync(join(tmpdir(), "rails-worker-"))
const calls = join(dir, "wrangler-calls.txt")

/** Fake wrangler: `deployments status --json` prints STATUS_JSON; rollback succeeds unless ROLLBACK_FAIL=1. */
const wrangler = join(dir, "wrangler")
writeFileSync(
  wrangler,
  `#!/bin/sh
echo "$*" >> "${calls}"
case "$1" in
  deployments) [ -n "$STATUS_JSON" ] && { printf '%s' "$STATUS_JSON"; exit 0; }; echo "no deployments" >&2; exit 1 ;;
  rollback) [ "$ROLLBACK_FAIL" = 1 ] && { echo "rollback refused" >&2; exit 1; }; echo "rolled back"; exit 0 ;;
esac
exit 2
`,
)
chmodSync(wrangler, 0o755)

/** The fake Worker answers what `state` says; a rollback flips it to healthy, like the old version would. */
const state = { broken: false }
const server = Bun.serve({
  port: 0,
  fetch(req) {
    const path = new URL(req.url).pathname
    if (path === "/healthz") return Response.json({ ok: true })
    if (state.broken) return Response.json({ _tag: "ServiceUnavailable", message: "Database schema not applied; retry" }, { status: 503 })
    return new Response("unauthorized", { status: 401 })
  },
})
afterAll(() => server.stop(true))
const base = `http://127.0.0.1:${server.port}`

const routesFile = join(dir, "routes.json")
const routes: Array<Route> = [
  { name: "health", method: "GET", path: "/healthz", expect: [200], bodyIncludes: '"ok":true' },
  { name: "schema gate", method: "GET", path: "/v1/vms", expect: [401] },
  { name: "webhook", method: "POST", path: "/v1/webhooks/stack", body: "{}", expect: [401], sources: ["src/handlers/stack-webhook.ts"] },
]
writeFileSync(routesFile, JSON.stringify({ routes }))

const runServing = async (argv: Array<string>, serving: string | undefined) => {
  const logs: Array<string> = []
  const errors: Array<string> = []
  const code = await main(argv, { log: (m: string) => logs.push(m), error: (m: string) => errors.push(m) }, async () => serving)
  return { code, logs, errors }
}
const run = async (argv: Array<string>, env: Record<string, string> = {}) => {
  const logs: Array<string> = []
  const errors: Array<string> = []
  const vars = { STATUS_JSON: "", ROLLBACK_FAIL: "", ...env }
  for (const [k, v] of Object.entries(vars)) process.env[k] = v
  try {
    const code = await main(argv, { log: (l) => logs.push(l), error: (l) => errors.push(l) })
    return { code, logs, errors }
  } finally {
    for (const k of Object.keys(vars)) delete process.env[k]
  }
}
const wranglerCalls = () => (existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n").filter(Boolean) : [])
const verify = (extra: Array<string> = []) => ["verify", "--worker", "cmux-vm-staging", "--url", base, "--routes", routesFile, "--wrangler", wrangler, "--attempts", "2", "--interval-ms", "10", ...extra]

describe("previous", () => {
  it("records the version serving 100%", async () => {
    const out = join(dir, "prev.txt")
    const r = await run(["previous", "--worker", "cmux-vm-staging", "--wrangler", wrangler, "--out", out], { STATUS_JSON: JSON.stringify({ id: "d1", versions: [{ version_id: "v-old", percentage: 100 }] }) })
    expect(r.code).toBe(0)
    expect(readFileSync(out, "utf8")).toBe("v-old")
  })
  it("refuses while a gradual deployment is in progress", () => {
    expect(() => currentVersion(JSON.stringify({ versions: [{ version_id: "a", percentage: 50 }, { version_id: "b", percentage: 50 }] }))).toThrow("gradual")
  })
  it("P2-11 refuses when wrangler cannot report the serving version (no rollback target), unless --allow-first-deploy", async () => {
    const out = join(dir, "prev-none.txt")
    const r = await run(["previous", "--worker", "new-worker", "--wrangler", wrangler, "--out", out])
    expect(r.code).toBe(1)
    expect(r.errors.join()).toContain("no rollback target")
    const first = await run(["previous", "--worker", "new-worker", "--wrangler", wrangler, "--out", out, "--allow-first-deploy"])
    expect(first.code).toBe(0)
    expect(readFileSync(out, "utf8")).toBe("")
  })
  it("P3 picks the newest deployment by created_on, not by list order", () => {
    const list = [
      { created_on: "2026-10-09T02:00:00Z", versions: [{ version_id: "v-new", percentage: 100 }] },
      { created_on: "2026-10-01T02:00:00Z", versions: [{ version_id: "v-older", percentage: 100 }] },
    ]
    expect(currentVersion(JSON.stringify(list))).toBe("v-new")
  })
})

describe("advance", () => {
  const repo = join(dir, "source")
  const origin = join(dir, "origin.git")
  const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")))
  const git = (...args: Array<string>) => execFileSync("git", ["-c", "core.hooksPath=/dev/null", "-C", repo, ...args], { encoding: "utf8", env: gitEnv }).trim()
  execFileSync("git", ["init", "-q", repo], { env: gitEnv })
  execFileSync("git", ["init", "-q", "--bare", origin], { env: gitEnv })
  git("config", "user.email", "test@example.invalid")
  git("config", "user.name", "test")
  git("config", "commit.gpgsign", "false")
  mkdirSync(join(repo, ".github/workflows"), { recursive: true })
  mkdirSync(join(repo, "backend"))
  const workflowPath = join(repo, ".github/workflows/backend.yml")
  writeFileSync(workflowPath, readFileSync(new URL("../../../../.github/workflows/backend.yml", import.meta.url), "utf8"))
  writeFileSync(join(repo, "backend/code"), "A")
  const commit = (message: string) => { git("add", "-A"); git("commit", "-qm", message); return git("rev-parse", "HEAD") }
  const a = commit("A")
  writeFileSync(join(repo, "backend/code"), "B")
  const b = commit("B backend change")
  git("checkout", "--detach", a)
  writeFileSync(join(repo, "ui.txt"), "UI-only")
  const ui = commit("UI-only after A")
  git("checkout", "--detach", a)
  writeFileSync(join(repo, "backend/code"), "C")
  const c = commit("divergent backend change")
  git("checkout", "--detach", a)
  writeFileSync(workflowPath, "on:\n  push:\n    paths: ['.github/workflows/backend.yml', '!backend/**']\n")
  const unsupported = commit("unsupported path syntax")
  git("checkout", "--detach", a)
  git("mv", "backend/code", "moved-to-ui.txt")
  const renamed = commit("remove backend input by rename")
  git("remote", "add", "origin", origin)
  git("push", "--quiet", "origin", `${b}:refs/heads/feat-cmux-next`, `${ui}:refs/heads/ui`, `${c}:refs/heads/divergent`, `${unsupported}:refs/heads/unsupported`, `${renamed}:refs/heads/renamed`)
  const check = async (candidate: string, tip: string | null, branch = "feat-cmux-next", serving?: string) => {
    git("checkout", "--detach", candidate)
    if (tip) execFileSync("git", ["--git-dir", origin, "update-ref", `refs/heads/${branch}`, tip], { env: gitEnv })
    const out = join(dir, "advance-output")
    writeFileSync(out, "")
    const before = wranglerCalls().length
    const result = await runServing(["advance", "--branch", branch, "--source-dir", repo, "--github-output", out, "--worker", "cmux-api-staging"], serving)
    return { ...result, output: readFileSync(out, "utf8"), calls: wranglerCalls().slice(before) }
  }
  it("deploys older A while a newer backend B is queued: a queued push never skips a green run", async () => {
    const r = await check(a, b)
    expect(r.code).toBe(0)
    expect(r.output).toBe("deploy=true\n")
    expect(r.calls).toEqual([])
  })
  it("skips A when staging already serves newer B (monotonic: never steps back)", async () => {
    const r = await check(a, b, "feat-cmux-next", b.slice(0, 12))
    expect(r.output).toBe("deploy=false\n")
    expect(r.logs.join()).toContain("is newer than this commit")
  })
  it("skips B when staging already serves B", async () => {
    expect((await check(b, b, "feat-cmux-next", b.slice(0, 12))).output).toBe("deploy=false\n")
  })
  it("deploys B over an older serving A, and when the serving commit is unknown", async () => {
    expect((await check(b, b, "feat-cmux-next", a.slice(0, 12))).output).toBe("deploy=true\n")
    expect((await check(b, b, "feat-cmux-next", undefined)).output).toBe("deploy=true\n")
    expect((await check(b, b, "feat-cmux-next", "0123456789ab")).output).toBe("deploy=true\n")
  })
  it("X running, B pending, then slow A arrives: B deploys, then A is refused as older", async () => {
    let serving: string | undefined
    const deployed: Array<string> = []
    for (const candidate of [b, a]) {
      const result = await check(candidate, b, "feat-cmux-next", serving)
      expect(result.code).toBe(0)
      if (result.output === "deploy=true\n") { deployed.push(candidate); serving = candidate.slice(0, 12) }
    }
    expect(deployed).toEqual([b])
  })
  it("A then B in order: both deploy, the newest last", async () => {
    let serving: string | undefined
    const deployed: Array<string> = []
    for (const candidate of [a, b]) {
      const result = await check(candidate, b, "feat-cmux-next", serving)
      if (result.output === "deploy=true\n") { deployed.push(candidate); serving = candidate.slice(0, 12) }
    }
    expect(deployed).toEqual([a, b])
  })
  it("advanceDecision (pure)", () => {
    const resolve = (rev: string) => ({ aaaaaaaaaaaa: "a".repeat(40), bbbbbbbbbbbb: "b".repeat(40) } as Record<string, string>)[rev]
    const isAncestor = (older: string, newer: string) => older === "a".repeat(40) && newer === "b".repeat(40)
    expect(advanceDecision("a".repeat(40), "bbbbbbbbbbbb", resolve, isAncestor).deploy).toBe(false)
    expect(advanceDecision("b".repeat(40), "aaaaaaaaaaaa", resolve, isAncestor).deploy).toBe(true)
    expect(advanceDecision("b".repeat(40), "bbbbbbbbbbbb", resolve, isAncestor).deploy).toBe(false)
    expect(advanceDecision("b".repeat(40), undefined, resolve, isAncestor).deploy).toBe(true)
  })
  it("refuses unavailable refs, divergent histories and unsupported declarations", async () => {
    for (const [candidate, tip, branch] of [[b, null, "missing"], [b, c, "feat-cmux-next"]] as const) {
      const r = await check(candidate, tip, branch)
      expect(r.code).toBe(1)
      expect(r.output).toBe("")
      expect(r.calls).toEqual([])
    }
  })
})

describe("gitFetchRetrying (advance's fetch; run 45740936781 died on one \"Operation too slow\")", () => {
  const repo = join(dir, "fetch-retry")
  const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")))
  execFileSync("git", ["init", "-q", repo], { env: gitEnv })
  it("tries a transport failure again and names every try in the error", () => {
    let message = ""
    try {
      gitFetchRetrying(repo, ["--quiet", "http://127.0.0.1:9/cmux.git", "refs/heads/feat-cmux-next"], { tries: 3, timeoutSeconds: 30, backoff: "0" })
    } catch (error) {
      message = (error as Error).message
    }
    expect(message).toContain("failed on all 3 tries")
  })
  it("does not try a refusal again", () => {
    const origin = join(dir, "fetch-retry-origin.git")
    execFileSync("git", ["init", "-q", "--bare", origin], { env: gitEnv })
    expect(() => gitFetchRetrying(repo, ["--quiet", origin, "refs/heads/no-such-branch"], { tries: 3, timeoutSeconds: 30, backoff: "60" })).toThrow("refused on try 1 of 3")
  })
  it("advance fetches only through the retry layer", () => {
    const source = readFileSync(new URL("../worker-release.ts", import.meta.url), "utf8")
    const advance = source.slice(source.indexOf('if (command === "advance")'), source.indexOf('if (!worker)'))
    expect(advance).toContain("gitFetchRetrying(cwd,")
    expect(advance).not.toContain('git("fetch"')
  })
})

describe("backend deployment lock wiring", () => {
  const workflow = Bun.YAML.parse(readFileSync(new URL("../../../../.github/workflows/backend.yml", import.meta.url), "utf8")) as any
  it("separates trusted NEXT push runs while preserving complete environment locks", () => {
    // Each feat-cmux-next push runs in its own group, so a stalled run never holds a later deploy (#77690);
    // the deploy jobs' own queues keep order.
    expect(workflow.concurrency.group).toContain("github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next' && format('-push-{0}', github.run_id) || ''")
    // Only a pull request run cancels (CI cut 2026-11-24); a push run never does.
    expect(workflow.concurrency["cancel-in-progress"]).toStartWith("${{ github.event_name == 'pull_request' && ")
    // One pending job per group (GitHub's default queue), never `queue: max`: that queue holds 100 and fails every
    // job after (job 152542023709, 2026-12-15). A newer push replaces only the pending job; a running deploy is
    // never cut off (cancel-in-progress false).
    expect(workflow.jobs["vitess-development"].concurrency).toEqual({ group: "cmux-next-vitess-development", "cancel-in-progress": false })
    expect(workflow.jobs["deploy-dashboard-staging"].concurrency).toEqual({ group: "cmux-next-deploy-dashboard-staging", "cancel-in-progress": false })
    for (const environment of ["development", "staging"]) {
      const job = workflow.jobs[`deploy-${environment}`]
      // A label that runs nothing gets its own group suffix (as the workflow's), so it never queues behind a deploy.
      expect(job.concurrency.group).toStartWith(`cmux-next-deploy-${environment}`)
      expect(job.concurrency.group.slice(`cmux-next-deploy-${environment}`.length)).toMatch(/^(\$\{\{.*format\('-label-\{0\}', github\.run_id\).*\}\})?$/)
      expect({ ...job.concurrency, group: undefined }).toEqual({ group: undefined, "cancel-in-progress": false })
      const guard = job.steps.findIndex((s: any) => s.id === "source")
      expect(guard).toBeGreaterThan(0)
      // The fence reads the serving commit (a Cloudflare read) so a deploy never steps back.
      expect(Object.keys(job.steps[guard].env).sort()).toEqual(["CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN"])
      expect(job.steps[guard].run).toContain("advance --branch feat-cmux-next")
      expect(job.steps[guard].run).toContain(`--worker cmux-api-${environment}`)
      const mutations = job.steps.slice(guard + 1).filter((s: any) => !s.name.endsWith("already serves this commit or a newer one; skip"))
      expect(mutations.length).toBeGreaterThan(2)
      for (const step of mutations) expect(step.if).toContain("steps.source.outputs.deploy == 'true'")
      const smoke = mutations.find((s: any) => s.name.startsWith("Smoke the API Worker"))
      expect(smoke.if).toContain("always()")
      expect(smoke.if).toContain("steps.deploy-api.outcome != 'skipped'")
    }
  })
  it("queues no deploy behind a newer push, so an older run never replaces the newest pending one", () => {
    // An older run whose test finishes late would otherwise replace the newer run's pending staging or Vitess job.
    const test = workflow.jobs.test
    expect(test.permissions).toEqual({ contents: "read", actions: "read" })
    expect(test.outputs.superseded).toBe("${{ steps.supersede.outputs.superseded == 'true' }}")
    const check = test.steps.find((s: any) => s.id === "supersede")
    expect(check["continue-on-error"]).toBe(true)
    expect(check.if).toContain("github.event_name == 'push'")
    // Newer runs of this workflow, never the branch tip: a push that touched no backend path has no backend run.
    expect(check.run).toContain("actions/workflows/backend.yml/runs?branch=feat-cmux-next&event=push")
    expect(check.run).toContain("select(.run_number > $RUN_NUMBER")
    for (const name of ["vitess-development", "deploy-staging"]) {
      expect(workflow.jobs[name].if).toContain("needs.test.result == 'success' && needs.test.outputs.superseded != 'true' &&")
    }
    const gates = workflow.jobs["promote-gates"]
    expect(gates.needs).toEqual(["test", "deploy-staging"])
    expect(gates.if).toContain("needs.deploy-staging.result != 'cancelled' && needs.test.outputs.superseded != 'true'")
    // The gates deploy nothing, so they wait in their own group (one pending per ref), never in the production queue: its
    // 100 pending slots filled with gates and failed promote-gates 152859156593 and 152859156627 (2026-12-15).
    expect(gates.concurrency.group).not.toContain("cmux-next-deploy-production")
    expect(gates.concurrency.queue).toBeUndefined()
    expect(gates.concurrency["cancel-in-progress"]).toBe(false)
    // Production stays one ordered queue shared with rollback dispatches.
    for (const name of ["promote-production", "deploy-production", "rollback-production"]) {
      expect(workflow.jobs[name].concurrency.group).toStartWith("cmux-next-deploy-production")
      expect(workflow.jobs[name].concurrency.queue).toBe("max")
    }
  })
})

describe("cmux-vm push trigger", () => {
  const workflow = Bun.YAML.parse(readFileSync(new URL("../../../../.github/workflows/cmux-vm.yml", import.meta.url), "utf8")) as any
  it("a push that changes only the Cloud journey's scripts deploys nothing (run 51865075355 did, over a newer image roll)", () => {
    const admitted = (file: string) => workflow.on.push.paths.some((p: string) => globRegex(p).test(file))
    for (const file of ["cloud-journey.ts", "cloud-journey-ci.sh", "cloud-journey-proof-record.sh", "cloud-journey-asleep.ts"])
      expect({ file, deploys: admitted(`scripts/cmux-next/${file}`) }).toEqual({ file, deploys: false })
    expect(admitted("workers/cmux-vm/src/index.ts")).toBe(true)
  })
})

describe("guard", () => {
  // A dozen real git fetches: 1.1 s on a quiet runner, over the default 5 s on a loaded one.
  const REAL_GIT = 60_000
  // main: old - mid - tip. `other` left main at old and is on no deploying branch.
  const [old, mid, tip, other] = ["a", "b", "c", "d"].map((c) => c.repeat(40)) as [string, string, string, string]
  const line = [old, mid, tip]
  const live = { serving: mid as string | null, health: 200, api: 200, reads: 0, silent: 0 }
  const relation = (base: string, head: string) => {
    const at = (rev: string) => line.indexOf(rev === "feat-cmux-next" ? tip : rev)
    if (base === head) return "identical"
    const [b, h] = [at(base), at(head)]
    if (b < 0 || h < 0) return "diverged"
    return b === h ? "identical" : h > b ? "ahead" : "behind"
  }
  const fake = Bun.serve({
    port: 0,
    fetch(req) {
      const url = new URL(req.url)
      live.reads++
      if (url.pathname === "/healthz" && live.silent-- > 0) return new Response("", { status: 503 })
      if (url.pathname === "/healthz") return Response.json({ ok: live.health === 200 }, { status: live.health, headers: live.serving ? { "x-cmux-commit": live.serving } : {} })
      const m = /^\/repos\/acme\/app\/compare\/(.+)\.\.\.(.+)$/.exec(url.pathname)
      return m && live.api === 200 ? Response.json({ status: relation(m[1]!, m[2]!) }) : new Response(live.api === 403 ? "API rate limit exceeded for installation" : "", { status: m ? live.api : 404 })
    },
  })
  afterAll(() => fake.stop(true))
  const at = `http://127.0.0.1:${fake.port}`
  const guard = async (candidate: string, now: Partial<typeof live> = {}, extra: Array<string> = [], env: Record<string, string> = {}) => {
    Object.assign(live, { serving: mid, health: 200, api: 200, reads: 0, silent: 0 }, now)
    const r = await run(["guard", "--worker", "cmux-vm-production", "--serving-url", `${at}/healthz`, "--candidate", candidate, "--branch", "feat-cmux-next", "--interval-ms", "1", ...extra], {
      GITHUB_API_URL: at,
      // Not the fake server: git runs synchronously, so a server in this process could not answer it.
      GITHUB_SERVER_URL: `file://${join(dir, "no-such-origin")}`,
      GITHUB_REPOSITORY: "acme/app",
      ...env,
    })
    return { code: r.code, said: [...r.logs, ...r.errors].join("\n") }
  }
  it("stops an older commit after a newer one, and lets a newer one and the same one through", async () => {
    const older = await guard(old)
    expect(older.code).toBe(1)
    expect(older.said).toStartWith("::error title=Deploy stopped (cmux-vm-production)::")
    expect(older.said).toContain(`${mid} serves now and is newer than ${old}`)
    expect((await guard(tip)).code).toBe(0)
    const again = await guard(mid)
    expect(again.code).toBe(0)
    expect(again.said).toContain("deploying it again")
  })
  it("a slow run that arrives after a newer one changes nothing: newer, then older", async () => {
    let serving = old
    for (const candidate of [tip, mid]) if ((await guard(candidate, { serving })).code === 0) serving = candidate
    expect(serving).toBe(tip)
  })
  it("waits out a health answer that is missing for a while, and still judges what serves then", async () => {
    expect((await guard(tip, { silent: 9 })).code).toBe(0)
    expect((await guard(old, { silent: 9 })).code).toBe(1)
  })
  it("stops when the serving commit or the history cannot be read, never guesses, and says what came back", async () => {
    for (const [now, words] of [
      [{ health: 503 }, "could not read the commit that serves now (the health answer is HTTP 503). Nothing was uploaded."],
      [{ serving: null }, "could not read the commit that serves now (the health answer names no commit)"],
      [{ serving: "abc" }, "could not read the commit that serves now (the health answer names no commit)"],
      [{ api: 500 }, "could not read whether"],
    ] as const) {
      const r = await guard(tip, now)
      expect({ code: r.code, words: r.said.includes(words) }).toEqual({ code: 1, words: true })
    }
  })
  it("the API quota is spent: the same answers from git, and what git cannot read still stops", async () => {
    // The same line in a real repository: old - mid - tip on the branch, `side` left it at old.
    const origin = join(dir, "guard-origin", "acme", "app")
    mkdirSync(origin, { recursive: true })
    const git = (...args: Array<string>) => execFileSync("git", ["-C", origin, "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim()
    git("init", "--quiet", "--initial-branch=feat-cmux-next")
    git("config", "uploadpack.allowFilter", "true")
    git("config", "uploadpack.allowAnySHA1InWant", "true")
    const commit = (name: string) => (git("commit", "--quiet", "--allow-empty", "-m", name), git("rev-parse", "HEAD"))
    const [o, m, t] = [commit("old"), commit("mid"), commit("tip")]
    git("checkout", "--quiet", "-b", "side", o)
    const side = commit("side")
    git("checkout", "--quiet", "feat-cmux-next")
    const spent = (candidate: string, serving: string, extra: Array<string> = []) => guard(candidate, { api: 403, serving }, extra, { GITHUB_SERVER_URL: `file://${join(dir, "guard-origin")}` })
    const newer = await spent(t, m)
    // One line says what was decided, why the API did not answer and where the history came from.
    expect(newer.said).toBe(`deploy guard: ${t} is newer than the serving ${m} (GitHub's compare did not answer: HTTP 403, API quota spent; history read from git)`)
    expect(newer.code).toBe(0)
    expect((await spent(m, m)).code).toBe(0)
    for (const [candidate, serving, extra, words] of [
      [o, m, [], `${m} serves now and is newer than ${o}`],
      [t, side, [], "is not an ancestor of"],
      [side, m, ["--older-reason", "please"], "is not on feat-cmux-next"],
      [t, "e".repeat(40), [], "could not read whether"],
    ] as Array<[string, string, Array<string>, string]>) {
      const r = await spent(candidate, serving, extra)
      expect({ code: r.code, words: r.said.includes(words) }).toEqual({ code: 1, words: true })
    }
  }, REAL_GIT)
  it("history that is cut off stops a deploy, it is never read as an ancestor", async () => {
    const origin = join(dir, "guard-aged", "acme", "app")
    mkdirSync(origin, { recursive: true })
    const day = 86_400_000
    const git = (...args: Array<string>) => execFileSync("git", ["-C", origin, "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim()
    const commit = (daysAgo: number) => {
      const at = new Date(Date.now() - daysAgo * day).toISOString()
      execFileSync("git", ["-C", origin, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "--quiet", "--allow-empty", "-m", `${daysAgo}`], { env: { ...process.env, GIT_AUTHOR_DATE: at, GIT_COMMITTER_DATE: at } })
      return git("rev-parse", "HEAD")
    }
    git("init", "--quiet", "--initial-branch=feat-cmux-next")
    git("config", "uploadpack.allowFilter", "true")
    git("config", "uploadpack.allowAnySHA1InWant", "true")
    const [aged, , recent, tipNow] = [commit(100), commit(90), commit(2), commit(1)]
    const spent = (candidate: string, serving: string) => guard(candidate, { api: 403, serving }, [], { GITHUB_SERVER_URL: `file://${join(dir, "guard-aged")}` })
    expect((await spent(tipNow, recent)).code).toBe(0)
    // Both are true ancestors, only not provably so in what was fetched.
    expect((await spent(tipNow, aged)).code).toBe(1)
    expect((await spent(aged, recent)).code).toBe(1)
  }, REAL_GIT)
  it("stops a commit from another branch, with or without a reason, and one that serves from another branch", async () => {
    expect((await guard(other)).said).toContain("is not on feat-cmux-next")
    expect((await guard(other, {}, ["--older-reason", "please"])).code).toBe(1)
    const r = await guard(tip, { serving: other })
    expect(r.code).toBe(1)
    expect(r.said).toContain("is not an ancestor of")
  })
  it("a person's rollback goes through with a reason, which is logged on one line; an empty reason does not count", async () => {
    const r = await guard(old, {}, ["--older-reason", "image list is broken\n::error::x"])
    expect(r.code).toBe(0)
    expect(r.said).toContain("reason given: image list is broken ::error::x")
    expect((await guard(old, {}, ["--older-reason", "  "])).code).toBe(1)
    expect((await guard(tip, { health: 503 }, ["--older-reason", "production is down, fix"])).code).toBe(0)
  })
  it("the first deploy reads nothing, and a short commit id is refused", async () => {
    expect((await guard(tip, { serving: null }, ["--allow-first-deploy"])).code).toBe(0)
    expect(live.reads).toBe(0)
    expect((await guard("abc")).code).toBe(2)
  })
  it("guardDecision (pure) deploys only for a known newer or same commit", () => {
    for (const onBranch of [true, false, undefined])
      for (const serving of [mid, undefined])
        for (const relation of ["ahead", "behind", "identical", "diverged", undefined] as const)
          expect(guardDecision({ candidate: tip, branch: "b", onBranch, serving, relation }).deploy).toBe(onBranch === true && !!serving && (relation === "ahead" || relation === "identical"))
  })
  it("runs in cmux-vm's staging and production deploys as the last step before the upload, and a stop fails the job", () => {
    const workflow = Bun.YAML.parse(readFileSync(new URL("../../../../.github/workflows/cmux-vm.yml", import.meta.url), "utf8")) as any
    for (const environment of ["staging", "production"]) {
      const steps = workflow.jobs[`deploy-${environment}`].steps
      const upload = steps.findIndex((s: any) => s.id === "deploy")
      expect(steps[upload - 1].run).toContain(`worker-release.ts guard --worker cmux-vm-${environment}`)
      expect(steps[upload - 1]["continue-on-error"]).toBeUndefined()
      expect(steps[upload - 1].if).toBe(steps[upload].if)
      // No always() or failure(): the upload does not run after a stop.
      expect(steps[upload].if).toBe("steps.gate.outputs.enabled == 'true'")
    }
  })
})

describe("cmux-vm's production deploy without a journey account", () => {
  it("skips the journey steps and says that nothing was tested, instead of a green step", () => {
    const workflow = Bun.YAML.parse(readFileSync(new URL("../../../../.github/workflows/cmux-vm.yml", import.meta.url), "utf8")) as any
    const steps = workflow.jobs["deploy-production"].steps
    const journeys = steps.filter((s: any) => String(s.run ?? "").includes("cloud-journey-ci.sh"))
    expect(journeys.length).toBe(2)
    for (const step of journeys) expect(step.if).toContain("steps.gate.outputs.journey == 'true'")
    const told = steps.find((s: any) => String(s.name ?? "").startsWith("NOT TESTED"))
    expect(told.if).toContain("steps.gate.outputs.journey != 'true'")
    expect(told.run).toContain("::warning")
  })
})

describe("verify", () => {
  it("green: no rollback", async () => {
    state.broken = false
    const before = wranglerCalls().length
    const r = await run(verify(["--previous", "v-old"]))
    expect(r.code).toBe(0)
    expect(wranglerCalls().length).toBe(before)
  })

  it("red (every route 503, the schema gate): rolls back to the previous version, then fails the job", async () => {
    state.broken = true
    const r = await run(verify(["--previous", "v-old"]))
    expect(r.code).toBe(1)
    expect(wranglerCalls().at(-1)).toStartWith("rollback v-old --name cmux-vm-staging -y --message auto-rollback: smoke red (schema gate")
    expect(r.errors.join("\n")).toContain("rolled cmux-vm-staging back to v-old")
  })

  it("red without a recorded previous version: fails without calling rollback", async () => {
    state.broken = true
    const before = wranglerCalls().length
    const r = await run(verify(["--previous-file", join(dir, "prev-none.txt")]))
    expect(r.code).toBe(1)
    expect(r.errors.join()).toContain("cannot roll back automatically")
    expect(wranglerCalls().length).toBe(before)
  })

  it("red and the rollback itself fails: fails loudly", async () => {
    state.broken = true
    const r = await run(verify(["--previous", "v-old"]), { ROLLBACK_FAIL: "1" })
    expect(r.code).toBe(1)
    expect(r.errors.join()).toContain("wrangler rollback v-old failed")
  })
})

describe("route selection", () => {
  it("always runs routes without sources; runs a sourced route only when a matching file changed", () => {
    expect(selectRoutes(routes, []).map((r) => r.name)).toEqual(["health", "schema gate"])
    expect(selectRoutes(routes, ["src/handlers/stack-webhook.ts"]).map((r) => r.name)).toEqual(["health", "schema gate", "webhook"])
    expect(selectRoutes(routes, undefined).map((r) => r.name)).toEqual(["health", "schema gate", "webhook"])
    expect(selectRoutes([{ name: "g", method: "GET", path: "/", expect: [200], sources: ["src/mesh/**"] }], ["src/mesh/acl.ts"]).length).toBe(1)
  })

  it("the committed route files parse and every route has a name, a path and expected statuses", async () => {
    for (const file of ["workers/cmux-vm/release-smoke.json", "backend/apps/api/release-smoke.json"]) {
      const { REPO_ROOT } = await import("../trees.ts")
      const parsed = JSON.parse(readFileSync(join(REPO_ROOT, file), "utf8")) as { routes: Array<Route> }
      expect(parsed.routes.length).toBeGreaterThan(0)
      for (const r of parsed.routes) expect(r.name && r.path.startsWith("/") && r.expect.length > 0).toBe(true)
    }
  })

  it("every source glob in the committed route files matches at least one file", async () => {
    const { REPO_ROOT } = await import("../trees.ts")
    const { execFileSync } = await import("node:child_process")
    for (const [file, dir] of [["workers/cmux-vm/release-smoke.json", "workers/cmux-vm"], ["backend/apps/api/release-smoke.json", "backend/apps/api"]] as const) {
      const files = execFileSync("git", ["-C", join(REPO_ROOT, dir), "ls-files"], { encoding: "utf8" }).split("\n").filter(Boolean)
      const parsed = JSON.parse(readFileSync(join(REPO_ROOT, file), "utf8")) as { routes: Array<Route> }
      for (const r of parsed.routes)
        for (const g of r.sources ?? []) expect({ file, route: r.name, glob: g, matches: files.some((f) => globRegex(g).test(f)) }).toEqual({ file, route: r.name, glob: g, matches: true })
    }
  })
})
