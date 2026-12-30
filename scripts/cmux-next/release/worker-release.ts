/**
 * Post-deploy rail for a Cloudflare Worker (plans/cmux-next/release-rails.md).
 *
 *   bun worker-release.ts previous --worker NAME [--wrangler BIN] [--out FILE] [--allow-first-deploy]
 *       Prints (and writes to FILE) the version id serving 100% now. Run BEFORE the deploy.
 *       Refuses (exit 1) when wrangler cannot name it, unless --allow-first-deploy.
 *   bun worker-release.ts advance --branch BRANCH --source-dir DIR --github-output FILE [--worker NAME]
 *       Inside the environment deployment lock: deploys (deploy=true) unless NAME already serves this
 *       commit or a newer one (monotonic; the serving commit is read from its version tag, needs
 *       CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID; unknown deploys). A newer push queued
 *       behind it never skips it. A checkout that is not an ancestor of BRANCH refuses.
 *   bun worker-release.ts guard --worker NAME --serving-url URL --candidate SHA --branch BRANCH
 *       [--allow-first-deploy] [--older-reason TEXT]
 *       Run right BEFORE the upload, inside the deployment lock. Refuses (exit 1) unless SHA is on BRANCH and is
 *       the commit URL serves (its x-cmux-commit header) or a descendant of it, by history (GitHub's compare).
 *       An older commit, an unrelated one, an unreadable URL and an unreadable history all refuse: unlike
 *       `advance`, unknown never deploys. A person's --older-reason deploys anyway and is written to the log.
 *       Reads GITHUB_TOKEN, GITHUB_REPOSITORY and GITHUB_API_URL.
 *   bun worker-release.ts verify --worker NAME --url BASE --routes FILE --previous-file FILE
 *       [--changed-since REV] [--source-dir DIR] [--wrangler BIN] [--attempts N] [--interval-ms MS]
 *       Smokes every route of FILE without `sources`, and each route whose
 *       `sources` match a file changed since REV (all routes when REV is
 *       unknown). On red: `wrangler rollback <previous> --name NAME -y`, smoke
 *       the always-routes again, and exit 1 either way (the job fails).
 *   bun worker-release.ts vars --worker NAME --config wrangler.jsonc --env ENV [--wrangler BIN]
 *       Run BEFORE a deploy that must ship code only (development: no secrets are sent). Compares
 *       the config's env.ENV.vars with the plain-text and JSON vars of the version serving 100%
 *       (`wrangler versions view --json`; secrets and other bindings are not compared) and
 *       refuses (exit 1) on any added, removed or changed var, naming the vars, never their values.
 *   bun worker-release.ts vars ... --base-config <wrangler.jsonc at the push's BEFORE commit> [--base-config <older commit's>]...
 *       The deployed vars must equal one BASE config's (else drift: refuse as above). More than one:
 *       the configs of BEFORE and older commits, so a cancelled deploy (an older commit's vars still
 *       serve) is not drift, while a var set out of band matches none. Then the repo
 *       is the source: a var the pushed commits change deploys, and each change is logged by name
 *       with its plain string value (json vars by name only). Vars are plain text by contract
 *       (secrets live in secrets, never in vars).
 *
 * Routes file: {"routes":[{"name","method","path","expect":[status...],"body"?,
 * "bodyIncludes"?,"sources"?:[glob relative to --source-dir],"expectByWorker"?:{worker:[status...]},"why"?}]}.
 * A route passes when one of `attempts` tries (default 6, `interval-ms` apart,
 * default 5000) answers an expected status (and body text): new versions take
 * seconds to reach every location.
 */
import { execFileSync, spawnSync } from "node:child_process"
import { appendFileSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, relative, resolve } from "node:path"

export interface Route {
  readonly name: string
  readonly method: string
  readonly path: string
  readonly expect: ReadonlyArray<number>
  /** Per Worker name: statuses that replace `expect` for that Worker (e.g. a production-only known state). */
  readonly expectByWorker?: Readonly<Record<string, ReadonlyArray<number>>>
  readonly body?: string
  readonly bodyIncludes?: string
  readonly sources?: ReadonlyArray<string>
  readonly why?: string
}

export interface RouteResult {
  readonly route: Route
  readonly ok: boolean
  readonly last: string
}

export const globRegex = (glob: string) =>
  new RegExp(`^${glob.split("**").map((part) => part.split("*").map((p) => p.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join("[^/]*")).join(".*")}$`)

/** The routes as `worker` must answer them: a route's `expectByWorker[worker]`, when set, replaces `expect`. */
export const routesFor = (routes: ReadonlyArray<Route>, worker: string): Array<Route> =>
  routes.map((r) => {
    const own = r.expectByWorker?.[worker]
    return own === undefined ? r : { ...r, expect: own }
  })

