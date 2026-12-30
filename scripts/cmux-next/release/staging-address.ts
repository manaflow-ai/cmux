/**
 * Rehearses on staging the undo of cmux-api's front Worker (backend/apps/api/src/front.ts).
 *
 * `wrangler rollback` moves code, never a hostname: since the front Worker holds the API's public address, an undo is
 * two moves, the address back to the API Worker and then the API Worker's older code. This file does both on staging
 * and nothing else: every name below is staging's, and no argument changes them.
 *
 *   bun staging-address.ts back [--old-dir DIR --old-commit SHA] --state FILE
 *       Checks that nobody deploys to staging, moves the address to the API Worker, and with --old-dir (a checkout of
 *       SHA with its packages installed) puts that commit's code behind it. Exit 1 on the first thing that is not right.
 *   bun staging-address.ts recover --state FILE
 *       After a `back` that failed or was cut off, at any point: the API Worker's version from FILE again when the old
 *       code was uploaded, then the address to the front Worker. Reads what is live first, so it is safe to repeat.
 *   bun staging-address.ts front
 *       The address to the front Worker. Refuses while the API Worker serves another commit than the front Worker: the
 *       front needs its entrypoints (FrontLink). A staging deploy (target=staging) moves both forward.
 *
 *   bun staging-address.ts readable
 *       Whether the token may read which Worker holds the address: "yes" or "no", never which one. Changes nothing.
 *
 * Runs in backend.yml's `staging-address` job, which shares deploy-staging's concurrency group.
 */
import { spawnSync } from "node:child_process"
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { currentVersion, servingSourceTag, stripJsonc } from "./worker-release.ts"

export const HOST = "cloud-api-staging.cmux.dev"
export const API = "cmux-api-staging"
export const FRONT = "cmux-api-staging-front"
/** The newest deployment of either Worker must be at least this old: a deploy uploads two Workers and smokes for minutes. */
export const QUIET_MS = 10 * 60_000
const MOVE_WAIT_S = 120
const STEADY = 5
const CALLS = 3
/** What both Workers must answer: public reads, and refusals that prove the route is there. */
export const ROUTES: ReadonlyArray<readonly [path: string, status: number]> = [
  ["/v1/health", 200],
  ["/v1/sso/discover?email=release-smoke%40example.com", 200],
  ["/v1/inference/models", 200],
  ["/v1/chiefs/agent_00000000000000000000000000/brain", 401],
  ["/internal/v1/flags", 401]
]

export interface Deps {
  /** The Worker that holds HOST now. */
  readonly owner: () => Promise<string | undefined>
  /** The commit tag of the version WORKER serves. */
  readonly tag: (worker: string) => Promise<string | undefined>
  readonly deployedAt: (worker: string) => Promise<number | undefined>
  /** The version id WORKER serves at 100%. */
  readonly version: (worker: string) => Promise<string | undefined>
  readonly wrangler: (args: ReadonlyArray<string>, cwd: string) => number
  /** The status of one GET, 0 when there was no answer. */
  readonly get: (path: string) => Promise<number>
  readonly sleep: (ms: number) => Promise<void>
  readonly now: () => number
  readonly log: (line: string) => void
}

const DO_TAG = /"tag":\s*"(v\d+)"/g
const doTags = (config: string) => [...new Set([...stripJsonc(config).matchAll(DO_TAG)].map((m) => m[1]!))].sort().join(" ")

/** The API Worker's own config with staging's hostname on it, as it was before the front Worker held it. */
export const withAddress = (config: string): string => {
  const parsed = JSON.parse(stripJsonc(config)) as { env: Record<string, Record<string, unknown>> }
  if (!parsed.env.staging || parsed.env.staging.name !== API) throw new Error(`wrangler.jsonc env.staging is not ${API}`)
  parsed.env.staging.routes = [{ pattern: HOST, custom_domain: true }]
  return JSON.stringify(parsed, null, 2)
}

/** Refuses unless both Workers have been left alone for QUIET_MS and, but for a repair, serve one commit. */
export const quiet = async (d: Deps): Promise<void> => {
  for (const worker of [API, FRONT]) {
    const at = await d.deployedAt(worker)
    if (at === undefined) throw new Error(`cannot read when ${worker} was last deployed`)
    if (d.now() - at < QUIET_MS) throw new Error(`${worker} was deployed ${Math.round((d.now() - at) / 1000)} s ago: somebody may be deploying to staging; try again later`)
  }
}

