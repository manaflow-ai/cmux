// Named readers for signal sources whose read is more than one op call (schema/v2/signals.json
// `read.reader`). A reader calls only the ops its entry lists; the host checks every call.

import { CmuxError } from "./cmux.ts"

export type Caller = <T = unknown>(op: string, params: unknown) => Promise<T>
export type Reader = (params: Record<string, any>, call: Caller) => Promise<unknown>

type Role = "author" | "review-requested" | "assignee"
interface Pull {
  id: number
  number: number
  title: string
  url: string
  repo: string
  draft: boolean
  state: "open" | "merged" | "closed"
  roles: Role[]
  author: string
  updatedAt: string
}

const repoOf = (url: string) => String(url ?? "").replace("https://api.github.com/repos/", "")
const codeOf = (e: unknown) => (e instanceof CmuxError ? e.code : "operation.failed")

/**
 * `github.pulls`: one search per role through the integration gateway, else (when the gateway refuses
 * and a login is set) the public search API. The route is chosen once per read: the first search that
 * the gateway refuses ("no route here", NO_GATEWAY) moves every search of that read to the fallback;
 * any other gateway error (busy, rate limit, 5xx) is the answer, so the watch retries the same route.
 */
async function githubPulls(params: Record<string, any>, call: Caller): Promise<Pull[]> {
  const roles: Role[] = Array.isArray(params.roles) && params.roles.length ? params.roles : ["author", "review-requested"]
  const merged = params.include === "open-and-merged"
  const limit = typeof params.limit === "number" ? params.limit : 30
  const login = typeof params.login === "string" ? params.login.trim() : ""
  const since = typeof params.updatedWithinHours === "number" ? new Date(Date.now() - params.updatedWithinHours * 3_600_000).toISOString().slice(0, 19) + "Z" : ""
  const query = (role: Role, who: string) => `is:pr ${merged ? "" : "is:open "}${role}:${who}${since ? ` updated:>=${since}` : ""}`
  let viaGateway = true
  let gatewayError: unknown = null
  const search = async (role: Role): Promise<Array<Record<string, any>>> => {
    if (viaGateway) {
      try {
        const r = await call<{ items?: Array<Record<string, any>> }>("integration.request", { provider: "github", method: "GET", path: `/search/issues?q=${encodeURIComponent(query(role, "@me"))}&per_page=${limit}` })
        return r?.items ?? []
      } catch (e) {
        if (!NO_GATEWAY.has(codeOf(e))) throw e
        viaGateway = false
        gatewayError = e
      }
    }
    // A sandboxed app has no network on either route: say that, not "sign in".
    if (!login || isSandboxed(gatewayError)) throw refusal("github.pulls", gatewayError)
    let r: { status: number; body?: string }
    try {
      r = await call<{ status: number; body?: string }>("net.fetch", {
        url: `https://api.github.com/search/issues?q=${encodeURIComponent(query(role, login))}&per_page=${limit}`,
        method: "GET",
        headers: { Accept: "application/vnd.github+json" },
        body: null
      })
    } catch (e) {
      if (e instanceof CmuxError && e.code === "scope.missing") throw refusal("github.pulls", gatewayError, e)
      throw e
    }
    if (r.status < 200 || r.status >= 300) throw publicFailure(r.status)
    return (JSON.parse(r.body || "{}") as { items?: Array<Record<string, any>> }).items ?? []
  }
  const byId = new Map<number, Pull>()
  // Sequential on purpose: the first refusal picks the route for the rest of the read.
  for (const role of roles) {
    for (const i of await search(role)) {
      const state = i.pull_request?.merged_at ? "merged" : i.state === "closed" ? "closed" : "open"
      if (state === "closed") continue
      const known = byId.get(i.id)
      if (known) {
        if (!known.roles.includes(role)) known.roles.push(role)
        continue
      }
      byId.set(i.id, { id: i.id, number: i.number, title: String(i.title ?? ""), url: String(i.html_url ?? ""), repo: repoOf(i.repository_url), draft: !!i.draft, state, roles: [role], author: String(i.user?.login ?? ""), updatedAt: String(i.updated_at ?? "") })
    }
  }
  return [...byId.values()].sort((a, b) => b.updatedAt.localeCompare(a.updatedAt))
}