/** Routes to smoke: those without sources always; the rest when a changed file matches (all, when `changed` is undefined). */
export const selectRoutes = (routes: ReadonlyArray<Route>, changed: ReadonlyArray<string> | undefined): Array<Route> =>
  routes.filter((r) => !r.sources || changed === undefined || r.sources.some((g) => changed.some((f) => globRegex(g).test(f) || f.startsWith(g.endsWith("/") ? g : `${g}/`))))

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

export const smoke = async (base: string, routes: ReadonlyArray<Route>, attempts = 6, intervalMs = 5000): Promise<Array<RouteResult>> => {
  const results: Array<RouteResult> = []
  for (const route of routes) {
    let last = "not tried"
    let ok = false
    for (let i = 0; i < attempts && !ok; i++) {
      if (i > 0) await sleep(intervalMs)
      try {
        const response = await fetch(new URL(route.path, base), {
          method: route.method,
          ...(route.body !== undefined ? { body: route.body, headers: { "content-type": "application/json" } } : {}),
          signal: AbortSignal.timeout(15_000),
          redirect: "manual",
        })
        const text = await response.text()
        ok = route.expect.includes(response.status) && (route.bodyIncludes === undefined || text.includes(route.bodyIncludes))
        last = `HTTP ${response.status}${route.bodyIncludes !== undefined && !text.includes(route.bodyIncludes) ? ` (body lacks ${JSON.stringify(route.bodyIncludes)})` : ""}`
      } catch (e) {
        last = (e as Error).message
      }
    }
    results.push({ route, ok, last })
  }
  return results
}

/** The version serving 100% of traffic, from `wrangler deployments status --json`. */
/** The 12-hex source tag of the code a Worker serves: its newest non-secret deployment's version tag (deploy-worker.sh
 * tags every version with the commit's first 12 hex digits; a `wrangler secret put` makes an untagged version of the same
 * code). Undefined when no Worker name, no Cloudflare token, or no tag can be read. */
export const servingSourceTag = async (worker: string | undefined): Promise<string | undefined> => {
  const token = process.env.CLOUDFLARE_API_TOKEN
  const account = process.env.CLOUDFLARE_ACCOUNT_ID
  if (!worker || !token || !account) return undefined
  const cf = async (path: string) => {
    const r = await fetch(`https://api.cloudflare.com/client/v4/accounts/${account}/workers/scripts/${worker}${path}`, { headers: { authorization: `Bearer ${token}` } })
    if (!r.ok) throw new Error(`Cloudflare ${path}: HTTP ${r.status}`)
    return ((await r.json()) as { result: any }).result
  }
  try {
    const deps = [...(await cf("/deployments")).deployments].sort((a: any, b: any) => Date.parse(b.created_on) - Date.parse(a.created_on))
    const code = deps.find((d: any) => d.annotations?.["workers/triggered_by"] !== "secret")
    if (!code || code.versions.length !== 1) return undefined
    const tag = (await cf(`/versions/${code.versions[0].version_id}`))?.annotations?.["workers/tag"]
    return typeof tag === "string" && /^[0-9a-f]{12}$/.test(tag) ? tag : undefined
  } catch {
    return undefined
  }
}

/** (pure) Deploy CANDIDATE unless SERVING (a source tag) resolves to CANDIDATE or a descendant of it. An unknown,
 * unresolvable or unrelated serving commit deploys: CANDIDATE is already proven an ancestor of the protected tip. */
export const advanceDecision = (
  candidate: string,
  serving: string | undefined,
  resolve: (rev: string) => string | undefined,
  isAncestor: (older: string, newer: string) => boolean,
): { deploy: boolean; reason: string } => {
  const sha = serving ? resolve(serving) : undefined
  if (!sha) return { deploy: true, reason: `source admitted: serving source ${serving ?? "unknown"} is not a known commit` }
  if (sha === candidate) return { deploy: false, reason: `already serving ${sha}; nothing to deploy` }
  if (isAncestor(candidate, sha)) return { deploy: false, reason: `serving ${sha} is newer than this commit; a deploy would step back` }
  return { deploy: true, reason: `source admitted: newer than serving ${sha}` }
}

/** How SHA stands to the serving commit by history: GitHub's compare status of `serving...candidate`. */
export type Relation = "ahead" | "behind" | "identical" | "diverged"

/** (pure) Whether CANDIDATE may replace what serves now. `serving` and `relation` are undefined when they could not be
 * read; `onBranch` is whether CANDIDATE is on the branch that deploys. */
