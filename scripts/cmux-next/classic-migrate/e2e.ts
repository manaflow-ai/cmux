#!/usr/bin/env bun
// End-to-end verification of the classic → NEXT migration on classic staging and NEXT staging, as a paying customer
// sees it. Every resource it makes carries the run's tag (`--tag`, default migration-test-<label>): Stack users and
// teams by name and email, classic VMs by display name, payment-provider test objects by metadata. It deletes only
// what its own state file records, and it never lists or touches another account.
//
//   SETUP      classic staging: an owner, a team member and (later) a fresh sign-up, all test accounts.
//   UPGRADE    the owner to Pro: a subscription on the Pro price in the payment provider's TEST mode (test card, never
//              a charge), and the plan mirror classic's billing webhook writes (Stack `cmuxPlan`). Classic must then
//              report the owner as Pro.
//   CONTENT    one personal and one team VM on classic, each with a workspace: a git repository with a commit, a
//              settings file, a 2 MiB random file and a nonce; the manifest (sha256 of each) is recorded.
//   NEXT LOGIN the owner signs in to NEXT with the same password; NEXT derives the same ids; cloud.plan.get on the
//              owner's personal team answers the paid plan (the entitlement carried, no NEXT purchase).
//   DRY RUN    plan --user/--team (read only), census, batch dry run: every VM `copy`, all admitted.
//   MIGRATE    batch --execute (test accounts only), verify, the manifest read back on each NEXT machine through
//              NEXT's exec as the owner, a second batch sends nothing. Needs INTERNAL_TOKEN; without it: BLOCKED.
//   NEW USERS  a fresh sign-up works on classic and NEXT, upgrades on both (same subscription path), and its NEXT plan
//              follows.
//   BILLING    each test customer holds exactly one active subscription and no NEXT subscription after the migration;
//              classic's subscription rows for the owner are unchanged by it.
//   ROLLBACK   rollback, verify none, classic VMs still answer with their manifest.
//   TEARDOWN   always: NEXT rollback if needed, test subscriptions cancelled and customers deleted, classic VMs, teams
//              and users deleted. `--teardown-only --out DIR` repeats it from the state file.

import { createHash, randomBytes } from "node:crypto"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { parseArgs } from "node:util"
import { userIdFor, personalTeamIdFor } from "./ids.ts"
import type { Plan } from "./plan.ts"
import { classicSession, teardownState, SCOPE_HEADER, type Endpoints, type Http, type ProofState, type StackKeys } from "./staging-proof.ts"

export type CheckResult = "pass" | "fail" | "blocked" | "not-run"
export interface Check {
  step: string
  name: string
  result: CheckResult
  detail: string
  seconds: number
}

/** The run passes only when every check passed: a blocked or not-run check is not a pass. */
/** The log and the uploaded artifact name no account by email, test accounts included. */
export const noEmail = (s: string): string => s.replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, "[email]")

export const verdict = (checks: Check[]) => {
  const n = (r: CheckResult) => checks.filter((c) => c.result === r).length
  return {
    ok: checks.length > 0 && checks.every((c) => c.result === "pass"),
    pass: n("pass"),
    fail: n("fail"),
    blocked: n("blocked"),
    not_run: n("not-run"),
  }
}

export const renderChecks = (checks: Check[], meta: Record<string, string>) => {
  const v = verdict(checks)
  return [
    `# classic → NEXT end-to-end: ${v.ok ? "PASS" : v.fail > 0 ? "FAIL" : "INCOMPLETE"}`,
    "",
    ...Object.entries(meta).map(([k, x]) => `- ${k}: ${x}`),
    `- checks: ${v.pass} pass, ${v.fail} fail, ${v.blocked} blocked, ${v.not_run} not run`,
    "",
    "| step | check | result | seconds | detail |",
    "| --- | --- | --- | ---: | --- |",
    ...checks.map((c) => `| ${c.step} | ${c.name} | ${c.result} | ${c.seconds.toFixed(1)} | ${c.detail.replaceAll("|", "\\|").replaceAll("\n", " ").slice(0, 400)} |`),
    "",
  ].join("\n")
}

/** The workspace each classic VM gets: a git repo with a commit, a settings file, a 2 MiB random file, a nonce. */
/** A fixed path every exec user can write (classic runs exec as a non-root user; /root is refused). */
export const WORKSPACE = "/var/tmp/cmux-migration-workspace"
export const writeWorkspaceScript = (nonce: string) => {
  // The nonce goes into a shell command: only hex is accepted.
  if (!/^[0-9a-f]{8,64}$/.test(nonce)) throw new Error("nonce must be 8-64 lowercase hex")
  return [
    "set -e",
    "umask 022",
    `mkdir -p ${WORKSPACE}/repo ${WORKSPACE}/.config/cmux-migration-test`,
    `cd ${WORKSPACE}/repo`,
    "git init -q -b main . 2>/dev/null || git init -q .",
    `printf 'migration test %s\\n' ${nonce} > README.md`,
    "git add README.md",
    `git -c user.name=migration-test -c user.email=migration-test@manaflow.dev commit -q -m "nonce ${nonce}"`,
    `printf '{"theme":"migration-test","nonce":"%s"}\\n' ${nonce} > ${WORKSPACE}/.config/cmux-migration-test/settings.json`,
    `head -c 2097152 /dev/urandom > ${WORKSPACE}/blob.bin`,
    `printf %s ${nonce} > ${WORKSPACE}/nonce`,
    "sync",
  ].join(" && ")
}

/** One line per file, `sha256  path`, plus the repository's last commit subject: the manifest both sides must print. */
export const manifestScript = [
  `cd ${WORKSPACE}`,
  "sha256sum nonce blob.bin .config/cmux-migration-test/settings.json repo/README.md",
  "git -C repo log -1 --format='commit %s'",
].join(" && ")

export const sameManifest = (a: string, b: string) => {
  const norm = (s: string) => s.trim().split("\n").map((l) => l.trim()).filter(Boolean).join("\n")
  return norm(a) !== "" && norm(a) === norm(b)
}