type Show = "branch" | "mine" | "mentions" | "review-requested" | "search"
type CheckState = "failing" | "pending" | "passing" | "none"
type Review = "approved" | "changes-requested" | "review-required" | "commented" | "none"
export interface Change {
  id: number
  number: number
  title: string
  url: string
  repo: string
  author: string
  draft: boolean
  state: "open" | "merged" | "closed"
  headRef: string
  headSha: string
  additions: number
  deletions: number
  checks: { state: CheckState; failing: number; pending: number; passing: number }
  review: Review
  updatedAt: string
}

/**
 * The public route's conditional requests: path -> the last 200's ETag and body. Bounded (oldest
 * out first), so its cost stays flat however many pull requests pass through. The gateway keeps
 * its own cache; this one is only for net.fetch.
 */
const ETAGS = new Map<string, { etag: string; body: unknown; at: number }>()
const ETAG_CAP = 256
export const etagCacheSize = () => ETAGS.size

function keep(path: string, etag: string, body: unknown, at: number) {
  ETAGS.delete(path)
  ETAGS.set(path, { etag, body, at })
  while (ETAGS.size > ETAG_CAP) ETAGS.delete(ETAGS.keys().next().value as string)
}

/**
 * The public route without a sign-in has 60 requests an hour per address, and a 304 counts there.
 * So a path read within its age is answered from the cache with no request: a list every 5
 * minutes, a pull request or a head's checks every 15, which with at most PUBLIC_ROWS rows stays
 * near 50 an hour.
 */
const PUBLIC_LIST_AGE_MS = 300_000
const PUBLIC_DETAIL_AGE_MS = 900_000
const PUBLIC_ROWS = 5

/** The gateway's answers that mean "no route here" (switch to the public API), not "try again". */
const NO_GATEWAY = new Set(["integration.unavailable", "integration.not_connected", "scope.missing", "operation.unsupported", "op.unknown", "method.not_found"])

/** An unverified app installs sandboxed: the host refuses its network ops whatever it was granted. */
function isSandboxed(e: unknown): boolean {
  return e instanceof CmuxError && e.code === "scope.missing" && /sandboxed/i.test(e.message)
}

/** A store preview runs with no grants until it is installed. */
function isPreview(e: unknown): boolean {
  return e instanceof CmuxError && e.code === "scope.missing" && /preview/i.test(e.message)
}

/**
 * Why a GitHub read has no route, as one short line a sidebar row can show. The gateway runs the
 * person's own `gh` sign-in, so "sign in" is the answer only when nothing else refused first.
 */
export const GITHUB_SANDBOXED = "Runs sandboxed: turn off Run sandboxed in App Store > Installed."
export const GITHUB_PREVIEW = "Install this app to read GitHub."
export const GITHUB_SIGN_IN = "Sign in to GitHub: run gh auth login."
function refusal(signalName: string, gatewayError: unknown, netError?: unknown): CmuxError {
  if (gatewayError instanceof CmuxError && gatewayError.retryable) return gatewayError
  const sandboxed = isSandboxed(gatewayError) || isSandboxed(netError)
  const code = codeOf(gatewayError)
  const message = sandboxed ? GITHUB_SANDBOXED : isPreview(gatewayError) ? GITHUB_PREVIEW : GITHUB_SIGN_IN
  return new CmuxError(code === "scope.missing" ? "scope.missing" : "integration.unavailable", message, { signal: signalName, gateway: code, sandboxed }, !sandboxed && code !== "scope.missing")
}