export const guardDecision = (s: {
  candidate: string
  branch: string
  onBranch: boolean | undefined
  serving: string | undefined
  relation: Relation | undefined
}): { deploy: boolean; reason: string } => {
  const no = (reason: string) => ({ deploy: false, reason })
  if (s.onBranch === undefined) return no(`could not read whether ${s.candidate} is on ${s.branch}`)
  if (!s.onBranch) return no(`${s.candidate} is not on ${s.branch}`)
  if (!s.serving) return no("could not read the commit that serves now")
  if (s.relation === undefined) return no(`could not compare ${s.candidate} with the serving ${s.serving}`)
  if (s.relation === "behind") return no(`${s.serving} serves now and is newer than ${s.candidate}; this deploy would step back`)
  if (s.relation === "diverged") return no(`${s.serving} serves now and is not an ancestor of ${s.candidate}`)
  return { deploy: true, reason: s.relation === "identical" ? `${s.candidate} serves already; deploying it again` : `${s.candidate} is newer than the serving ${s.serving}` }
}

const SHA = /^[0-9a-f]{40}$/

/** The commit a Worker's health answer names, or undefined. Ten tries, about a minute: a few seconds without an answer
 * stopped a production deploy (job 160518497612). `failed` gets each try's reason. */
const servingCommit = async (url: string, wait: number, failed: (reason: string) => void): Promise<string | undefined> => {
  for (let i = 0; i < 10; i++) {
    if (i > 0) await Bun.sleep(wait)
    try {
      const r = await fetch(url, { signal: AbortSignal.timeout(10_000), headers: { "cache-control": "no-cache" } })
      const sha = r.headers.get("x-cmux-commit") ?? ""
      if (r.ok && SHA.test(sha)) return sha
      failed(r.ok ? "the health answer names no commit" : `the health answer is HTTP ${r.status}`)
    } catch (e) {
      failed(`no health answer: ${e instanceof Error ? (e as Error & { code?: string }).code ?? e.name : "unknown error"}`)
    }
  }
  return undefined
}

/** GitHub's compare status of BASE...HEAD, or undefined. Three tries; page 2 leaves the changed files out. `failed` gets
 * each try's reason, so a spent quota does not read like an unknown commit. */