const check = async (d: Deps, when: string): Promise<void> => {
  const wrong: Array<string> = []
  for (const [path, want] of ROUTES)
    for (let i = 0; i < CALLS; i++) {
      const got = await d.get(path)
      if (got !== want) wrong.push(`${path} ${got}, not ${want}`)
    }
  d.log(`${when}: ${ROUTES.length * CALLS - wrong.length} of ${ROUTES.length * CALLS} answers right`)
  if (wrong.length) throw new Error(`${when}: ${wrong.join("; ")}`)
}

/** Moves HOST to WORKER and polls once a second until it is there and STEADY calls in a row were right. */
const move = async (d: Deps, worker: string, config: string, cwd: string): Promise<void> => {
  const from = d.now()
  const code = d.wrangler(["triggers", "deploy", "--config", config, "--env", "staging"], cwd)
  if (code !== 0) throw new Error(`wrangler could not move ${HOST} to ${worker} (exit ${code})`)
  let right = 0
  let bad = 0
  while (d.now() - from < MOVE_WAIT_S * 1000) {
    if ((await d.get(ROUTES[0]![0])) === 200) right++
    else {
      right = 0
      bad++
    }
    if (right >= STEADY && (await d.owner()) === worker) {
      d.log(`${HOST} is on ${worker} after ${Math.round((d.now() - from) / 1000)} s, ${bad} failed health calls on the way`)
      return
    }
    await d.sleep(1000)
  }
  throw new Error(`${HOST} is not steady on ${worker} after ${MOVE_WAIT_S} s (${bad} failed health calls)`)
}

const GENERATED = "wrangler.staging-address.generated.jsonc"
const toApi = async (d: Deps, apiDir: string): Promise<void> => {
  const path = join(apiDir, GENERATED)
  writeFileSync(path, withAddress(readFileSync(join(apiDir, "wrangler.jsonc"), "utf8")))
  try {
    await move(d, API, GENERATED, apiDir)
  } finally {
    rmSync(path, { force: true })
  }
}

export interface Old {
  readonly dir: string
  readonly commit: string
}

export const back = async (d: Deps, apiDir: string, state: string, old?: Old): Promise<void> => {
  const oldApi = old ? join(old.dir, "backend/apps/api") : ""
  if (old) {
    if (!/^[0-9a-f]{40}$/.test(old.commit)) throw new Error("--old-commit must be a full commit id")
    const config = readFileSync(join(oldApi, "wrangler.jsonc"), "utf8")
    // Cloudflare cannot go back across a Durable Object migration.
    if (doTags(config) !== doTags(readFileSync(join(apiDir, "wrangler.jsonc"), "utf8"))) throw new Error(`${old.commit} has other Durable Object migrations than this commit`)
    // Its deploy sets the routes its own config names: without the hostname the address would be nobody's.
    if (!stripJsonc(config).includes(`"${HOST}"`)) throw new Error(`${old.commit}'s API Worker does not name ${HOST}: it is not from before the front Worker held it`)
  }
  await quiet(d)
  const owner = await d.owner()
  if (owner !== FRONT) throw new Error(`${HOST} is on ${owner ?? "no Worker"}, not on ${FRONT}: nothing to rehearse`)
  const [api, front] = [await d.tag(API), await d.tag(FRONT)]
  if (!api || api !== front) throw new Error(`the two Workers serve different commits (${api ?? "unknown"} and ${front ?? "unknown"}): a deploy is half done`)
  await check(d, "before")
  await toApi(d, apiDir)
  await check(d, "address on the API Worker")
  if (!old) return
  const version = await d.version(API)
  if (!version) throw new Error(`cannot read the version ${API} serves`)
  // Written before the upload, so a cut-off upload is undone too.
  writeFileSync(state, `${version}\n`)
  const from = d.now()
  const code = d.wrangler(["deploy", "--config", "wrangler.jsonc", "--env", "staging", "--tag", old.commit.slice(0, 12), "--message", `source ${old.commit} staging-address rehearsal`], oldApi)
  if (code !== 0) throw new Error(`wrangler could not upload ${old.commit} (exit ${code})`)
  d.log(`${old.commit} is behind ${HOST} after ${Math.round((d.now() - from) / 1000)} s`)
  await check(d, "old code behind the address")
}

/** Says whether the holder of HOST can be read, never who it is. */
export const readable = async (d: Pick<Deps, "owner" | "log">): Promise<void> => {
  let yes = false
  try {
    yes = (await d.owner()) !== undefined
  } catch {}
  d.log(`may read who holds the staging address: ${yes ? "yes" : "no"}`)
}