/** A public API answer that is not 2xx; 403 and 429 there are GitHub's per-network limit for signed-out reads. */
function publicFailure(status: number): CmuxError {
  const limited = status === 403 || status === 429
  return new CmuxError(
    "upstream.failed",
    limited ? "GitHub's public limit is used up: Sign in to GitHub (gh auth login), or wait an hour." : `GitHub answered ${status}.`,
    { status, ...(limited ? { limit: "public" } : {}) },
    limited || status >= 500
  )
}

/**
 * One GitHub GET for a read: the gateway first; once it refuses, the public API with If-None-Match
 * for the rest of that read. `needsPerson` marks a path that names @me, which the public route
 * cannot answer without a login.
 */
function githubGetter(call: Caller, signalName: string) {
  let viaGateway = true
  let gatewayError: unknown = null
  const refused = (netError?: unknown) => refusal(signalName, gatewayError, netError)
  const get = async <T>(path: string): Promise<T> => {
    if (viaGateway) {
      try {
        return await call<T>("integration.request", { provider: "github", method: "GET", path })
      } catch (e) {
        // Only "no gateway here" changes route: a busy gateway (app.limit), a rate limit or a 5xx
        // is retried by the watch on the same route, so a private repository never goes public.
        if (!NO_GATEWAY.has(codeOf(e))) throw e
        viaGateway = false
        gatewayError = e
      }
    }
    if (path.includes("%40me")) throw refused()
    const known = ETAGS.get(path)
    const now = Date.now()
    const age = path.startsWith("/search/") || /\/pulls\?/.test(path) ? PUBLIC_LIST_AGE_MS : PUBLIC_DETAIL_AGE_MS
    if (known && now - known.at < age) return known.body as T
    let r: { status: number; headers?: Record<string, string>; body?: string }
    try {
      r = await call("net.fetch", {
        url: `https://api.github.com${path}`,
        method: "GET",
        headers: { Accept: "application/vnd.github+json", ...(known?.etag ? { "If-None-Match": known.etag } : {}) },
        body: null
      })
    } catch (e) {
      // No net:api.github.com either: say what would make it work.
      if (e instanceof CmuxError && e.code === "scope.missing") throw refused(e)
      throw e
    }
    if (r.status === 304 && known?.etag) {
      keep(path, known.etag, known.body, now)
      return known.body as T
    }
    if (r.status < 200 || r.status >= 300) throw publicFailure(r.status)
    const body = JSON.parse(r.body || "null") as T
    const etag = Object.entries(r.headers ?? {}).find(([k]) => k.toLowerCase() === "etag")?.[1]
    keep(path, etag ?? "", body, now)
    return body
  }
  return { get, onGateway: () => viaGateway }
}

/** At most `n` of `jobs` at once, results in order (the gateway takes 8 reads at once across apps). */
async function pool<T, R>(items: readonly T[], n: number, job: (item: T) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length)
  let next = 0
  const worker = async () => {
    while (next < items.length) {
      const i = next++
      out[i] = await job(items[i] as T)
    }
  }
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, worker))
  return out
}

const FAILED = new Set(["failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"])

/** The rollup of a head's check runs and commit statuses. */
export function rollup(runs: Array<Record<string, any>>, statuses: Array<Record<string, any>>): Change["checks"] {
  let failing = 0
  let pending = 0
  let passing = 0
  for (const r of runs) {
    if (r.status !== "completed") pending++
    else if (FAILED.has(String(r.conclusion))) failing++
    else passing++
  }
  for (const s of statuses) {
    if (s.state === "failure" || s.state === "error") failing++
    else if (s.state === "pending") pending++
    else if (s.state === "success") passing++
  }
  const state: CheckState = failing ? "failing" : pending ? "pending" : passing ? "passing" : "none"
  return { state, failing, pending, passing }
}