// ------------------------------------------------------------------------------------------------------------
// The staging run (network).

interface E2eState extends ProofState {
  stripe: { customers: string[]; subscriptions: string[] }
  manifests: Record<string, string>
  migrated: boolean
  ledgerDir: string
  /** Teams the sign-in service made at this run's sign-ups (deleted in teardown). */
  autoTeams?: string[]
}

const http: Http = async (method, url, body, headers = {}, timeoutMs = 60_000) => {
  const res = await fetch(url, {
    method,
    headers: { ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    signal: AbortSignal.timeout(timeoutMs),
  })
  const text = await res.text()
  let parsed: any
  try {
    parsed = text ? JSON.parse(text) : {}
  } catch {
    parsed = { raw: text.slice(0, 300) }
  }
  return { status: res.status, body: parsed }
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))
const short = (v: unknown) => JSON.stringify(v ?? null).slice(0, 300)
const message = (e: unknown) => (e instanceof Error ? e.message : String(e))

/** Retries `fn` until it returns a value or `budgetMs` runs out (a test harness wait, never product code). */
const until = async <T>(what: string, budgetMs: number, everyMs: number, fn: () => Promise<T | null>): Promise<T> => {
  const t0 = Date.now()
  let last = ""
  for (;;) {
    try {
      const v = await fn()
      if (v !== null) return v
    } catch (e) {
      last = message(e)
    }
    if (Date.now() - t0 > budgetMs) throw new Error(`${what}: not within ${Math.round(budgetMs / 1000)} s${last ? ` (last: ${last})` : ""}`)
    await sleep(everyMs)
  }
}

/** The payment provider's TEST mode only: a live key is refused before any call. */
const stripeTest = (key: string) => {
  if (!key.startsWith("sk_test_") && !key.startsWith("rk_test_")) throw new Error("the payment key is not a TEST mode key; refusing")
  return async (method: "GET" | "POST" | "DELETE", path: string, form?: Record<string, string>) => {
    const res = await fetch(`https://api.stripe.com/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${key}`, ...(form ? { "content-type": "application/x-www-form-urlencoded" } : {}) },
      ...(form ? { body: new URLSearchParams(form).toString() } : {}),
      signal: AbortSignal.timeout(60_000),
    })
    const body = (await res.json()) as any
    if (body?.livemode === true) throw new Error("payment provider answered a live-mode object; stopping")
    return { status: res.status, body }
  }
}

const MAIN = join(import.meta.dirname, "main.ts")

interface Config {
  out: string
  tag: string
  keys: StackKeys
  ep: Endpoints
  nextApi: string
  platform: string
  internalToken: string | null
  databaseUrl: string
  hostAllow: string
  /** A TEST mode key, or null: then the upgrade is the plan mirror alone and the billing checks are blocked. */
  stripeKey: string | null
  proPrice: string | null
}

const run = async (checks: Check[], step: string, name: string, fn: () => Promise<string>, blockedWhy?: string | null): Promise<boolean> => {
  const t0 = performance.now()
  if (blockedWhy) {
    checks.push({ step, name, result: "blocked", detail: blockedWhy, seconds: 0 })
    console.log(`BLOCKED ${step} / ${name}: ${blockedWhy}`)
    return false
  }
  try {
    const detail = await fn()
    checks.push({ step, name, result: "pass", detail, seconds: (performance.now() - t0) / 1000 })
    console.log(`pass    ${step} / ${name}: ${noEmail(detail)}`)
    return true
  } catch (e) {
    checks.push({ step, name, result: "fail", detail: message(e), seconds: (performance.now() - t0) / 1000 })
    console.log(`FAIL    ${step} / ${name}: ${noEmail(message(e))}`)
    return false
  }
}

const cli = async (cfg: Config, args: string[]) => {
  const p = Bun.spawn(["bun", MAIN, ...args], {
    env: {
      PATH: process.env["PATH"] ?? "",
      HOME: process.env["HOME"] ?? "",
      CLASSIC_DATABASE_URL: cfg.databaseUrl,
      CLASSIC_DB_HOST_ALLOW: cfg.hostAllow,
      CMUX_PLATFORM_ORIGIN: cfg.platform,
      STACK_PROJECT_ID: cfg.keys.project,
      // batch reads plan metadata live from the sign-in service (GET only), as NEXT does.
      STACK_SECRET_SERVER_KEY: cfg.keys.serverKey,
      STACK_API_URL: cfg.ep.stackApi,
      ...(cfg.internalToken ? { INTERNAL_TOKEN: cfg.internalToken } : {}),
    },
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  })
  const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited])
  return { code, stdout, stderr }
}
const cliOk = async (cfg: Config, args: string[]) => {
  const r = await cli(cfg, args)
  if (r.code !== 0) throw new Error(`classic-migrate ${args[0]} exited ${r.code}: ${(r.stderr || r.stdout).slice(-600)}`)
  return r.stdout
}