const compareCommits = async (base: string, head: string, wait: number, failed: (reason: string) => void): Promise<Relation | undefined> => {
  const api = process.env.GITHUB_API_URL || "https://api.github.com"
  const token = process.env.GITHUB_TOKEN
  for (let i = 0; i < 3; i++) {
    if (i > 0) await Bun.sleep(wait)
    try {
      const r = await fetch(`${api}/repos/${process.env.GITHUB_REPOSITORY}/compare/${encodeURIComponent(base)}...${encodeURIComponent(head)}?per_page=1&page=2`, {
        signal: AbortSignal.timeout(20_000),
        headers: { accept: "application/vnd.github+json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      })
      if (!r.ok) {
        const quota = r.status === 429 || r.headers.get("x-ratelimit-remaining") === "0" || /rate limit/i.test(await r.text().catch(() => ""))
        failed(`HTTP ${r.status}, ${quota ? "API quota spent" : "not the quota"}`)
        continue
      }
      const status = ((await r.json()) as { status?: string }).status
      if (status === "ahead" || status === "behind" || status === "identical" || status === "diverged") return status
      failed("no status in the answer")
    } catch (error) {
      failed((error as Error).name)
    }
  }
  return undefined
}

/** How far back the git reading goes. A commit older than this reads as unrelated, which stops the deploy. */
const HISTORY_DAYS = 60

/**
 * The same two facts from git, for when the compare API does not answer: a fetch does not draw on the API quota that
 * every job of the repository shares (2026-12-26: it was spent, and three cmux-vm deploys in a row stopped). Commits
 * only, in a repository of its own that is removed again, so the job's checkout stays as it is. Undefined when the
 * fetch fails; history cut off at HISTORY_DAYS can only hide an ancestor, never invent one.
 */
export const relationsFromGit = (branch: string, candidate: string, serving: string | undefined, wait: number, failed: (reason: string) => void): { toBranch: Relation; relation: Relation | undefined } | undefined => {
  const cwd = mkdtempSync(join(tmpdir(), "deploy-guard-"))
  const token = process.env.GITHUB_TOKEN
  const auth: Record<string, string> = token
    ? { GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: "http.extraheader", GIT_CONFIG_VALUE_0: `AUTHORIZATION: basic ${Buffer.from(`x-access-token:${token}`).toString("base64")}` }
    : {}
  const git = (...args: Array<string>) => spawnSync("git", ["-C", cwd, ...args], { encoding: "utf8" })
  const isAncestor = (older: string, newer: string) => {
    const status = git("merge-base", "--is-ancestor", older, newer).status
    if (status !== 0 && status !== 1) throw new Error(`git merge-base exited ${status}`)
    return status === 0
  }
  const relate = (base: string, head: string): Relation => (base === head ? "identical" : isAncestor(base, head) ? "ahead" : isAncestor(head, base) ? "behind" : "diverged")
  try {
    execFileSync("git", ["init", "--quiet", cwd], { stdio: ["ignore", "ignore", "pipe"] })
    const from = `${process.env.GITHUB_SERVER_URL || "https://github.com"}/${process.env.GITHUB_REPOSITORY}`
    gitFetchRetrying(
      cwd,
      ["--quiet", "--no-tags", "--filter=tree:0", `--shallow-since=${HISTORY_DAYS} days ago`, from, `+refs/heads/${branch}:refs/guard/tip`, candidate, ...(serving ? [serving] : [])],
      { tries: 2, timeoutSeconds: 120, backoff: String(Math.ceil(wait / 1000 - 0.5)), env: { ...process.env, ...auth } },
    )
    const tip = execFileSync("git", ["-C", cwd, "rev-parse", "--verify", "refs/guard/tip^{commit}"], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim()
    return { toBranch: relate(candidate, tip), relation: serving ? relate(serving, candidate) : undefined }
  } catch (error) {
    failed(`git: ${(error as Error).message.split("\n")[0]!.slice(0, 300)}`)
    return undefined
  } finally {
    rmSync(cwd, { recursive: true, force: true })
  }
}

export const currentVersion = (statusJson: string): string | undefined => {
  type Deployment = { created_on?: string; versions?: Array<{ version_id?: string; percentage?: number }> }
  const status = JSON.parse(statusJson) as Deployment | Array<Deployment>
  // A list is ordered by nothing we rely on: the newest deployment by created_on is the serving one.
  const deployment = Array.isArray(status) ? [...status].sort((a, b) => Date.parse(b.created_on ?? "") - Date.parse(a.created_on ?? ""))[0] : status
  const versions = deployment?.versions ?? []
  if (versions.length !== 1 || (versions[0]?.percentage ?? 100) !== 100) {
    if (versions.length > 1) throw new Error(`a gradual deployment is in progress (${versions.length} versions); finish or roll it back by hand first`)
    return undefined
  }
  return versions[0]?.version_id
}

/** JSONC to JSON: drops comments and trailing commas outside strings. */
export const stripJsonc = (text: string): string => {
  let noComments = ""
  for (let i = 0; i < text.length; i++) {
    const c = text[i]!
    if (c === '"') {
      let j = i + 1
      while (j < text.length && text[j] !== '"') j += text[j] === "\\" ? 2 : 1
      noComments += text.slice(i, j + 1)
      i = j
    } else if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++
      noComments += "\n"
    } else if (c === "/" && text[i + 1] === "*") {
      const end = text.indexOf("*/", i + 2)
      i = end < 0 ? text.length : end + 1
    } else noComments += c
  }
  let out = ""
  for (let i = 0; i < noComments.length; i++) {
    const c = noComments[i]!
    if (c === '"') {
      let j = i + 1
      while (j < noComments.length && noComments[j] !== '"') j += noComments[j] === "\\" ? 2 : 1
      out += noComments.slice(i, j + 1)
      i = j
    } else if (c === ",") {
      let k = i + 1
      while (k < noComments.length && /\s/.test(noComments[k]!)) k++
      if (noComments[k] !== "}" && noComments[k] !== "]") out += c
    } else out += c
  }
  return out
}

/** The `vars` of env `env` in a wrangler JSONC config ({} when the env has none). */
export const envVars = (jsonc: string, env: string): Record<string, unknown> => {
  const doc = JSON.parse(stripJsonc(jsonc)) as { env?: Record<string, { vars?: Record<string, unknown> }> }
  const section = doc.env?.[env]
  if (!section) throw new Error(`no env ${env} in the config`)
  return section.vars ?? {}
}

export interface Binding {
  readonly type?: string
  readonly name?: string
  readonly text?: unknown
  readonly json?: unknown
}

/** JSON with sorted object keys, so two equal values always print the same. */
const canonical = (v: unknown): string =>
  v !== null && typeof v === "object"
    ? Array.isArray(v)
      ? `[${v.map(canonical).join(",")}]`
      : `{${Object.keys(v as object).sort().map((k) => `${JSON.stringify(k)}:${canonical((v as Record<string, unknown>)[k])}`).join(",")}}`
    : JSON.stringify(v)

/**
 * The vars a deploy of `config` would change on a version with `bindings`: wrangler uploads a
 * string var as `plain_text` and any other value as `json`; secrets and other bindings are ignored.
 */
export const diffVars = (config: Record<string, unknown>, bindings: ReadonlyArray<Binding>) => {
  const deployed = new Map<string, string>()
  for (const b of bindings) {
    if (typeof b.name !== "string") continue
    if (b.type === "plain_text") deployed.set(b.name, canonical(String(b.text ?? "")))
    else if (b.type === "json") deployed.set(b.name, `json:${canonical(b.json)}`)
  }
  const want = new Map(Object.entries(config).map(([k, v]) => [k, typeof v === "string" ? canonical(v) : `json:${canonical(v)}`] as const))
  const added = [...want.keys()].filter((k) => !deployed.has(k)).sort()
  const removed = [...deployed.keys()].filter((k) => !want.has(k)).sort()
  const changed = [...want.keys()].filter((k) => deployed.has(k) && deployed.get(k) !== want.get(k)).sort()
  return { added, removed, changed, compared: want.size }
}

/** A config's vars as the bindings wrangler would upload (string -> plain_text, else json). */
export const asBindings = (config: Record<string, unknown>): Array<Binding> =>
  Object.entries(config).map(([name, v]) => (typeof v === "string" ? { type: "plain_text", name, text: v } : { type: "json", name, json: v }))

const plainValue = (v: unknown): string => (v === undefined ? "(unset)" : typeof v === "string" ? (v.length > 200 ? `${v.slice(0, 200)}...` : v) : "(json value)")

/** One line per var the push changes: `NAME: old -> new` (plain strings), json vars by name. */
export const intendedChanges = (base: Record<string, unknown>, want: Record<string, unknown>): Array<string> => {
  const d = diffVars(want, asBindings(base))
  return [...d.added, ...d.removed, ...d.changed].sort().map((k) => `${k}: ${plainValue(base[k])} -> ${plainValue(want[k])}`)
}

/** The JSON object in wrangler's output (a banner or warning line may precede it). */
const parseJsonOut = (out: string): unknown => {
  try {
    return JSON.parse(out)
  } catch {
    const at = out.indexOf("{")
    return at < 0 ? undefined : JSON.parse(out.slice(at))
  }
}

const wranglerArgs = (bin: string, args: ReadonlyArray<string>) => (bin.endsWith(".ts") || bin.endsWith(".js") ? { cmd: "bun", args: [bin, ...args] } : { cmd: bin, args: [...args] })

const runWrangler = (bin: string, args: ReadonlyArray<string>) => {
  const { cmd, args: full } = wranglerArgs(bin, args)
  return spawnSync(cmd, full, { encoding: "utf8", env: process.env, maxBuffer: 16 << 20 })
}

const changedFiles = (rev: string | undefined, sourceDir: string): Array<string> | undefined => {
  if (!rev || /^0+$/.test(rev)) return undefined
  try {
    const top = execFileSync("git", ["-C", sourceDir, "rev-parse", "--show-toplevel"], { encoding: "utf8" }).trim()
    const files = execFileSync("git", ["-C", top, "diff", "--name-only", `${rev}`, "HEAD"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).split("\n").filter(Boolean)
    const prefix = relative(top, resolve(sourceDir))
    return files.filter((f) => prefix === "" || f.startsWith(`${prefix}/`)).map((f) => (prefix === "" ? f : f.slice(prefix.length + 1)))
  } catch {
    return undefined
  }
}

/** The repository's one git-fetch retry layer (bounded tries, backoff, low-speed abort, refusals not retried). */
export const GIT_FETCH_RETRY = join(import.meta.dir, "../../ci/git_fetch_retry.py")

/**
 * `git fetch ARGS` in `cwd` through scripts/ci/git_fetch_retry.py --stop-on-refusal: a slow transfer, reset,
 * timeout or name lookup is tried again (3 tries, 10 s then 30 s apart, 180 s each: inside the deploy job's
 * 30 minutes); a refusal (no such ref, authentication) is not. A single fetch here once failed a deploy on
 * "Operation too slow". Throws with the helper's last line, which names the tries spent and git's reason.
 */
export const gitFetchRetrying = (cwd: string, args: ReadonlyArray<string>, opts: { readonly tries?: number; readonly timeoutSeconds?: number; readonly backoff?: string; readonly env?: NodeJS.ProcessEnv } = {}) => {
  const top = execFileSync("git", ["-C", cwd, "rev-parse", "--show-toplevel"], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim()
  const run = spawnSync(
    "python3",
    [GIT_FETCH_RETRY, "--stop-on-refusal", "--tries", String(opts.tries ?? 3), "--timeout", String(opts.timeoutSeconds ?? 180), "--backoff", opts.backoff ?? "10,30", "--repo", top, "--", "git", "-C", cwd, "fetch", ...args],
    { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 16 << 20, env: opts.env ?? process.env },
  )
  if (run.status === 0) return
  if ((run.error as NodeJS.ErrnoException | undefined)?.code === "ENOENT") {
    // No python3 on this runner: one plain fetch, as before the helper.
    execFileSync("git", ["-c", "http.lowSpeedLimit=1", "-c", "http.lowSpeedTime=60", "-C", cwd, "fetch", ...args], { stdio: ["ignore", "inherit", "inherit"], env: opts.env ?? process.env })
    return
  }
  const lines = `${run.stdout ?? ""}`.split("\n").map((l) => l.trim()).filter(Boolean)
  const last = lines.at(-1)?.replace(/^::error title=[^:]*::/, "") ?? `${run.error?.message ?? ""} ${`${run.stderr ?? ""}`.trim().split("\n").at(-1) ?? ""}`.trim()
  throw new Error(`git fetch ${args.join(" ")}: ${last || `exit ${run.status}`}`)
}

export interface IO {
  readonly log: (line: string) => void
  readonly error: (line: string) => void
}

const defaultIO: IO = {
  log: (l) => console.log(l),
  error: (l) => console.error(process.env.GITHUB_ACTIONS ? `::error title=Worker release::${l}` : `worker-release: ${l}`),
}

export const main = async (argv: ReadonlyArray<string>, io: IO = defaultIO, servingTag: (worker: string | undefined) => Promise<string | undefined> = servingSourceTag): Promise<number> => {
  const [command, ...rest] = argv
  const value = (flag: string) => (rest.includes(flag) ? rest[rest.indexOf(flag) + 1] : undefined)
  const worker = value("--worker")
  const wrangler = value("--wrangler") ?? process.env.WRANGLER_BIN ?? "wrangler"
  if (command === "advance") {
    try {
      const branch = value("--branch")
      const out = value("--github-output")
      if (!branch || !out) throw new Error("advance needs --branch and --github-output")
      const cwd = value("--source-dir") ?? "."
      const git = (...args: Array<string>) => execFileSync("git", ["-C", cwd, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim()
      git("check-ref-format", `refs/heads/${branch}`)
      // Fetch only the protected source branch.
      gitFetchRetrying(cwd, ["--quiet", "--no-tags", "origin", `refs/heads/${branch}`])
      const tip = git("rev-parse", "--verify", "FETCH_HEAD^{commit}")
      const candidate = git("rev-parse", "--verify", "HEAD^{commit}")
      const ancestry = spawnSync("git", ["-C", cwd, "merge-base", "--is-ancestor", candidate, tip])
      if (ancestry.status !== 0) throw new Error("checkout is not a proven ancestor of the protected tip")
      // Monotonic, never "newer inputs are queued": a green run deploys its commit unless the Worker already
      // serves this commit or a newer one. Skipping for a queued newer push livelocked staging on 2026-12-06: the
      // one green run skipped (run 47602377002) and the newer runs it deferred to were shed before a runner took them.
      const serving = await servingTag(worker)
      const decision = advanceDecision(candidate, serving, (rev) => {
        const r = spawnSync("git", ["-C", cwd, "rev-parse", "--verify", "--quiet", `${rev}^{commit}`], { encoding: "utf8" })
        return r.status === 0 ? r.stdout.trim() : undefined
      }, (older, newer) => spawnSync("git", ["-C", cwd, "merge-base", "--is-ancestor", older, newer]).status === 0)
      appendFileSync(out, `deploy=${decision.deploy}\n`)
      io.log(`${decision.reason} (candidate ${candidate}, protected tip ${tip})`)
      return 0
    } catch (error) {
      io.error(`source ordering refused: ${(error as Error).message}`)
      return 1
    }
  }
  if (!worker) {
    io.error("--worker is required")
    return 2
  }
  if (command === "guard") {
    const url = value("--serving-url")
    const candidate = value("--candidate") ?? ""
    const branch = value("--branch")
    if (!url || !branch || !SHA.test(candidate)) {
      io.error("guard needs --serving-url, --branch and --candidate with a full commit id")
      return 2
    }
    if (rest.includes("--allow-first-deploy")) {
      io.log(`deploy guard: ${worker}'s first deploy, nothing serves yet`)
      return 0
    }
    const wait = Number(value("--interval-ms") ?? 5000)
    const tries = new Set<string>()
    const failed = (reason: string) => void tries.add(reason)
    let toBranch = await compareCommits(candidate, branch, wait, failed)
    const health = new Set<string>()
    const serving = await servingCommit(url, wait, (reason) => void health.add(reason))
    let source = serving ? "" : ` (${[...health].join("; ")})`
    let relation = serving && toBranch ? await compareCommits(serving, candidate, wait, failed) : undefined
    if (toBranch === undefined || (serving && relation === undefined)) {
      const read = relationsFromGit(branch, candidate, serving, wait, failed)
      if (read) ({ toBranch, relation } = read)
      source += ` (GitHub's compare did not answer: ${[...tries].join("; ")}${read ? "; history read from git" : ""})`
    }
    const onBranch = toBranch === undefined ? undefined : toBranch === "ahead" || toBranch === "identical"
    const decision = guardDecision({ candidate, branch, onBranch, serving, relation })
    if (decision.deploy) {
      io.log(`deploy guard: ${decision.reason}${source}`)
      return 0
    }
    // A reason never lets in a commit that is not on the branch.
    const why = (value("--older-reason") ?? "").replace(/\s+/g, " ").trim()
    if (why && onBranch) {
      io.log(`::warning title=Deploy guard overridden (${worker})::${decision.reason}${source}; deployed anyway, reason given: ${why}`)
      return 0
    }
    // log, not error: error prefixes the line, and GitHub reads an annotation only at a line's start.
    const next = onBranch ? " If it must ship, dispatch the deploy with older_reason." : ""
    io.log(`::error title=Deploy stopped (${worker})::${decision.reason}${source}. Nothing was uploaded.${next}`)
    return 1
  }
  if (command === "previous") {
    const run = runWrangler(wrangler, ["deployments", "status", "--name", worker, "--json"])
    let version: string | undefined
    if (run.status === 0) {
      try {
        version = currentVersion(run.stdout)
      } catch (e) {
        io.error((e as Error).message)
        return 1
      }
    }
    if (!version) {
      // Without the serving version a red smoke could not roll back: refuse the deploy, except a Worker's first one.
      const why = run.status === 0 ? "wrangler reported no serving version" : `wrangler deployments status failed (exit ${run.status}): ${(run.stderr || run.stdout).trim().slice(0, 300)}`
      if (!rest.includes("--allow-first-deploy")) {
        io.error(`${why}; no rollback target for ${worker}, so the deploy is refused (pass --allow-first-deploy only for a Worker's first deploy)`)
        return 1
      }
      io.log(`${why}; --allow-first-deploy: a red smoke cannot roll back`)
    }
    const out = value("--out")
    if (out) writeFileSync(out, version ?? "")
    io.log(`previous version of ${worker}: ${version ?? "none"}`)
    return 0
  }
  if (command === "verify") {
    const url = value("--url")
    const routesFile = value("--routes")
    if (!url || !routesFile) {
      io.error("verify needs --url and --routes")
      return 2
    }
    const previousFile = value("--previous-file")
    const previous = value("--previous") ?? (previousFile && existsSync(previousFile) ? readFileSync(previousFile, "utf8").trim() : "")
    const routes = routesFor((JSON.parse(readFileSync(routesFile, "utf8")) as { routes: Array<Route> }).routes, worker)
    const changed = changedFiles(value("--changed-since"), value("--source-dir") ?? ".")
    const chosen = selectRoutes(routes, changed)
    const attempts = Number(value("--attempts") ?? 6)
    const interval = Number(value("--interval-ms") ?? 5000)
    io.log(`smoke ${worker} at ${url}: ${chosen.map((r) => r.name).join(", ")}${changed === undefined ? " (all routes: change set unknown)" : ""}`)
    const results = await smoke(url, chosen, attempts, interval)
    for (const r of results) io.log(`${r.ok ? "PASS" : "FAIL"} ${r.route.method} ${r.route.path} (${r.route.name}): ${r.last}; want ${r.route.expect.join("/")}`)
    const red = results.filter((r) => !r.ok)
    if (red.length === 0) {
      io.log(`smoke green: ${worker}`)
      return 0
    }
    io.error(`smoke red on ${worker}: ${red.map((r) => `${r.route.name} ${r.last}`).join("; ")}`)
    if (!previous) {
      io.error(`no previous version recorded for ${worker}; cannot roll back automatically`)
      return 1
    }
    const run = runWrangler(wrangler, ["rollback", previous, "--name", worker, "-y", "--message", `auto-rollback: smoke red (${red.map((r) => r.route.name).join(", ")})`.slice(0, 100)])
    if (run.status !== 0) {
      io.error(`wrangler rollback ${previous} failed (exit ${run.status}): ${(run.stderr || run.stdout).trim().slice(0, 400)}`)
      return 1
    }
    io.error(`rolled ${worker} back to ${previous}`)
    const after = await smoke(url, routes.filter((r) => !r.sources), attempts, interval)
    for (const r of after) io.log(`after rollback: ${r.ok ? "PASS" : "FAIL"} ${r.route.name}: ${r.last}`)
    if (after.some((r) => !r.ok)) io.error(`${worker} is still red after the rollback: fix forward now`)
    return 1
  }
  if (command === "vars") {
    const configFile = value("--config")
    const env = value("--env")
    if (!configFile || !env) {
      io.error("vars needs --config and --env")
      return 2
    }
    let want: Record<string, unknown>
    try {
      want = envVars(readFileSync(configFile, "utf8"), env)
    } catch (e) {
      io.error(`cannot read env.${env}.vars from ${configFile}: ${(e as Error).message}; deploy refused`)
      return 1
    }
    const status = runWrangler(wrangler, ["deployments", "status", "--name", worker, "--json"])
    let id: string | undefined
    try {
      id = status.status === 0 ? currentVersion(status.stdout) : undefined
    } catch (e) {
      io.error(`${(e as Error).message}; deploy refused`)
      return 1
    }
    if (!id) {
      io.error(`cannot name the version serving ${worker} (wrangler deployments status exit ${status.status}: ${(status.stderr || status.stdout).trim().slice(0, 300)}), so its vars cannot be compared; deploy refused`)
      return 1
    }
    const view = runWrangler(wrangler, ["versions", "view", id, "--name", worker, "--json"])
    let bindings: unknown
    try {
      bindings = view.status === 0 ? (parseJsonOut(view.stdout) as { resources?: { bindings?: unknown } } | undefined)?.resources?.bindings : undefined
    } catch {
      bindings = undefined
    }
    if (!Array.isArray(bindings)) {
      io.error(`version ${id} of ${worker} answered no bindings (wrangler versions view exit ${view.status}: ${(view.stderr || "").trim().slice(0, 300)}); deploy refused`)
      return 1
    }
    // Each --base-config is a committed config: BEFORE's first, then older commits of the branch, so
    // a deploy that was cancelled (the Worker still serves an older commit's vars) is not drift.
    const baseFiles = rest.flatMap((arg, i) => (arg === "--base-config" && rest[i + 1] !== undefined ? [rest[i + 1]!] : []))
    const bases: Array<{ file: string; vars: Record<string, unknown> }> = []
    for (const file of baseFiles) {
      try {
        bases.push({ file, vars: envVars(readFileSync(file, "utf8"), env) })
      } catch (e) {
        io.error(`cannot read env.${env}.vars from the base config ${file}: ${(e as Error).message}; deploy refused`)
        return 1
      }
    }
    // A var a committed config has and the Worker lacks ("added") is not drift: a var set by hand is on the
    // Worker, while a missing one is a committed var no deploy has shipped yet (development deploys red for
    // longer than the base window: INTEGRATIONS_CALLBACK_ORIGIN, Nov 2026). Only a var the Worker has that
    // no committed config gives it, or gives another value, is out of band.
    const outOfBand = (x: ReturnType<typeof diffVars>) => x.removed.length + x.changed.length
    const served = bases.find((b) => outOfBand(diffVars(b.vars, bindings as Array<Binding>)) === 0)
    const base = served?.vars ?? bases[0]?.vars
    const baseFile = served?.file ?? bases[0]?.file
    const d = diffVars(want, bindings as Array<Binding>)
    if (base) {
      const drift = diffVars(base, bindings as Array<Binding>)
      const driftCount = outOfBand(drift)
      if (driftCount === 0) {
        if (drift.added.length) io.log(`not yet deployed: ${drift.added.join(", ")} (in the committed config ${baseFile}, missing on ${worker} version ${id}: an earlier deploy never shipped ${drift.added.length === 1 ? "it" : "them"}; this deploy sets ${drift.added.length === 1 ? "it" : "them"} from the repo)`)
        const changes = intendedChanges(base, want)
        if (!changes.length && !drift.added.length) {
          io.log(`vars unchanged: all ${d.compared} vars of env.${env} in ${configFile} match ${worker} version ${id} (secrets not compared, not sent)`)
          return 0
        }
        io.log(`vars change in this push: ${worker} version ${id} matches the base config ${baseFile}, so the repo is the source; this deploy sets ${changes.length} var${changes.length === 1 ? "" : "s"}:`)
        for (const c of changes) io.log(`  ${c}`)
        return 0
      }
      if (d.added.length + d.removed.length + d.changed.length === 0) {
        io.log(`vars unchanged: all ${d.compared} vars of env.${env} in ${configFile} already match ${worker} version ${id} (the base config differs; nothing to change)`)
        return 0
      }
      const parts = [drift.removed.length ? `removed: ${drift.removed.join(", ")}` : "", drift.changed.length ? `changed: ${drift.changed.join(", ")}` : ""].filter(Boolean)
      io.error(`vars drift between the base config ${baseFile} env.${env}.vars and ${worker} version ${id} (${parts.join("; ")}): a var was set out of band; deploy refused. Reconcile the vars with their owner first`)
      return 1
    }
    if (d.added.length + d.removed.length + d.changed.length === 0) {
      io.log(`vars unchanged: all ${d.compared} vars of env.${env} in ${configFile} match ${worker} version ${id} (secrets not compared, not sent)`)
      return 0
    }
    const parts = [d.added.length ? `added: ${d.added.join(", ")}` : "", d.removed.length ? `removed: ${d.removed.join(", ")}` : "", d.changed.length ? `changed: ${d.changed.join(", ")}` : ""].filter(Boolean)
    io.error(`vars drift between ${configFile} env.${env}.vars and ${worker} version ${id} (${parts.join("; ")}). This deploy ships code only; deploy refused. Reconcile the vars with their owner first`)
    return 1
  }
  io.error(`unknown command ${JSON.stringify(command)}`)
  return 2
}

if (import.meta.main) process.exit(await main(process.argv.slice(2)))