/** The review decision from each reviewer's latest review (a dismissal clears theirs): changes requested, then approved, then review required while one is asked for. */
export function decision(reviews: Array<Record<string, any>>, requested: number): Review {
  const latest = new Map<string, string>()
  let commented = false
  for (const r of reviews) {
    const who = String(r.user?.login ?? "")
    const s = String(r.state ?? "")
    if (s === "COMMENTED") commented = true
    else if (s === "DISMISSED") latest.delete(who)
    else if (s === "APPROVED" || s === "CHANGES_REQUESTED") latest.set(who, s)
  }
  const states = [...latest.values()]
  if (states.includes("CHANGES_REQUESTED")) return "changes-requested"
  if (states.includes("APPROVED")) return "approved"
  if (requested > 0) return "review-required"
  return commented ? "commented" : "none"
}

/** The search for every `show` but branch, with is:pr, the repo and the open filter. */
function searchQuery(params: Record<string, any>, who: string): string {
  const show = (params.show ?? "mine") as Show
  const parts = ["is:pr"]
  if (params.include !== "open-and-merged") parts.push("is:open")
  if (params.repo) parts.push(`repo:${params.repo}`)
  if (show === "mine") parts.push(`author:${who}`)
  else if (show === "mentions") parts.push(`mentions:${who}`)
  else if (show === "review-requested") parts.push(`review-requested:${who}`)
  else if (show === "search") parts.push(String(params.query ?? "").replace(/\bis:pr\b/g, "").trim())
  return parts.filter(Boolean).join(" ")
}

/**
 * `github.changes`: one list read (a search, or the repository's pulls for a branch), then four
 * reads per pull request: the pull request (lines, head), its reviews, its head's check runs and
 * its head's commit status. Every read is conditional, so a list where nothing moved is answered
 * from ETags. Merged and closed pull requests skip the checks and reviews.
 */