const e2e = async (cfg: Config, state: E2eState, save: (s: E2eState) => void): Promise<Check[]> => {
  const checks: Check[] = []
  const password = randomBytes(24).toString("base64url")
  const stripe = cfg.stripeKey ? stripeTest(cfg.stripeKey) : null
  const noPayments = cfg.stripeKey && cfg.proPrice ? null : "no TEST mode payment key or Pro price in this environment (STRIPE_TEST_KEY, STRIPE_TEST_PRO_PRICE)"
  const stackServerHeaders = {
    "x-stack-access-type": "server",
    "x-stack-project-id": cfg.keys.project,
    "x-stack-secret-server-key": cfg.keys.serverKey,
    ...(cfg.keys.clientKey ? { "x-stack-publishable-client-key": cfg.keys.clientKey } : {}),
  }
  const stack = (method: string, path: string, body?: unknown) => http(method, `${cfg.ep.stackApi}/api/v1${path}`, body, stackServerHeaders)
  const owner = () => state.users.find((u) => u.role === "owner")!
  const fresh = () => state.users.find((u) => u.role === ("fresh" as "owner"))
  const vm = (kind: "personal" | "team") => state.vms.find((v) => v.kind === kind)!

  const makeUser = async (role: string) => {
    // The classic sweep's prefix (cmux-<label>-smoke+), so a run killed before TEARDOWN is swept later.
    const email = `cmux-staging-smoke+${cfg.tag}-${role}-${Date.now()}-${randomBytes(3).toString("hex")}@manaflow.dev`
    const r = await stack("POST", "/users", {
      primary_email: email,
      primary_email_verified: true,
      primary_email_auth_enabled: true,
      password,
      display_name: `${cfg.tag} ${role}`,
      server_metadata: { migration_test_tag: cfg.tag },
    })
    if ((r.status !== 200 && r.status !== 201) || typeof r.body?.id !== "string") throw new Error(`create ${role}: HTTP ${r.status} ${short(r.body?.code ?? r.body)}`)
    state.users.push({ id: r.body.id, email, role: role as "owner" })
    save(state)
    return r.body.id as string
  }

  const classicHeaders = async (userId: string, scope?: string) => ({
    ...(await classicSession(http, cfg.ep, cfg.keys, userId)),
    ...(scope ? { [SCOPE_HEADER]: scope } : {}),
  })
  const classicPlan = async (userId: string, scope?: string) => {
    const r = await http("GET", `${cfg.ep.classic}/api/vm`, undefined, await classicHeaders(userId, scope))
    if (r.status !== 200) throw new Error(`classic GET /api/vm: HTTP ${r.status} ${short(r.body)}`)
    // web/app/api/vm/route.ts GET: {vms, limits: {planId, ...}}; limits is null with no entitlements.
    return String(r.body?.limits?.planId ?? "none")
  }
  const classicExec = async (v: { id: string; scope?: string }, command: string) => {
    const r = await http("POST", `${cfg.ep.classic}/api/vm/${encodeURIComponent(v.id)}/exec`, { command, timeoutMs: 120_000 }, await classicHeaders(owner().id, v.scope), 180_000)
    if (r.status !== 200) throw new Error(`classic exec on ${v.id}: HTTP ${r.status} ${short(r.body)}`)
    const code = Number(r.body?.exitCode ?? r.body?.exit_code ?? -1)
    if (code !== 0) throw new Error(`classic exec on ${v.id} exited ${code}: ${short(r.body?.stderr ?? r.body)}`)
    return String(r.body?.stdout ?? "")
  }

  /**
   * The entitlement: the operator comp grant `cmuxVmPlan: "pro"` (classic admin grants write the same field), plus the
   * `cmuxPlan` mirror. A bare `cmuxPlan` is not durable here: classic's read-time reconciliation
   * (web services/billing/pro.ts reconcileProPlanMetadata) removes it when classic has no active subscription row of
   * its own, and the TEST-mode subscription below lives in a TEST account classic staging does not mirror. Run 3
   * found exactly that: the owner's cmuxPlan was gone before the first NEXT call. The reconciliation skips a record
   * with `cmuxVmPlan`, and both classic and NEXT honour it (cloudPlanId).
   */
  const mirrorPro = async (userId: string) => {
    const u = await stack("GET", `/users/${userId}`)
    const cro = { ...(u.body?.client_read_only_metadata ?? {}), cmuxPlan: "pro", cmuxVmPlan: "pro" }
    const p = await stack("PATCH", `/users/${userId}`, { client_read_only_metadata: cro })
    if (p.status !== 200) throw new Error(`plan mirror: HTTP ${p.status} ${short(p.body)}`)
  }
  const upgradeToPro = async (userId: string, email: string) => {
    if (!stripe || !cfg.proPrice) {
      await mirrorPro(userId)
      return `cmuxVmPlan=pro comp grant (no payment: ${noPayments})`
    }
    const c = await stripe("POST", "/customers", {
      email,
      "metadata[migration_test_tag]": cfg.tag,
      "metadata[stack_user_id]": userId,
      payment_method: "pm_card_visa",
      "invoice_settings[default_payment_method]": "pm_card_visa",
    })
    if (c.status !== 200 || typeof c.body?.id !== "string") throw new Error(`test customer: HTTP ${c.status} ${short(c.body?.error)}`)
    state.stripe.customers.push(c.body.id)
    save(state)
    const s = await stripe("POST", "/subscriptions", {
      customer: c.body.id,
      "items[0][price]": cfg.proPrice,
      "metadata[migration_test_tag]": cfg.tag,
      "metadata[plan]": "pro",
      "metadata[stack_user_id]": userId,
    })
    if (s.status !== 200 || typeof s.body?.id !== "string") throw new Error(`test subscription: HTTP ${s.status} ${short(s.body?.error)}`)
    state.stripe.subscriptions.push(s.body.id)
    save(state)
    if (s.body.status !== "active") throw new Error(`test subscription status ${s.body.status}`)
    // Classic staging has no billing webhook from this TEST account, so the harness writes the field the webhook would.
    await mirrorPro(userId)
    return `${s.body.id} active on the Pro price (TEST mode, ${s.body.items?.data?.[0]?.price?.unit_amount ?? "?"} cents/${s.body.items?.data?.[0]?.price?.recurring?.interval ?? "?"}), cmuxVmPlan=pro comp grant + cmuxPlan mirror`
  }

  const nextToken = async (email: string) => {
    const r = await http("POST", `${cfg.ep.stackApi}/api/v1/auth/password/sign-in`, { email, password }, {
      "x-stack-access-type": "client",
      "x-stack-project-id": cfg.keys.project,
      ...(cfg.keys.clientKey ? { "x-stack-publishable-client-key": cfg.keys.clientKey } : {}),
    })
    if (r.status !== 200 || typeof r.body?.access_token !== "string") throw new Error(`password sign-in: HTTP ${r.status} ${short(r.body?.code)}`)
    return String(r.body.access_token)
  }
  const nextEnsure = async (email: string) => {
    const token = await nextToken(email)
    const r = await http("POST", `${cfg.nextApi}/v1/ops`, { op: "user.ensure", params: {}, idempotency_key: `${cfg.tag}-ensure-${randomBytes(4).toString("hex")}` }, { authorization: `Bearer ${token}` })
    if (r.status !== 200 || r.body?.ok === false) throw new Error(`NEXT user.ensure: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`)
    return { token, value: r.body?.value ?? r.body }
  }
  const nextPlan = async (email: string, team: string) => {
    const token = await nextToken(email)
    const r = await http("POST", `${cfg.nextApi}/v1/read`, { op: "cloud.plan.get", params: {}, team }, { authorization: `Bearer ${token}`, "x-cmux-team": team })
    if (r.status !== 200) throw new Error(`NEXT cloud.plan.get: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`)
    const v = r.body?.value ?? r.body
    return String(v?.plan_id ?? "unknown")
  }
  const nextExec = async (machine: string, team: string, command: string) => {
    const r = await http("POST", `${cfg.nextApi}/v1/cloud/machines/${encodeURIComponent(machine)}/exec`, { command, timeoutMs: 60_000 }, { authorization: `Bearer ${await nextToken(owner().email)}`, "x-cmux-team": team }, 120_000)
    const v = r.body?.value ?? r.body
    if (r.status < 200 || r.status >= 300 || v?.ok === false) throw new Error(`NEXT exec HTTP ${r.status} ${short(v?.error ?? v)}`)
    return String(v?.stdout ?? "")
  }

  const nextMachine = async (machine: string, team: string) => {
    const r = await http("POST", `${cfg.nextApi}/v1/read`, { op: "cloud.machine.get", params: { machine }, team }, { authorization: `Bearer ${await nextToken(owner().email)}`, "x-cmux-team": team })
    if (r.status !== 200) throw new Error(`NEXT cloud.machine.get: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`)
    const v = r.body?.value ?? r.body
    const m = (v?.machine ?? v) as { status?: string; error?: { code?: string; message?: string } } | undefined
    return { status: String(m?.status ?? "unknown"), error: m?.error ? `${m.error.code ?? ""} ${m.error.message ?? ""}`.trim() : "" }
  }
  const nextStart = async (machine: string, team: string) => {
    const r = await http("POST", `${cfg.nextApi}/v1/ops`, { op: "cloud.machine.start", params: { machine }, team, idempotency_key: `${cfg.tag}-start-${machine}-${randomBytes(3).toString("hex")}` }, { authorization: `Bearer ${await nextToken(owner().email)}`, "x-cmux-team": team })
    if (r.status !== 200 || r.body?.ok === false) throw new Error(`NEXT cloud.machine.start: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`)
  }
  /**
   * Waits for the migrated machine to answer exec. Each "not running" answer reads the machine: a failed create ends
   * the wait with its error; a paused machine gets one person's start (what the customer would press), on the record.
   */
  const nextReady = async (machine: string, team: string, notes: string[]) => {
    let started = false
    let fatal: string | null = null
    const seen: string[] = []
    const got = await until(`manifest on ${machine}`, 10 * 60_000, 10_000, async () => {
      if (fatal) return fatal as never
      try {
        return await nextExec(machine, team, manifestScript)
      } catch (e) {
        const m = await nextMachine(machine, team).catch((x: unknown) => ({ status: `unreadable (${message(x)})`, error: "" }))
        if (seen.at(-1) !== m.status) seen.push(m.status)
        if (m.status === "failed") fatal = `machine failed: ${m.error || "no error recorded"}`
        else if (m.status === "paused" && !started) {
          started = true
          await nextStart(machine, team)
          notes.push("came up paused; one person's start")
        }
        throw new Error(`${message(e)}; machine status ${seen.join(" -> ")}${m.error ? ` (${m.error})` : ""}`)
      }
    })
    if (fatal) throw new Error(`${fatal}; machine status ${seen.join(" -> ")}`)
    return got
  }

  const makeVm = async (kind: "personal" | "team", scope: string, memoryMb: number) => {
    const intent = { kind, key: `${cfg.tag}-${state.tag}-${kind}`, scope, body: { provider: "freestyle", displayName: `${cfg.tag}-${state.tag}-${kind}`, memoryMb } }
    state.creates = [...(state.creates ?? []), intent]
    save(state)
    const r = await http("POST", `${cfg.ep.classic}/api/vm`, intent.body, { ...(await classicHeaders(owner().id, scope)), "idempotency-key": intent.key }, 180_000)
    if (r.status !== 200 || typeof r.body?.id !== "string") throw new Error(`classic create ${kind} VM: HTTP ${r.status} ${short(r.body)}`)
    const nonce = randomBytes(12).toString("hex")
    state.vms.push({ id: r.body.id, kind, nonce, scope })
    ;(intent as { resolved?: string }).resolved = r.body.id
    save(state)
    await until(`classic ${kind} VM running`, 8 * 60_000, 5000, async () => {
      const g = await http("GET", `${cfg.ep.classic}/api/vm/${encodeURIComponent(r.body.id)}`, undefined, await classicHeaders(owner().id, scope))
      if (g.status !== 200) throw new Error(`GET HTTP ${g.status}`)
      if (g.body?.status === "failed") throw new Error(`classic VM failed: ${short(g.body)}`)
      return g.body?.status === "running" ? true : null
    })
    const made = state.vms.at(-1)!
    await classicExec(made, writeWorkspaceScript(nonce))
    const manifest = await classicExec(made, manifestScript)
    if (!manifest.includes(`commit nonce ${nonce}`)) throw new Error(`manifest misses the commit: ${short(manifest)}`)
    state.manifests[made.id] = manifest.trim()
    save(state)
    return `${r.body.id} (${memoryMb} MiB) running; manifest sha256 ${createHash("sha256").update(manifest.trim()).digest("hex").slice(0, 12)}`
  }

  const plans: Record<"user" | "team", Plan | null> = { user: null, team: null }
  const subjects = () => [
    ["user", owner().id] as const,
    ["team", state.team!.id] as const,
  ]

  // SETUP and UPGRADE
  const setupOk = await run(checks, "setup", "owner and member test accounts on classic staging", async () => {
    const o = await makeUser("owner")
    const m = await makeUser("member")
    const plan = await classicPlan(o)
    if (plan === "pro" || plan === "max") throw new Error(`a new account already reads ${plan}`)
    return `owner ${o}, member ${m}; owner's classic plan before upgrade: ${plan}`
  })
  const upgraded = setupOk && (await run(checks, "upgrade", "owner to Pro in TEST mode", () => upgradeToPro(owner().id, owner().email)))
  if (upgraded)
    await run(checks, "upgrade", "classic reports the owner as Pro", async () =>
      until("classic plan pro", 2 * 60_000, 5000, async () => {
        const p = await classicPlan(owner().id)
        return p === "pro" ? `classic planId ${p}` : null
      }),
    )

  // CONTENT
  const contentOk =
    upgraded &&
    (await run(checks, "content", "personal VM with workspace on classic", async () => {
      const own = await stack("GET", `/teams?user_id=${encodeURIComponent(owner().id)}`)
      if (own.status !== 200 || !Array.isArray(own.body?.items)) throw new Error(`owner teams: HTTP ${own.status}`)
      if (own.body.items.length === 1) state.personalTeam = { id: String(own.body.items[0].id), created: false }
      else {
        const pt = await stack("POST", "/teams", { display_name: `${cfg.tag} personal ${state.tag}`, creator_user_id: owner().id, server_metadata: { isPersonal: true, migration_test_tag: cfg.tag } })
        if (typeof pt.body?.id !== "string") throw new Error(`personal team: HTTP ${pt.status}`)
        state.personalTeam = { id: pt.body.id, created: true }
      }
      save(state)
      return makeVm("personal", state.personalTeam.id, 8192)
    })) &&
    (await run(checks, "content", "team VM with workspace on classic (2-member team)", async () => {
      const t = await stack("POST", "/teams", { display_name: `${cfg.tag} team ${state.tag}`, creator_user_id: owner().id, server_metadata: { migration_test_tag: cfg.tag } })
      if (typeof t.body?.id !== "string") throw new Error(`create team: HTTP ${t.status} ${short(t.body)}`)
      state.team = { id: t.body.id }
      save(state)
      const member = state.users.find((u) => u.role === "member")!
      const mm = await stack("POST", `/team-memberships/${t.body.id}/${member.id}`, {})
      if (mm.status !== 200 && mm.status !== 201) throw new Error(`add member: HTTP ${mm.status}`)
      // The team's own plan record (NEXT admits a shared machine under the team's plan, not a member's).
      const p = await stack("PATCH", `/teams/${t.body.id}`, { client_read_only_metadata: { cmuxPlan: "team" } })
      if (p.status !== 200) throw new Error(`team plan: HTTP ${p.status}`)
      return makeVm("team", t.body.id, 4096)
    }))

  // NEXT LOGIN and entitlement, before any copy
  const nextUser = setupOk ? userIdFor(cfg.keys.project, owner().id) : ""
  if (upgraded)
    await run(checks, "upgrade", "classic still reports Pro after VMs and teams (entitlement durable)", async () => {
      const p = await classicPlan(owner().id)
      const live = (await stack("GET", `/users/${owner().id}`)).body?.client_read_only_metadata ?? {}
      if (p !== "pro") throw new Error(`classic planId ${p}; record ${JSON.stringify({ cmuxPlan: live.cmuxPlan ?? null, cmuxVmPlan: live.cmuxVmPlan ?? null })}`)
      return `classic planId ${p}; record cmuxVmPlan=${live.cmuxVmPlan}`
    })
  if (upgraded) {
    await run(checks, "next-login", "owner signs in to NEXT with the classic password; same derived ids", async () => {
      const { value } = await nextEnsure(owner().email)
      const got = JSON.stringify(value)
      if (!got.includes(nextUser)) throw new Error(`user.ensure answered ${short(value)}, want ${nextUser}`)
      return `NEXT user ${nextUser}, personal team ${personalTeamIdFor(nextUser)}`
    })
    await run(checks, "next-login", "NEXT reads the owner's Pro entitlement (no NEXT purchase)", async () => {
      const plan = await until("NEXT plan pro", 3 * 60_000, 10_000, async () => {
        const p = await nextPlan(owner().email, personalTeamIdFor(nextUser))
        if (p !== "pro") {
          const live = await stack("GET", `/users/${owner().id}`)
          throw new Error(`NEXT answered plan_id ${p}; sign-in record cmuxPlan=${JSON.stringify(live.body?.client_read_only_metadata?.cmuxPlan ?? null)}, teams ${JSON.stringify(((await stack("GET", `/teams?user_id=${owner().id}`)).body?.items ?? []).length)}`)
        }
        return p
      })
      return `cloud.plan.get on ${personalTeamIdFor(nextUser)}: plan_id ${plan}`
    })
  }

  // DRY RUN
  const dryOk =
    contentOk &&
    (await run(checks, "dry-run", "plan --user and --team read only: every VM copy, nothing needs a decision", async () => {
      const out: string[] = []
      for (const [kind, subject] of subjects()) {
        const dir = join(cfg.out, kind)
        const vmId = vm(kind === "user" ? "personal" : "team").id
        const plan = await until(`plan --${kind} shows the VM`, 4 * 60_000, 15_000, async () => {
          await cliOk(cfg, ["plan", `--${kind}`, subject, "--source", "postgres", "--stack-project", cfg.keys.project, "--out", dir])
          const p = JSON.parse(readFileSync(join(dir, "plan.json"), "utf8")) as Plan
          const e = p.entries.find((x) => x.kind === "cloud_vm" && x.upstream_vm_id === vmId)
          if (!e || e.action !== "copy") throw new Error(`VM ${vmId} is ${e?.action ?? "absent"}`)
          if (p.counts["needs-decision"] > 0) throw new Error(`${p.counts["needs-decision"]} need a decision`)
          return p
        })
        plans[kind] = plan
        out.push(`${kind}: copy ${plan.counts.copy}, carried ${plan.counts.carried}, link ${plan.counts.link}, not-migrated ${plan.counts["not-migrated"]}`)
      }
      return out.join("; ")
    })) &&
    (await run(checks, "dry-run", "batch dry run: both subjects admitted by NEXT, nothing sent", async () => {
      const r = JSON.parse(await cliOk(cfg, ["batch", ...subjects().flatMap(([k, id]) => ["--subject", `${k}:${id}`]), "--ledger-dir", state.ledgerDir, "--stack-project", cfg.keys.project, "--json"])) as { subjects: { admitted: string[]; refused: unknown[]; outcome: string }[]; totals: Record<string, number> }
      if (r.totals["sent"] !== 0) throw new Error(`dry run sent ${r.totals["sent"]}`)
      if (r.subjects.some((s) => s.refused.length > 0 || s.admitted.length !== 1)) throw new Error(`admission: ${short(r.subjects)}`)
      return `totals ${short(r.totals)}`
    })) &&
    (await run(checks, "dry-run", "census covers the test VMs (allowlisted staging read)", async () => {
      const c = JSON.parse(await cliOk(cfg, ["census", "--json", "--reveal-ids"])) as { vms: { by_bucket: Record<string, number> } }
      const admitted = c.vms.by_bucket["copy:admitted"] ?? 0
      if (admitted < 2) throw new Error(`census admitted ${admitted}`)
      return `census buckets ${short(c.vms.by_bucket)}`
    }))

  // MIGRATE (needs the platform's internal token)
  const tokenBlocked = cfg.internalToken ? null : "INTERNAL_TOKEN for the NEXT staging platform is not available to this run (the only current copy is the GitHub environment secret PLATFORM_STAGING_INTERNAL_TOKEN)"
  let migrated = false
  if (dryOk) {
    migrated = await run(
      checks,
      "migrate",
      "batch --execute (test accounts only), verify",
      async () => {
        state.migrated = true
        save(state)
        const r = JSON.parse(await cliOk(cfg, ["batch", ...subjects().flatMap(([k, id]) => ["--subject", `${k}:${id}`]), "--ledger-dir", state.ledgerDir, "--stack-project", cfg.keys.project, "--execute", "--test-tag", cfg.tag, "--json"])) as { totals: Record<string, number> }
        for (const p of Object.values(plans)) {
          const v = JSON.parse(await cliOk(cfg, ["verify", "--ledger", join(state.ledgerDir, `${p!.migration_id}.jsonl`), "--json"])) as { ok: boolean }
          if (!v.ok) throw new Error(`verify ${p!.migration_id} failed`)
        }
        return `totals ${short(r.totals)}; verify ok`
      },
      tokenBlocked,
    )
    for (const kind of ["user", "team"] as const)
      await run(
        checks,
        "migrate",
        `${kind} machine on NEXT: same workspace (git, settings, 2 MiB file, nonce) and runnable`,
        async () => {
          const p = plans[kind]!
          const rows = JSON.parse(await cliOk(cfg, ["status", "--ledger", join(state.ledgerDir, `${p.migration_id}.jsonl`), "--json"])) as { machine?: string; overall: string }[]
          const machine = rows[0]?.machine
          if (!machine || rows[0]?.overall !== "done") throw new Error(`ledger ${short(rows)}`)
          const want = state.manifests[vm(kind === "user" ? "personal" : "team").id]!
          const notes: string[] = []
          const got = await nextReady(machine, p.subject.next_team_id, notes)
          if (!sameManifest(got, want)) throw new Error(`manifest differs: ${short(got)}`)
          const echo = await nextExec(machine, p.subject.next_team_id, "uname -s && echo runnable")
          if (!echo.includes("runnable")) throw new Error(`exec: ${short(echo)}`)
          return `${machine} in ${p.subject.next_team_id}: manifest identical (${got.trim().split("\n").length} lines), exec runs${notes.length ? ` (${notes.join("; ")})` : ""}`
        },
        migrated ? null : tokenBlocked ?? "migrate did not pass",
      )
    await run(
      checks,
      "migrate",
      "re-running the batch sends nothing (idempotent, resumable)",
      async () => {
        const r = JSON.parse(await cliOk(cfg, ["batch", ...subjects().flatMap(([k, id]) => ["--subject", `${k}:${id}`]), "--ledger-dir", state.ledgerDir, "--stack-project", cfg.keys.project, "--execute", "--test-tag", cfg.tag, "--json"])) as { totals: Record<string, number> }
        if (r.totals["sent"] !== 0) throw new Error(`second batch sent ${r.totals["sent"]}`)
        return "sent 0"
      },
      migrated ? null : tokenBlocked ?? "migrate did not pass",
    )
  }

  // NEW USERS on both sides
  if (setupOk) {
    const freshOk = await run(checks, "new-users", "a fresh sign-up works on classic and on NEXT (free)", async () => {
      const id = await makeUser("fresh")
      const cp = await classicPlan(id)
      const { value } = await nextEnsure(fresh()!.email)
      const nu = userIdFor(cfg.keys.project, id)
      if (!JSON.stringify(value).includes(nu)) throw new Error(`NEXT user.ensure: ${short(value)}`)
      const np = await nextPlan(fresh()!.email, personalTeamIdFor(nu))
      if (np === "pro") throw new Error("a fresh account reads pro on NEXT")
      return `classic plan ${cp}; NEXT user ${nu} plan ${np}`
    })
    if (freshOk)
      await run(checks, "new-users", "the fresh account upgrades and both sides follow", async () => {
        const f = fresh()!
        const up = await upgradeToPro(f.id, f.email)
        const cp = await until("classic pro", 2 * 60_000, 5000, async () => ((await classicPlan(f.id)) === "pro" ? "pro" : null))
        const np = await until("NEXT pro", 3 * 60_000, 10_000, async () => {
          const p = await nextPlan(f.email, personalTeamIdFor(userIdFor(cfg.keys.project, f.id)))
          return p === "pro" ? p : null
        })
        return `${up}; classic ${cp}; NEXT ${np}`
      })
  }

  // BILLING
  if (upgraded)
    await run(checks, "billing", "one active subscription per test customer, no NEXT subscription, no extra charge", async () => {
      if (!stripe) throw new Error("unreachable")
      const out: string[] = []
      for (const cust of state.stripe.customers) {
        const subs = await stripe("GET", `/subscriptions?customer=${cust}&status=all&limit=20`)
        const active = (subs.body?.data ?? []).filter((s: any) => ["active", "trialing", "past_due"].includes(s.status))
        const nextSubs = active.filter((s: any) => String(s.metadata?.plan ?? "").startsWith("next_"))
        if (active.length !== 1) throw new Error(`${cust}: ${active.length} active subscriptions`)
        if (nextSubs.length > 0) throw new Error(`${cust}: a NEXT subscription exists`)
        const inv = await stripe("GET", `/invoices?customer=${cust}&limit=20`)
        const paid = (inv.body?.data ?? []).filter((i: any) => i.status === "paid")
        if (paid.length > 1) throw new Error(`${cust}: ${paid.length} paid invoices (double charge)`)
        out.push(`${cust}: 1 active (${active[0].items?.data?.[0]?.price?.id}), ${paid.length} paid TEST invoice(s)`)
      }
      return out.join("; ")
    }, noPayments)

  // ROLLBACK
  if (migrated)
    await run(checks, "rollback", "rollback leaves NEXT with nothing and classic unchanged", async () => {
      for (const p of Object.values(plans)) {
        const ledger = join(state.ledgerDir, `${p!.migration_id}.jsonl`)
        await cliOk(cfg, ["rollback", "--ledger", ledger])
        const v = JSON.parse(await cliOk(cfg, ["verify", "--ledger", ledger, "--json"])) as { ok: boolean; rows: { expect: string }[] }
        if (!v.ok || v.rows.some((r) => r.expect !== "absent")) throw new Error(`verify after rollback: ${short(v.rows)}`)
      }
      state.migrated = false
      save(state)
      for (const v of state.vms) {
        const m = await classicExec(v, manifestScript)
        if (!sameManifest(m, state.manifests[v.id]!)) throw new Error(`classic ${v.kind} VM changed: ${short(m)}`)
      }
      return "NEXT verify: none; classic manifests unchanged"
    })
  else if (contentOk)
    await run(checks, "rollback", "classic VMs unchanged by the run", async () => {
      for (const v of state.vms) {
        const m = await classicExec(v, manifestScript)
        if (!sameManifest(m, state.manifests[v.id]!)) throw new Error(`classic ${v.kind} VM changed: ${short(m)}`)
      }
      return `${state.vms.length} classic manifests unchanged`
    })
  return checks
}