export const front = async (d: Deps, apiDir: string): Promise<void> => {
  if ((await d.owner()) === FRONT) return d.log(`${HOST} is already on ${FRONT}`)
  await quiet(d)
  const [api, frontTag] = [await d.tag(API), await d.tag(FRONT)]
  if (!api || api !== frontTag) throw new Error(`${API} serves ${api ?? "an unknown commit"}, ${FRONT} ${frontTag ?? "an unknown commit"}: run target=staging, which moves the code and then the address`)
  await check(d, "before")
  await move(d, FRONT, "wrangler.front.jsonc", apiDir)
  await check(d, "address on the front Worker")
}

export const recover = async (d: Deps, apiDir: string, state: string): Promise<void> => {
  const version = existsSync(state) ? readFileSync(state, "utf8").trim() : ""
  if (version && (await d.version(API)) !== version) {
    const code = d.wrangler(["rollback", version, "--name", API, "-y", "--message", "staging-address: undo the rehearsal's old code"], apiDir)
    if (code !== 0) throw new Error(`wrangler could not roll ${API} back to ${version} (exit ${code}); run target=staging`)
    d.log(`${API} serves ${version} again`)
  }
  if ((await d.owner()) === FRONT) d.log(`${HOST} is on ${FRONT}`)
  else await move(d, FRONT, "wrangler.front.jsonc", apiDir)
  await check(d, "after the recovery")
}

const live = (apiDir: string): Deps => {
  const cf = async (path: string): Promise<any> => {
    const { CLOUDFLARE_ACCOUNT_ID: account, CLOUDFLARE_API_TOKEN: token } = process.env
    if (!account || !token) throw new Error("needs CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN")
    const r = await fetch(`https://api.cloudflare.com/client/v4/accounts/${account}${path}`, { headers: { authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(20_000) })
    if (!r.ok) throw new Error(`Cloudflare answered ${r.status} for ${path.split("?")[0]}`)
    return ((await r.json()) as { result?: unknown }).result
  }
  const bin = join(apiDir, "node_modules/.bin/wrangler")
  return {
    owner: async () => ((await cf(`/workers/domains?hostname=${HOST}`)) as Array<{ hostname?: string; service?: string }>).find((x) => x.hostname === HOST)?.service,
    tag: servingSourceTag,
    deployedAt: async (worker) => {
      const at = ((await cf(`/workers/scripts/${worker}/deployments`))?.deployments ?? []).map((x: { created_on?: string }) => Date.parse(x.created_on ?? "")).filter(Number.isFinite)
      return at.length ? Math.max(...at) : undefined
    },
    version: async (worker) => currentVersion(JSON.stringify((await cf(`/workers/scripts/${worker}/deployments`))?.deployments ?? [])),
    // The old tree's own wrangler reads its own config; no terminal, so wrangler takes the hostname without asking.
    wrangler: (args, cwd) => {
      const own = join(cwd, "node_modules/.bin/wrangler")
      return spawnSync(existsSync(own) ? own : bin, [...args], { cwd, stdio: ["ignore", "inherit", "inherit"], timeout: 10 * 60_000 }).status ?? 1
    },
    get: async (path) => {
      try {
        return (await fetch(`https://${HOST}${path}`, { headers: { "cache-control": "no-cache" }, redirect: "manual", signal: AbortSignal.timeout(10_000) })).status
      } catch {
        return 0
      }
    },
    sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
    now: Date.now,
    log: (line) => console.log(line)
  }
}

if (import.meta.main) {
  const [command, ...rest] = process.argv.slice(2)
  const value = (flag: string) => (rest.includes(flag) ? rest[rest.indexOf(flag) + 1] : undefined)
  const apiDir = join(import.meta.dir, "../../../backend/apps/api")
  const d = live(apiDir)
  const [state, dir, commit] = [value("--state"), value("--old-dir"), value("--old-commit")]
  try {
    if (command === "front") await front(d, apiDir)
    else if (command === "readable") await readable(d)
    else if (command === "back" && state && !dir === !commit) await back(d, apiDir, state, dir && commit ? { dir, commit } : undefined)
    else if (command === "recover" && state) await recover(d, apiDir, state)
    else throw new Error("usage: staging-address.ts back [--old-dir DIR --old-commit SHA] --state FILE | recover --state FILE | front | readable")
  } catch (error) {
    console.error(`::error title=staging address::${error instanceof Error ? error.message : String(error)}`)
    process.exit(1)
  }
}