async function githubChanges(params: Record<string, any>, call: Caller): Promise<Change[]> {
  const show = (params.show ?? "mine") as Show
  const limit = typeof params.limit === "number" ? params.limit : 10
  const login = typeof params.login === "string" ? params.login.trim() : ""
  const gh = githubGetter(call, "github.changes")
  const merged = params.include === "open-and-merged"
  // Closed-unmerged ones are dropped before their detail reads, so they never take a row.
  const wanted = (p: { state?: unknown; merged_at?: unknown }) => p.state === "open" || (merged && !!p.merged_at)
  let refs: Array<{ repo: string; number: number }>
  if (show === "branch") {
    if (!params.repo || !params.branch) throw new CmuxError("signal.params", "github.changes: show: branch needs repo and branch", { signal: "github.changes" })
    const owner = String(params.repo).split("/")[0]
    const state = params.include === "open-and-merged" ? "all" : "open"
    const head = encodeURIComponent(`${owner}:${params.branch}`)
    const pulls = await gh.get<Array<Record<string, any>>>(`/repos/${params.repo}/pulls?head=${head}&state=${state}&per_page=${limit}`)
    refs = (pulls ?? []).filter(wanted).map((p) => ({ repo: String(params.repo), number: Number(p.number) }))
  } else {
    if (show === "search" && !String(params.query ?? "").trim()) throw new CmuxError("signal.params", "github.changes: show: search needs query", { signal: "github.changes" })
    // Tried as the signed-in person first; the public route needs a login to stand for @me.
    const path = (who: string) => `/search/issues?q=${encodeURIComponent(searchQuery(params, who))}&sort=updated&order=desc&per_page=${limit}`
    let found: { items?: Array<Record<string, any>> }
    try {
      found = await gh.get(path("@me"))
    } catch (e) {
      if (gh.onGateway() || !login) throw e
      found = await gh.get(path(login || "@me"))
    }
    refs = (found?.items ?? []).filter((i) => wanted({ state: i.state, merged_at: i.pull_request?.merged_at })).map((i) => ({ repo: repoOf(i.repository_url), number: Number(i.number) }))
  }
  // Without a sign-in only the first few rows, and only the reads that fit the public budget.
  const signedIn = gh.onGateway()
  const rows = await pool(refs.slice(0, signedIn ? limit : Math.min(limit, PUBLIC_ROWS)), 4, async ({ repo, number }): Promise<Change> => {
    const p = await gh.get<Record<string, any>>(`/repos/${repo}/pulls/${number}`)
    const state = p.merged_at ? "merged" : p.state === "closed" ? "closed" : "open"
    const sha = String(p.head?.sha ?? "")
    let checks: Change["checks"] = { state: "none", failing: 0, pending: 0, passing: 0 }
    let review: Review = "none"
    if (state === "open" && sha) {
      // One read at a time per row, so at most 4 are in flight for the list (the gateway takes 8
      // across apps). A read GitHub refuses for this row (a token without Checks, a 404) leaves
      // that part empty and keeps the row; a retryable one fails the read so the watch retries.
      const part = async <T>(path: string): Promise<T | null> => {
        try {
          return await gh.get<T>(path)
        } catch (e) {
          if (e instanceof CmuxError && e.retryable) throw e
          return null
        }
      }
      const runs = await part<{ check_runs?: Array<Record<string, any>> }>(`/repos/${repo}/commits/${sha}/check-runs?filter=latest&per_page=100`)
      const status = signedIn ? await part<{ statuses?: Array<Record<string, any>> }>(`/repos/${repo}/commits/${sha}/status`) : null
      checks = rollup(runs?.check_runs ?? [], status?.statuses ?? [])
      const requested = (p.requested_reviewers?.length ?? 0) + (p.requested_teams?.length ?? 0)
      const reviews = signedIn ? await part<Array<Record<string, any>>>(`/repos/${repo}/pulls/${number}/reviews?per_page=100`) : null
      review = decision(reviews ?? [], requested)
    }
    return {
      id: Number(p.id),
      number,
      title: String(p.title ?? ""),
      url: String(p.html_url ?? ""),
      repo,
      author: String(p.user?.login ?? ""),
      draft: !!p.draft,
      state,
      headRef: String(p.head?.ref ?? ""),
      headSha: sha,
      additions: Number(p.additions ?? 0),
      deletions: Number(p.deletions ?? 0),
      checks,
      review,
      updatedAt: String(p.updated_at ?? "")
    }
  })
  return rows.filter((r) => r.state === "open" || (merged && r.state === "merged")).sort((a, b) => b.updatedAt.localeCompare(a.updatedAt))
}

interface UsageWindow {
  id: string
  usedPercent: number
  resetsAtMs: number | null
}
interface ProviderUsage {
  provider: string
  chats: number
  working: number
  tokens24h: number | null
  costUsd24h: number | null
  calls24h: number | null
  limits: { plan: string | null; windows: UsageWindow[]; chat: string; reportedAtMs: number | null } | null
}

const num = (v: unknown): number | null => (typeof v === "number" && Number.isFinite(v) ? v : null)
const add = (a: number | null, b: number | null) => (b === null ? a : (a ?? 0) + b)
const ms = (v: unknown): number | null => {
  const n = typeof v === "string" ? Number(v) : v
  return typeof n === "number" && Number.isFinite(n) ? n : null
}

/**
 * `usage.meter`: `chat.list` folded per provider (the chat's agent family, else its harness): the
 * listed chats' tokens, list-price dollars and model calls of the last 24 hours, and the plan
 * limits the newest reporting chat of that provider carries (its account's 5-hour and weekly
 * windows). Only what acpmux recorded from the harnesses; nothing here reads a credential.
 */