const teardown = async (cfg: Config, state: E2eState, save: (s: E2eState) => void): Promise<string> => {
  const notes: string[] = []
  const failures: string[] = []
  if (state.migrated && !cfg.internalToken) failures.push("NEXT machines were copied but INTERNAL_TOKEN is missing: run --teardown-only again with it (NEXT rollback not done)")
  if (state.migrated && cfg.internalToken) {
    for (const f of existsSync(state.ledgerDir) ? (await Array.fromAsync(new Bun.Glob("*.jsonl").scan(state.ledgerDir))) : []) {
      const r = await cli(cfg, ["rollback", "--ledger", join(state.ledgerDir, f)])
      if (r.code !== 0) failures.push(`NEXT rollback ${f}: ${(r.stderr || r.stdout).slice(-300)}`)
      else notes.push(`NEXT rollback ${f}`)
    }
  }
  const stripe = cfg.stripeKey ? stripeTest(cfg.stripeKey) : null
  if (!stripe && state.stripe.subscriptions.length + state.stripe.customers.length > 0) failures.push("test payment objects recorded but no key to delete them")
  if (stripe) for (const s of state.stripe.subscriptions) {
    const r = await stripe("DELETE", `/subscriptions/${s}`)
    if (r.status === 200 || r.body?.error?.code === "resource_missing") notes.push(`cancelled ${s}`)
    else failures.push(`cancel ${s}: HTTP ${r.status}`)
  }
  if (stripe) for (const c of state.stripe.customers) {
    const r = await stripe("DELETE", `/customers/${c}`)
    if (r.status === 200 || r.body?.error?.code === "resource_missing") notes.push(`deleted customer ${c}`)
    else failures.push(`delete ${c}: HTTP ${r.status}`)
  }
  if (stripe) {
    state.stripe = { customers: [], subscriptions: [] }
    save(state)
  }
  // The sign-in service makes a team per sign-up ("<display name>'s Team"); teardownState deletes only the teams this
  // run made itself. Record each test user's own auto team (named after this run's tag, no member outside this run)
  // before the users go, and delete it once no classic VM is left under it.
  const stackH = {
    "x-stack-access-type": "server",
    "x-stack-project-id": cfg.keys.project,
    "x-stack-secret-server-key": cfg.keys.serverKey,
    ...(cfg.keys.clientKey ? { "x-stack-publishable-client-key": cfg.keys.clientKey } : {}),
  }
  const ours = new Set(state.users.map((u) => u.id))
  state.autoTeams ??= []
  for (const u of state.users.filter((x) => !x.gone)) {
    const r = await http("GET", `${cfg.ep.stackApi}/api/v1/teams?user_id=${encodeURIComponent(u.id)}`, undefined, stackH)
    for (const t of (r.body?.items ?? []) as { id: string; display_name?: string }[]) {
      if (!String(t.display_name ?? "").startsWith(`${cfg.tag} `) || state.autoTeams.includes(t.id)) continue
      // Fail closed: a failed read, a missing list or a second page keeps the team (a leftover, never a wrong delete).
      const m = await http("GET", `${cfg.ep.stackApi}/api/v1/users?team_id=${encodeURIComponent(t.id)}&limit=100`, undefined, stackH)
      const members = m.status === 200 && Array.isArray(m.body?.items) && !m.body?.pagination?.next_cursor ? (m.body.items as { id: string }[]) : null
      if (members === null) failures.push(`sign-up team ${t.id}: could not read its members (HTTP ${m.status}); left in place`)
      else if (members.length > 0 && members.every((x) => ours.has(x.id))) state.autoTeams.push(t.id)
    }
  }
  save(state)
  let classicDone = false
  try {
    notes.push(await teardownState(state, { http, ep: cfg.ep, keys: cfg.keys, save: (s) => save(s as E2eState) }))
    classicDone = true
  } catch (e) {
    failures.push(message(e))
  }
  if (classicDone) {
    for (const id of state.autoTeams) {
      const r = await http("DELETE", `${cfg.ep.stackApi}/api/v1/teams/${encodeURIComponent(id)}`, undefined, stackH)
      if (r.status === 200 || r.status === 404) notes.push(`deleted sign-up team ${id}`)
      else failures.push(`sign-up team ${id}: HTTP ${r.status}`)
    }
    state.autoTeams = []
    save(state)
  }
  if (failures.length > 0) throw new Error(`teardown: ${failures.join("; ")} (done: ${notes.join(", ")})`)
  return notes.join(", ")
}

const main = async (argv: string[], env: NodeJS.ProcessEnv): Promise<number> => {
  const { values } = parseArgs({
    args: argv,
    options: {
      out: { type: "string" },
      tag: { type: "string" },
      "classic-url": { type: "string" },
      platform: { type: "string" },
      "next-api": { type: "string" },
      "pro-price": { type: "string" },
      "teardown-only": { type: "boolean" },
    },
  })
  const need = (k: string) => {
    const v = env[k]?.trim()
    if (!v) throw new Error(`missing ${k}`)
    return v
  }
  const out = values.out ?? "classic-migration-e2e"
  mkdirSync(out, { recursive: true })
  const tag = values.tag ?? ""
  if (!/^migration-test-[a-z0-9-]{1,40}$/.test(tag)) throw new Error("--tag must look like migration-test-<label>")
  const cfg: Config = {
    out,
    tag,
    keys: { project: need("NEXT_PUBLIC_STACK_PROJECT_ID"), clientKey: env["NEXT_PUBLIC_STACK_PUBLISHABLE_CLIENT_KEY"]?.trim() ?? "", serverKey: need("STACK_SECRET_SERVER_KEY") },
    ep: { stackApi: (env["STACK_API_URL"]?.trim() || "https://api.stack-auth.com").replace(/\/+$/, ""), classic: (values["classic-url"] ?? "https://cmux-staging.vercel.app").replace(/\/+$/, "") },
    nextApi: (values["next-api"] ?? "https://cloud-api-staging.cmux.dev").replace(/\/+$/, ""),
    platform: (values.platform ?? "https://cmux-platform-staging.debussy.workers.dev").replace(/\/+$/, ""),
    internalToken: env["INTERNAL_TOKEN"]?.trim() || null,
    databaseUrl: need("CLASSIC_DATABASE_URL"),
    hostAllow: need("CLASSIC_DB_HOST_ALLOW"),
    stripeKey: env["STRIPE_TEST_KEY"]?.trim() || null,
    proPrice: values["pro-price"] ?? (env["STRIPE_TEST_PRO_PRICE"]?.trim() || null),
  }
  // Staging only: the dev/staging sign-in project; the production project is refused.
  if (cfg.keys.project === "9790718f-14cd-4f7e-824d-eaf527a82b82") throw new Error("refusing the production sign-in project")
  const statePath = join(out, "state.json")
  const save = (s: E2eState) => writeFileSync(statePath, `${JSON.stringify(s, null, 2)}\n`)
  if (values["teardown-only"]) {
    if (!existsSync(statePath)) return 0
    const state = JSON.parse(readFileSync(statePath, "utf8")) as E2eState
    console.log(noEmail(await teardown(cfg, state, save)))
    return 0
  }
  const state: E2eState = {
    tag: randomBytes(4).toString("hex"),
    users: [],
    team: null,
    vms: [],
    ledgers: [],
    stripe: { customers: [], subscriptions: [] },
    manifests: {},
    migrated: false,
    ledgerDir: join(out, "ledgers"),
  }
  save(state)
  const t0 = performance.now()
  let checks: Check[] = []
  try {
    checks = await e2e(cfg, state, save)
  } catch (e) {
    // Keep the verdict and the exit code in step: an escaped error is a failed check, never a lost run.
    checks.push({ step: "harness", name: "the run finished without an escaped error", result: "fail", detail: message(e), seconds: 0 })
  } finally {
    const t1 = performance.now()
    try {
      const note = await teardown(cfg, state, save)
      checks.push({ step: "teardown", name: "every tagged test resource deleted", result: "pass", detail: note, seconds: (performance.now() - t1) / 1000 })
    } catch (e) {
      checks.push({ step: "teardown", name: "every tagged test resource deleted", result: "fail", detail: message(e), seconds: (performance.now() - t1) / 1000 })
    }
    const hidden = [cfg.keys.serverKey, cfg.internalToken ?? "", cfg.stripeKey ?? "", cfg.databaseUrl].filter((x) => x.length >= 8)
    for (const c of checks) {
      for (const h of hidden) c.detail = c.detail.split(h).join("[hidden]")
      // The uploaded artifact names no account by email, test accounts included.
      c.detail = noEmail(c.detail)
    }
    const meta = { tag: cfg.tag, run: state.tag, classic: cfg.ep.classic, "NEXT API": cfg.nextApi, platform: cfg.platform, minutes: ((performance.now() - t0) / 60000).toFixed(1) }
    writeFileSync(join(out, "e2e.json"), `${JSON.stringify({ verdict: verdict(checks), meta, checks }, null, 2)}\n`)
    const md = renderChecks(checks, meta)
    writeFileSync(join(out, "e2e.md"), md)
    process.stdout.write(`\n${md}`)
  }
  return verdict(checks).ok ? 0 : 1
}

if (import.meta.main)
  main(process.argv.slice(2), process.env).then(
    (code) => process.exit(code),
    (e: unknown) => {
      process.stderr.write(`e2e: ${message(e)}\n`)
      process.exit(1)
    },
  )