async function usageMeter(_params: Record<string, any>, call: Caller) {
  const rows = (await call<Array<Record<string, any>>>("chat.list", {})) ?? []
  const by = new Map<string, ProviderUsage>()
  for (const r of rows) {
    const provider = String(r.family || r.harness || "other")
    let p = by.get(provider)
    if (!p) by.set(provider, (p = { provider, chats: 0, working: 0, tokens24h: null, costUsd24h: null, calls24h: null, limits: null }))
    p.chats++
    if (r.state === "working") p.working++
    p.tokens24h = add(p.tokens24h, num(r.usage?.tokens_24h))
    p.costUsd24h = add(p.costUsd24h, num(r.usage?.cost_usd_24h))
    p.calls24h = add(p.calls24h, num(r.usage?.calls_24h))
    const windows: UsageWindow[] = (Array.isArray(r.limits?.windows) ? r.limits.windows : [])
      .filter((w: any) => typeof w?.id === "string" && num(w.used_percent) !== null)
      .map((w: any) => ({ id: w.id, usedPercent: num(w.used_percent)!, resetsAtMs: num(w.resets_at) === null ? null : num(w.resets_at)! * 1000 }))
    const at = ms(r.updated_ms)
    if (windows.length && (!p.limits || (at ?? 0) > (p.limits.reportedAtMs ?? 0))) {
      p.limits = { plan: typeof r.limits?.plan === "string" ? r.limits.plan : null, windows, chat: String(r.id), reportedAtMs: at }
    }
  }
  const providers = [...by.values()].sort((a, b) => (b.tokens24h ?? -1) - (a.tokens24h ?? -1) || a.provider.localeCompare(b.provider))
  const totals = providers.reduce(
    (t, p) => ({ chats: t.chats + p.chats, working: t.working + p.working, tokens24h: add(t.tokens24h, p.tokens24h), costUsd24h: add(t.costUsd24h, p.costUsd24h), calls24h: add(t.calls24h, p.calls24h) }),
    { chats: 0, working: 0, tokens24h: null as number | null, costUsd24h: null as number | null, calls24h: null as number | null }
  )
  return { providers, totals }
}

/**
 * `http.json`: one GET of `params.url` through the daemon's shared cache (`net.fetch` with
 * `cache: "shared"`, apps/http_cache.rs), parsed as JSON. The daemon fetches each URL once for every
 * app and mount that reads it, keeps it fresh for max(60 s, the response's max-age) and serves the kept
 * body while it revalidates; the egress gate checks this app's net:<host> grant on every read.
 */
async function httpJson(params: Record<string, any>, call: Caller): Promise<unknown> {
  const url = String(params.url ?? "")
  const r = await call<{ status: number; body?: string; cache?: { failed?: { status?: number; code?: string; message?: string } } }>("net.fetch", {
    url,
    method: "GET",
    headers: {},
    body: null,
    cache: "shared"
  })
  const host = () => {
    try {
      return new URL(url).host
    } catch {
      return url
    }
  }
  const retryable = (status: number) => status === 408 || status === 429 || status >= 500
  // The daemon served its kept body because the last fetch failed: the watch keeps the value it has
  // (status stale) and shows this error, as for any failed re-read.
  const failed = r.cache?.failed
  if (failed) {
    const message = failed.status !== undefined ? `${host()} answered ${failed.status}` : `${host()}: ${failed.message ?? failed.code ?? "the fetch failed"}`
    throw new CmuxError("upstream.failed", message, { signal: "http.json", ...failed }, failed.status === undefined || retryable(failed.status))
  }
  if (r.status < 200 || r.status >= 300) {
    throw new CmuxError("upstream.failed", `${host()} answered ${r.status}`, { signal: "http.json", status: r.status }, retryable(r.status))
  }
  try {
    return JSON.parse(r.body ?? "")
  } catch {
    throw new CmuxError("upstream.failed", "the response is not JSON", { signal: "http.json", status: r.status }, true)
  }
}

export const READERS: Record<string, Reader> = { "github.pulls": githubPulls, "github.changes": githubChanges, "http.json": httpJson, "usage.meter": usageMeter }
