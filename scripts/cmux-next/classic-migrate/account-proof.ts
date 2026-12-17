#!/usr/bin/env bun
// The account-level end-to-end proof of the classic → NEXT migration, on staging. staging-proof.ts proves the VM
// copy; this proves what a customer sees: sign-in on both sides, the paid plan carried over, the machine and its
// files on NEXT, nothing charged twice, classic untouched, new people still able to sign up and upgrade, and
// rollback. Every account it makes is new and tagged (`migration-test-<label>` in the email and the name); it
// touches no other account, and teardown deletes only what its state file lists.
//
//   bun account-proof.ts prepare-paid --out DIR     make one tagged account and print its test-mode checkout link
//   bun account-proof.ts run --out DIR              the proof (uses DIR/paid.json when prepare-paid made one)
//   bun account-proof.ts teardown --out DIR         delete what DIR/state.json and DIR/paid.json list
//
// A check is pass, fail or not-run. `not-run` is never a pass: the verdict line names every check that did not run.
import { randomBytes } from "node:crypto"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { parseArgs } from "node:util"
import { expectedNextPlan, planMirrorOf, type BillingAudit } from "./entitlement.ts"
import { personalTeamIdFor, userIdFor } from "./ids.ts"
import type { Plan } from "./plan.ts"
import { classicSession, SCOPE_HEADER, teardownState, type Http, type ProofState, type StackKeys } from "./staging-proof.ts"

export type Result = "pass" | "fail" | "not-run"
export interface Check {
  id: string
  what: string
  result: Result
  detail: string
}

/** The first line of the report. "verified end to end" only when every check ran and passed. */
export const verdict = (checks: Check[]): { ok: boolean; line: string } => {
  const failed = checks.filter((c) => c.result === "fail")
  const skipped = checks.filter((c) => c.result === "not-run")
  if (checks.length > 0 && failed.length === 0 && skipped.length === 0)
    return { ok: true, line: `verified end to end: ${checks.length} of ${checks.length} checks passed` }
  const parts = [
    failed.length > 0 ? `${failed.length} failed (${failed.map((c) => c.id).join(", ")})` : "",
    skipped.length > 0 ? `${skipped.length} not run (${skipped.map((c) => c.id).join(", ")})` : "",
  ].filter((p) => p !== "")
  return {
    ok: false,
    line: `NOT verified end to end: ${checks.filter((c) => c.result === "pass").length} of ${checks.length} checks passed; ${parts.join("; ") || "no check ran"}`,
  }
}

export const renderChecks = (checks: Check[], meta: Record<string, string> = {}): string => {
  const cell = (s: string) => s.replaceAll("|", "\\|").replaceAll("\n", " ")
  return `${[
    verdict(checks).line,
    "",
    ...Object.entries(meta).map(([k, v]) => `- ${k}: ${v}`),
    "",
    "| check | result | what | detail |",
    "| --- | --- | --- | --- |",
    ...checks.map((c) => `| ${c.id} | ${c.result === "pass" ? "PASS" : c.result === "fail" ? "FAIL" : "NOT RUN"} | ${cell(c.what)} | ${cell(c.detail)} |`),
  ].join("\n")}\n`
}

/** Removes every secret-like value from a detail before it is printed or written. */
export const redact = (text: string, hidden: string[]) => {
  let out = text
  for (const h of hidden) if (h.length >= 6) out = out.split(h).join("[hidden]")
  return out
}

/** The billing facts of one account that a migration must leave exactly as they were. */
export interface BillingSnapshot {
  mirror: string
  classic: string
  next_payment_method: boolean | null
  next_plan: string | null
}
export const sameBilling = (a: BillingSnapshot, b: BillingSnapshot): string[] =>
  (Object.keys(a) as (keyof BillingSnapshot)[]).flatMap((k) =>
    a[k] === b[k] ? [] : [`${k}: ${String(a[k])} before, ${String(b[k])} after`],
  )

/** A NEXT plan answer as a paid plan id, or null: staging answers a stand-in plan for a team with no paid plan. */
export const paidPlanOf = (planId: unknown): string | null =>
  typeof planId === "string" && expectedNextPlan({ cmuxPlan: planId, cmuxVmPlan: null, cmuxNextPlan: null }, true) === planId
    ? planId
    : typeof planId === "string" && planId.startsWith("next_")
      ? planId
      : null

// ------------------------------------------------------------------------------------------------------------
// The staging run (network; the pure parts above are unit-tested).

const message = (e: unknown) => (e instanceof Error ? e.message : String(e))
const short = (v: unknown) => JSON.stringify(v ?? null).slice(0, 240)
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))
const http: Http = async (method, url, body, headers = {}, timeoutMs = 60_000) => {
  const res = await fetch(url, {
    method,
    headers: { ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    signal: AbortSignal.timeout(timeoutMs),
  })
  const text = await res.text()
  try {
    return { status: res.status, body: text ? JSON.parse(text) : {} }
  } catch {
    return { status: res.status, body: { raw: text.slice(0, 200) } }
  }
}
/** Thrown inside `until` to end the wait now: the awaited state can no longer come. */
class Stop extends Error {}
const until = async <T>(what: string, budgetMs: number, everyMs: number, fn: () => Promise<T | null>): Promise<T> => {
  const t0 = Date.now()
  let last = ""
  for (;;) {
    try {
      const v = await fn()
      if (v !== null) return v
    } catch (e) {
      if (e instanceof Stop) throw new Error(`${what}: ${e.message}`)
      last = message(e)
    }
    if (Date.now() - t0 > budgetMs) throw new Error(`${what}: not within ${Math.round(budgetMs / 1000)} s${last ? ` (last: ${last})` : ""}`)
    await sleep(everyMs)
  }
}

const MAIN = join(import.meta.dirname, "main.ts")
const MARKER = "/var/tmp/cmux-classic-migration-proof"

interface Config {
  out: string
  label: string
  keys: StackKeys
  stackApi: string
  /** Classic with VMs (staging) and classic with test-mode checkout (may be the same origin, or none). */
  classic: string
  classicBilling: string | null
  nextApi: string
  platform: string
  internalToken: string | null
  databaseUrl: string
  hostAllow: string
}

interface Account {
  role: "comp" | "paid" | "free" | "late"
  id: string
  email: string
  team: string | null
}
interface State {
  proof: ProofState
  accounts: Account[]
  next_machines: { team: string; id: string; owner: string }[]
}

const stackHeaders = (k: StackKeys, access: "server" | "client") => ({
  "x-stack-access-type": access,
  "x-stack-project-id": k.project,
  ...(access === "server" ? { "x-stack-secret-server-key": k.serverKey } : {}),
  ...(k.clientKey ? { "x-stack-publishable-client-key": k.clientKey } : {}),
})

const run = (cfg: Config, state: State, save: () => void) => {
  const checks: Check[] = []
  const ep = { stackApi: cfg.stackApi, classic: cfg.classic }
  const passwords = new Map<string, string>()
  const stack = (method: string, path: string, body?: unknown) =>
    http(method, `${cfg.stackApi}/api/v1${path}`, body, stackHeaders(cfg.keys, "server"))
  // Every detail is redacted before it is printed or kept: a failed call can quote a URL or a header.
  const hidden = [cfg.databaseUrl, cfg.internalToken ?? "", cfg.keys.serverKey, cfg.keys.clientKey]
  const check = async (id: string, what: string, body: () => Promise<string>, skip?: string | null) => {
    const fn = () => body().then((d) => redact(d, hidden), (e: unknown) => Promise.reject(new Error(redact(message(e), hidden))))
    if (skip) {
      checks.push({ id, what, result: "not-run", detail: skip })
      console.log(`NOT RUN ${id}: ${skip}`)
      return false
    }
    try {
      const detail = await fn()
      checks.push({ id, what, result: "pass", detail })
      console.log(`PASS    ${id}: ${detail}`)
      return true
    } catch (e) {
      checks.push({ id, what, result: "fail", detail: message(e) })
      console.log(`FAIL    ${id}: ${message(e)}`)
      return false
    }
  }
  const emailFor = (role: string) =>
    `cmux-staging-smoke+migration-test-${cfg.label}-${role}-${state.proof.tag}-${randomBytes(3).toString("hex")}@manaflow.dev`
  const account = (role: Account["role"]) => {
    const a = state.accounts.find((x) => x.role === role)
    if (!a) throw new Error(`no ${role} account`)
    return a
  }
  const record = (a: Account) => {
    state.accounts.push(a)
    // teardownState deletes the users it lists; "owner" is the one whose classic VMs it deletes first.
    state.proof.users.push({ id: a.id, email: a.email, role: a.role === "comp" ? "owner" : "member" })
    save()
  }
  const personalTeamOf = async (userId: string) => {
    const r = await stack("GET", `/teams?user_id=${encodeURIComponent(userId)}`)
    return r.status === 200 && Array.isArray(r.body?.items) && r.body.items.length === 1 ? String(r.body.items[0].id) : null
  }
  /** paid.json names an account this tool made: its email must carry this run's tag, or it is refused. */
  const ownPaidAccount = async (p: Account): Promise<Account> => {
    const r = await stack("GET", `/users/${encodeURIComponent(String(p.id))}`)
    const email = String(r.body?.primary_email ?? "")
    if (r.status !== 200 || !isTaggedEmail(email, cfg.label))
      throw new Error(`paid.json names an account that is not a migration-test-${cfg.label} account; refusing to use it`)
    return { role: "paid", id: String(r.body.id), email, team: await personalTeamOf(String(r.body.id)) }
  }
  const makeAccount = async (role: Account["role"], meta: Record<string, string> | null) => {
    const email = emailFor(role)
    const password = randomBytes(24).toString("base64url")
    const r = await stack("POST", "/users", {
      primary_email: email,
      primary_email_verified: true,
      primary_email_auth_enabled: true,
      password,
      display_name: `migration-test-${cfg.label} ${role}`,
      ...(meta ? { client_read_only_metadata: meta } : {}),
    })
    if ((r.status !== 200 && r.status !== 201) || typeof r.body?.id !== "string")
      throw new Error(`create ${role} account: HTTP ${r.status} ${short(r.body?.code ?? r.body)}`)
    passwords.set(r.body.id, password)
    // Recorded before any other call: an account that exists is always in the state file teardown reads.
    record({ role, id: r.body.id, email, team: null })
    account(role).team = await personalTeamOf(r.body.id)
    save()
    return account(role)
  }
  /** A fresh password for an account another process made (prepare-paid): none is ever stored. */
  const passwordOf = async (a: Account) => {
    const had = passwords.get(a.id)
    if (had) return had
    const password = randomBytes(24).toString("base64url")
    const r = await stack("PATCH", `/users/${a.id}`, { password })
    if (r.status !== 200) throw new Error(`set a password for ${a.role}: HTTP ${r.status}`)
    passwords.set(a.id, password)
    return password
  }
  // One sign-in per account per five minutes: the sign-in service limits the rate of password sign-ins.
  const sessions = new Map<string, { bearer: string; at: number }>()
  const nextToken = async (a: Account) => {
    const cached = sessions.get(a.id)
    if (cached && Date.now() - cached.at < 5 * 60_000) return cached.bearer
    const r = await http(
      "POST",
      `${cfg.stackApi}/api/v1/auth/password/sign-in`,
      { email: a.email, password: await passwordOf(a) },
      stackHeaders(cfg.keys, "client"),
    )
    if (r.status !== 200 || typeof r.body?.access_token !== "string") throw new Error(`sign-in as ${a.role}: HTTP ${r.status} ${short(r.body?.code)}`)
    sessions.set(a.id, { bearer: String(r.body.access_token), at: Date.now() })
    return String(r.body.access_token)
  }
  const nextRead = async (a: Account, op: string) => {
    const r = await http("POST", `${cfg.nextApi}/v1/read`, { op, params: {} }, { authorization: `Bearer ${await nextToken(a)}` })
    if (r.status !== 200) throw new Error(`NEXT ${op} as ${a.role}: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`)
    return r.body?.value ?? {}
  }
  const nextOp = async (a: Account, op: string, params: unknown, key: string, team?: string) =>
    http(
      "POST",
      `${cfg.nextApi}/v1/ops`,
      { op, params, idempotency_key: key },
      { authorization: `Bearer ${await nextToken(a)}`, ...(team ? { "x-cmux-team": team } : {}) },
      90_000,
    )
  const classicGet = async (origin: string, a: Account, path: string, scope?: string | null) => {
    const headers = await classicSession(http, { ...ep, classic: origin }, cfg.keys, a.id)
    return http("GET", `${origin}${path}`, undefined, scope ? { ...headers, [SCOPE_HEADER]: scope } : headers)
  }
  const mirrorOf = async (a: Account) => {
    const r = await stack("GET", `/users/${a.id}`)
    if (r.status !== 200) throw new Error(`read the sign-in record of ${a.role}: HTTP ${r.status}`)
    return planMirrorOf(r.body?.client_read_only_metadata ?? null)
  }
  /** The classic deployment that holds an account's billing: the test-checkout one for `paid`, staging for the rest. */
  const billingHome = (a: Account) => (a.role === "paid" && cfg.classicBilling ? cfg.classicBilling : cfg.classic)
  const snapshot = async (a: Account): Promise<BillingSnapshot> => {
    const plan = await classicGet(billingHome(a), a, "/api/billing/plan")
    if (plan.status !== 200) throw new Error(`classic billing plan of ${a.role}: HTTP ${plan.status}`)
    const usage = await nextRead(a, "cloud.usage.current")
    const next = await nextRead(a, "cloud.plan.get")
    const b = plan.body
    return {
      mirror: JSON.stringify(await mirrorOf(a)),
      classic: JSON.stringify([b.planId, b.subscriptionPlanId, b.billingSource, b.billingManagement, b.teamPlanId]),
      next_payment_method: typeof usage?.payment_method?.attached === "boolean" ? usage.payment_method.attached : null,
      next_plan: paidPlanOf(next?.plan_id),
    }
  }
  const expectNextPlan = async (a: Account) => {
    const want = expectedNextPlan(await mirrorOf(a), true)
    // NEXT caches a plan read for up to a minute, and a no-plan answer for a minute more.
    const got = await until(`NEXT answers ${want ?? "no paid plan"} for ${a.role}`, 4 * 60_000, 15_000, async () => {
      const v = paidPlanOf((await nextRead(a, "cloud.plan.get"))?.plan_id)
      if (v !== want) throw new Error(`NEXT answers ${v ?? "no paid plan"}`)
      return { v }
    })
    return `${a.role}: sign-in record ${JSON.stringify(await mirrorOf(a))} -> NEXT plan ${got.v ?? "none (no paid plan)"}, as expected`
  }
  const cli = async (args: string[]) => {
    const p = Bun.spawn(["bun", MAIN, ...args], {
      env: {
        PATH: process.env["PATH"] ?? "",
        HOME: process.env["HOME"] ?? "",
        CLASSIC_DATABASE_URL: cfg.databaseUrl,
        CLASSIC_DB_HOST_ALLOW: cfg.hostAllow,
        CMUX_PLATFORM_ORIGIN: cfg.platform,
        ...(cfg.internalToken ? { INTERNAL_TOKEN: cfg.internalToken } : {}),
      },
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    })
    const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited])
    if (code !== 0) throw new Error(`classic-migrate ${args[0]} exited ${code}: ${(stderr || stdout).slice(-500)}`)
    return stdout
  }
  const vm = () => state.proof.vms[0]!
  const classicVmHeaders = async () => ({
    ...(await classicSession(http, ep, cfg.keys, account("comp").id)),
    [SCOPE_HEADER]: vm().scope!,
  })
  const classicReadsMarker = async () => {
    const r = await http("POST", `${cfg.classic}/api/vm/${encodeURIComponent(vm().id)}/exec`, { command: `cat ${MARKER}`, timeoutMs: 60_000 }, await classicVmHeaders(), 120_000)
    if (r.status !== 200 || String(r.body?.stdout ?? "").trim() !== vm().nonce) throw new Error(`classic VM exec: HTTP ${r.status} ${short(r.body?.stdout ?? r.body)}`)
  }
  const planDir = join(cfg.out, "user")
  const ledger = join(planDir, "ledger.jsonl")
  const before = new Map<string, BillingSnapshot>()

  const steps = async () => {
    const tokenSkip = cfg.internalToken ? null : "no INTERNAL_TOKEN for the platform in this environment; the copy runs only where the staging secret is"
    const dbSkip = cfg.databaseUrl ? null : "no classic DATABASE_URL in this environment"
    const paidFile = join(cfg.out, "paid.json")
    const paidSkip = existsSync(paidFile) ? null : "no paid.json: run prepare-paid and finish the test-mode checkout first"

    await check("accounts", "New tagged accounts: Pro by comp, free, and (when prepared) Pro by a test-mode purchase", async () => {
      await makeAccount("comp", { cmuxVmPlan: "pro" })
      await makeAccount("free", null)
      if (!paidSkip) {
        record(await ownPaidAccount(JSON.parse(readFileSync(paidFile, "utf8")) as Account))
      }
      return state.accounts.map((a) => `${a.role} ${a.id.slice(0, 8)}`).join(", ")
    })

    await check("classic.signin", "Each account signs in to classic and reads its plan", async () => {
      const out: string[] = []
      for (const a of state.accounts) {
        const r = await classicGet(billingHome(a), a, "/api/billing/plan")
        if (r.status !== 200 || r.body?.authenticated !== true) throw new Error(`${a.role}: HTTP ${r.status}`)
        out.push(`${a.role} planId=${r.body.planId} source=${r.body.billingSource}`)
      }
      return out.join("; ")
    })
    await check("classic.paid.purchase", "The purchased account holds Pro from a test-mode subscription (no real charge)", async () => {
      const r = await classicGet(cfg.classicBilling!, account("paid"), "/api/billing/plan")
      if (r.status !== 200 || r.body?.planId !== "pro" || r.body?.billingSource !== "stripe" || r.body?.isPro !== true)
        throw new Error(`classic answers ${short({ planId: r.body?.planId, source: r.body?.billingSource })}`)
      return "classic answers planId=pro from a subscription; the checkout was test mode"
    }, paidSkip ?? (cfg.classicBilling ? null : "no --classic-billing-url"))
    await check("classic.limits", "Classic gives the comp account Pro machine limits and the free account none", async () => {
      const comp = await classicGet(cfg.classic, account("comp"), "/api/vm", account("comp").team)
      const free = await classicGet(cfg.classic, account("free"), "/api/vm", account("free").team)
      if (comp.status !== 200 || comp.body?.limits?.planId !== "pro" || !(comp.body.limits.maxActiveVms > 0)) throw new Error(`comp: ${short(comp.body?.limits ?? comp.status)}`)
      if (free.status !== 200 || free.body?.limits?.planId === "pro") throw new Error(`free: ${short(free.body?.limits ?? free.status)}`)
      return `comp planId=pro maxActiveVms=${comp.body.limits.maxActiveVms}; free planId=${free.body.limits.planId} maxActiveVms=${free.body.limits.maxActiveVms}`
    })

    await check("next.signin", "The same accounts sign in to NEXT with the same credentials; the NEXT ids are the derived ones", async () => {
      const out: string[] = []
      for (const a of state.accounts) {
        const r = await nextOp(a, "user.ensure", {}, `migration-test-${cfg.label}-${state.proof.tag}-${a.role}`)
        const v = r.body?.value
        const user = userIdFor(cfg.keys.project, a.id)
        if (r.status !== 200 || r.body?.ok !== true) throw new Error(`${a.role}: HTTP ${r.status} ${short(r.body?.error)}`)
        if (v?.id !== user || v?.personal_team !== personalTeamIdFor(user) || v?.stack_user_id !== a.id)
          throw new Error(`${a.role}: NEXT ids are not the derived ones`)
        out.push(`${a.role} -> ${v.id}`)
      }
      return out.join("; ")
    })
    await check("next.plan.comp", "NEXT gives the comp account the plan classic gave it", () => expectNextPlan(account("comp")))
    await check("next.plan.paid", "NEXT gives the purchased account its Pro plan, with no billing write", () => expectNextPlan(account("paid")), paidSkip)
    await check("next.plan.free", "NEXT gives the free account no paid plan", () => expectNextPlan(account("free")))

    const haveVm = await check("classic.vm", "The comp account makes a classic machine and writes a file on it", async () => {
      const a = account("comp")
      if (!a.team) throw new Error("the comp account has no personal team to own the machine")
      const intent = { kind: "personal" as const, key: `migration-test-${cfg.label}-${state.proof.tag}`, scope: a.team, body: { provider: "freestyle", displayName: `migration-test-${cfg.label}-${state.proof.tag}` } }
      state.proof.creates = [intent]
      save()
      const headers = { ...(await classicSession(http, ep, cfg.keys, a.id)), [SCOPE_HEADER]: a.team }
      const r = await http("POST", `${cfg.classic}/api/vm`, intent.body, { ...headers, "idempotency-key": intent.key }, 180_000)
      if (r.status !== 200 || typeof r.body?.id !== "string") throw new Error(`classic create: HTTP ${r.status} ${short(r.body)}`)
      const nonce = randomBytes(12).toString("hex")
      state.proof.vms.push({ id: r.body.id, kind: "personal", nonce, scope: a.team })
      ;(intent as { resolved?: string }).resolved = r.body.id
      save()
      await until("the classic machine is running", 6 * 60_000, 5000, async () => {
        const g = await http("GET", `${cfg.classic}/api/vm/${encodeURIComponent(r.body.id)}`, undefined, await classicVmHeaders())
        if (g.body?.status === "failed") throw new Error("classic machine failed")
        return g.status === 200 && g.body?.status === "running" ? true : null
      })
      const w = await http("POST", `${cfg.classic}/api/vm/${encodeURIComponent(r.body.id)}/exec`, { command: `umask 022; printf %s ${nonce} > ${MARKER} && sync && cat ${MARKER}`, timeoutMs: 60_000 }, await classicVmHeaders(), 120_000)
      if (w.status !== 200 || String(w.body?.stdout ?? "").trim() !== nonce) throw new Error(`write the marker: HTTP ${w.status}`)
      return `machine ${r.body.id} running; marker file written and read back`
    })

    let plan: (Plan & { billing?: BillingAudit }) | null = null
    await check("dry_run", "The dry run plans the comp account: one machine to copy, Pro expected on NEXT, no billing blocker; it writes nothing", async () => {
      // Classic mirrors new users and machines by webhook: re-plan until the rows are there.
      plan = await until("the plan shows the machine as a copy", 4 * 60_000, 15_000, async () => {
        await cli(["plan", "--user", account("comp").id, "--source", "postgres", "--stack-project", cfg.keys.project, "--out", planDir])
        const p = JSON.parse(readFileSync(join(planDir, "plan.json"), "utf8")) as Plan & { billing?: BillingAudit }
        const copies = p.entries.filter((e) => e.action === "copy")
        if (copies.length !== 1 || copies[0]!.upstream_vm_id !== vm().id) throw new Error(`copy entries: ${copies.length}`)
        return p
      })
      const b = plan.billing
      if (!b || b.expected_next_plan !== "pro" || b.paid_source !== "grant" || b.live_subscriptions !== 0)
        throw new Error(`billing audit: ${short(b)}`)
      if (b.findings.some((f) => f.level === "blocker")) throw new Error(`billing blockers: ${short(b.findings)}`)
      if (plan.counts["needs-decision"] !== 0) throw new Error("the plan has needs-decision entries")
      const dry = await cli(["apply", "--plan", join(planDir, "plan.json"), "--dry-run", "--json"])
      if ((JSON.parse(dry) as { sent: number }).sent !== 0) throw new Error("the dry run sent a request")
      return `copy 1, carried ${plan.counts.carried}, needs-decision 0; billing: source grant, NEXT plan expected pro, 0 blockers; dry-run apply sent 0 requests`
    }, haveVm ? dbSkip : "the classic machine was not made")

    await check("billing.before", "Record each account's billing facts before the migration", async () => {
      for (const a of state.accounts) before.set(a.id, await snapshot(a))
      return state.accounts.map((a) => `${a.role}: classic ${before.get(a.id)!.classic}, NEXT payment method ${before.get(a.id)!.next_payment_method}`).join("; ")
    })

    await check("migrate", "Migrate: the machine is copied to NEXT, runs there, and holds the same file; a second apply sends nothing", async () => {
      const a = account("comp")
      state.proof.ledgers.push(ledger)
      save()
      await cli(["apply", "--plan", join(planDir, "plan.json"), "--ledger", ledger])
      const v = JSON.parse(await cli(["verify", "--ledger", ledger, "--json"])) as { ok: boolean }
      if (!v.ok) throw new Error("verify after apply failed")
      const rows = JSON.parse(await cli(["status", "--ledger", ledger, "--json"])) as { machine?: string; overall: string }[]
      const machine = rows[0]?.overall === "done" ? rows[0].machine : undefined
      if (!machine) throw new Error(`ledger shows ${rows[0]?.overall}`)
      const team = plan!.subject.next_team_id
      const statusOf = async () => {
        const list = await nextRead(a, "cloud.machine.list")
        const m = ((list?.machines ?? []) as { id?: string; status?: string; error?: { code?: string } | null }[]).find((x) => x.id === machine)
        return m ? { status: String(m.status), code: m.error?.code ?? null } : null
      }
      await until("the NEXT machine answers with the marker", 8 * 60_000, 10_000, async () => {
        // A failed machine never answers: say why at once and do not wait out the budget.
        const st = await statusOf()
        if (st?.status === "failed") throw new Stop(`the NEXT copy ${machine} is failed (${st.code ?? "no code"}): it was made from the classic disk but did not start`)
        const r = await http("POST", `${cfg.nextApi}/v1/cloud/machines/${encodeURIComponent(machine)}/exec`, { command: `cat ${MARKER}`, timeoutMs: 30_000 }, { authorization: `Bearer ${await nextToken(a)}`, "x-cmux-team": team }, 90_000)
        const out = String((r.body?.value ?? r.body)?.stdout ?? "").trim()
        if (r.status < 200 || r.status >= 300 || out !== vm().nonce) throw new Error(`exec HTTP ${r.status}`)
        return true
      })
      const list = await nextRead(a, "cloud.machine.list")
      if (!Array.isArray(list?.machines) || !list.machines.some((m: { id?: string }) => m.id === machine)) throw new Error("the owner's NEXT machine list does not show the machine")
      const again = JSON.parse(await cli(["apply", "--plan", join(planDir, "plan.json"), "--ledger", ledger, "--json"])) as { sent: number }
      if (again.sent !== 0) throw new Error(`re-apply sent ${again.sent} request(s)`)
      return `NEXT machine ${machine} in ${team} reads the classic marker; it is in the owner's machine list; re-apply sent 0`
    }, plan ? tokenSkip : "the dry run did not produce a plan")

    await check("billing.unchanged", "After the migration every account's billing facts are exactly as before: no customer, subscription or charge was added", async () => {
      const out: string[] = []
      for (const a of state.accounts) {
        const diff = sameBilling(before.get(a.id)!, await snapshot(a))
        if (diff.length > 0) throw new Error(`${a.role}: ${diff.join("; ")}`)
        out.push(`${a.role} same`)
      }
      return out.join("; ")
    }, existsSync(ledger) ? null : "the migration did not run, so there is no after-state to compare")
    await check("classic.untouched", "Classic still has the machine, running, with its file (a copy, never a move)", async () => {
      await classicReadsMarker()
      const g = await http("GET", `${cfg.classic}/api/vm/${encodeURIComponent(vm().id)}`, undefined, await classicVmHeaders())
      if (g.status !== 200 || g.body?.status !== "running") throw new Error(`classic machine status ${short(g.body?.status)}`)
      return "classic machine running and reads its marker"
    }, existsSync(ledger) ? null : "the migration did not run")

    await check("new_user.signup", "A new account made after the migration signs in to both classic and NEXT", async () => {
      // Made through the sign-in service's server API, as the other accounts: the public sign-up form sends a
      // verification email, and this proof sends no email to anyone.
      const a = await makeAccount("late", null)
      const c = await classicGet(cfg.classic, a, "/api/billing/plan")
      if (c.status !== 200 || c.body?.authenticated !== true) throw new Error(`classic: HTTP ${c.status}`)
      const n = await nextOp(a, "user.ensure", {}, `migration-test-${cfg.label}-${state.proof.tag}-late`)
      if (n.status !== 200 || n.body?.ok !== true) throw new Error(`NEXT: HTTP ${n.status}`)
      return `new account ${a.id.slice(0, 8)}; classic planId=${c.body.planId}; NEXT user ${n.body.value?.id}`
    })
    await check("new_user.checkout", "The new person can start a Pro purchase on classic (a test-mode checkout session; not completed)", async () => {
      const a = account("late")
      const headers = await classicSession(http, { ...ep, classic: cfg.classicBilling! }, cfg.keys, a.id)
      const r = await http("POST", `${cfg.classicBilling}/api/billing/checkout`, { plan: "pro" }, headers)
      const url = String(r.body?.url ?? "")
      if (r.status !== 200 || !/\/pay\/cs_test_/.test(url)) throw new Error(`checkout: HTTP ${r.status} ${short(r.body?.error ?? "no test-mode session")}`)
      return "classic answered a test-mode checkout session for Pro; it was left open, so nothing was bought"
    }, cfg.classicBilling ? (state.accounts.some((a) => a.role === "late") ? null : "the sign-up failed") : "no --classic-billing-url")
    await check("new_user.upgrade", "The new person is upgraded to Pro (comp) and both classic and NEXT show it", async () => {
      const a = account("late")
      const p = await stack("PATCH", `/users/${a.id}`, { client_read_only_metadata: { cmuxVmPlan: "pro" } })
      if (p.status !== 200) throw new Error(`comp upgrade: HTTP ${p.status}`)
      const c = await classicGet(cfg.classic, a, "/api/vm", a.team)
      if (c.status !== 200 || c.body?.limits?.planId !== "pro") throw new Error(`classic limits: ${short(c.body?.limits?.planId ?? c.status)}`)
      return `classic limits planId=pro; ${await expectNextPlan(a)}`
    }, state.accounts.some((a) => a.role === "late") ? null : "the sign-up failed")

    await check("rollback", "Rollback removes the NEXT copy; a second rollback sends nothing; classic still has the machine and its file", async () => {
      await cli(["rollback", "--ledger", ledger])
      const v = JSON.parse(await cli(["verify", "--ledger", ledger, "--json"])) as { ok: boolean; rows: { expect: string }[] }
      if (!v.ok || v.rows.some((r) => r.expect !== "absent")) throw new Error(`verify after rollback: ${short(v.rows)}`)
      const second = JSON.parse(await cli(["rollback", "--ledger", ledger, "--json"])) as { sent: number }
      if (second.sent !== 0) throw new Error(`second rollback sent ${second.sent}`)
      await classicReadsMarker()
      return "rolled back; verify finds no copy; second rollback sent 0; classic machine still reads its marker"
    }, existsSync(ledger) ? null : "the migration did not run")
  }

  const teardown = async () => {
    const left: string[] = []
    // NEXT gives a new team a machine of its own at first sign-in on staging: delete the ones of the test teams.
    // The NEXT copies first, by their ledger, whatever this process remembers of the run.
    if (existsSync(ledger)) {
      if (cfg.internalToken) await cli(["rollback", "--ledger", ledger]).catch((e: unknown) => left.push(`rollback: ${message(e)}`))
      else left.push(`rollback of ${ledger}: no INTERNAL_TOKEN`)
    }
    for (const a of state.accounts) {
      if (state.proof.users.find((u) => u.id === a.id)?.gone) continue
      try {
        const team = personalTeamIdFor(userIdFor(cfg.keys.project, a.id))
        const list = await nextRead(a, "cloud.machine.list")
        for (const m of (list?.machines ?? []) as { id: string; team?: string; status?: string }[]) {
          if (m.team !== team) continue
          const r = await nextOp(a, "cloud.machine.delete", { machine: m.id }, `migration-test-${cfg.label}-${state.proof.tag}-del-${m.id}`, team)
          if (r.status !== 200 || r.body?.ok !== true) left.push(`NEXT machine ${m.id} of ${a.role} (HTTP ${r.status} ${short(r.body?.error?.code)})`)
        }
      } catch (e) {
        left.push(`NEXT machines of ${a.role}: ${message(e)}`)
      }
    }
    // An account is the only way to sign in and delete its NEXT machines: keep every account until those are gone.
    if (left.length > 0) throw new Error(`left behind (no account or classic machine was deleted; run teardown again): ${left.join(", ")}`)
    const foreign = state.proof.users.filter((u) => !isTaggedEmail(u.email, cfg.label))
    if (foreign.length > 0) throw new Error(`the state file lists ${foreign.length} account(s) without this run's tag; refusing to delete anything`)
    try {
      await teardownState(state.proof, { http, ep, keys: cfg.keys, save })
    } catch (e) {
      left.push(message(e))
    }
    if (left.length > 0) throw new Error(`left behind: ${left.join(", ")}`)
    return `deleted ${state.proof.vms.length} classic machine(s) and ${state.proof.users.length} account(s); the test teams' NEXT machines are deleted`
  }

  return { checks, check, steps, teardown, makeAccount, account }
}

const config = (out: string, env: NodeJS.ProcessEnv, values: Record<string, string | boolean | undefined>): Config => {
  const need = (k: string) => {
    const v = env[k]?.trim()
    if (!v) throw new Error(`missing ${k}`)
    return v
  }
  const origin = (v: unknown, fallback: string | null) => (typeof v === "string" && v !== "" ? v.replace(/\/+$/, "") : fallback)
  const label = String(values["label"] ?? "")
  if (!/^[a-z0-9-]{2,24}$/.test(label)) throw new Error("--label is required: the tag of every account this run makes (migration-test-<label>)")
  return {
    out,
    label,
    keys: {
      project: need("NEXT_PUBLIC_STACK_PROJECT_ID"),
      clientKey: env["NEXT_PUBLIC_STACK_PUBLISHABLE_CLIENT_KEY"]?.trim() ?? "",
      serverKey: need("STACK_SECRET_SERVER_KEY"),
    },
    stackApi: (env["STACK_API_URL"]?.trim() || "https://api.stack-auth.com").replace(/\/+$/, ""),
    classic: origin(values["classic-url"], "https://cmux-staging.vercel.app")!,
    classicBilling: origin(values["classic-billing-url"], null),
    nextApi: origin(values["next-api"], "https://cloud-api-staging.cmux.dev")!,
    platform: origin(values["platform"], "https://cmux-platform-staging.debussy.workers.dev")!,
    internalToken: env["INTERNAL_TOKEN"]?.trim() || null,
    databaseUrl: env["DATABASE_URL"]?.trim() ?? "",
    hostAllow: env["CLASSIC_DB_HOST_ALLOW"]?.trim() ?? "",
  }
}

/** Whether `email` is one this tool made for `label`. */
export const isTaggedEmail = (email: string, label: string) => email.includes(`+migration-test-${label}-`)

/**
 * This proof makes accounts and machines, so it runs on staging only. An allowlist, not a blocklist: a host
 * passes only when it has a `staging` or `dev`/`development` label, or is a tailnet host (a private dev
 * stack). Anything else, a production host or an unknown one, is refused.
 */
export const refusedOrigin = (origins: (string | null)[]): string | null => {
  for (const o of origins) {
    if (o === null) continue
    let url: URL
    try {
      url = new URL(o)
    } catch {
      return `not a URL: ${o}`
    }
    const host = url.hostname.toLowerCase()
    // The label is looked for left of the top-level domain: `.dev` is a domain, not a staging label.
    const named = host.split(".").slice(0, -1).join(".")
    const staging = /(^|[.-])(staging|dev|development)([.-]|$)/.test(named) || host.endsWith(".ts.net")
    const production = /(^|[.-])prod(uction)?([.-]|$)/.test(host)
    if (url.protocol !== "https:" || !staging || production)
      return `${host} is not a staging host (no staging or dev label); this proof makes accounts and machines and runs on staging only`
  }
  return null
}

/** The sign-in service this proof may call: its public API host only (the project id is checked apart). */
export const SIGN_IN_API = "https://api.stack-auth.com"

const main = async (argv: string[], env: NodeJS.ProcessEnv): Promise<number> => {
  const [cmd, ...rest] = argv
  const { values } = parseArgs({
    args: rest,
    options: {
      out: { type: "string" },
      label: { type: "string" },
      "classic-url": { type: "string" },
      "classic-billing-url": { type: "string" },
      "next-api": { type: "string" },
      platform: { type: "string" },
      "keep": { type: "boolean" },
    },
  })
  const out = values.out ?? "classic-migration-account-proof"
  mkdirSync(out, { recursive: true })
  const cfg = config(out, env, values)
  const refused = refusedOrigin([cfg.classic, cfg.classicBilling, cfg.nextApi, cfg.platform])
  if (refused) throw new Error(refused)
  if (cfg.stackApi !== SIGN_IN_API) throw new Error("STACK_API_URL is not the sign-in service's API; refusing")
  if (!cfg.keys.project.startsWith("454ecd03")) throw new Error("the sign-in project is not the dev/staging one; this proof never runs against production sign-in")
  const statePath = join(out, "state.json")
  const paidPath = join(out, "paid.json")
  const hidden = [cfg.databaseUrl, cfg.internalToken ?? "", cfg.keys.serverKey, cfg.keys.clientKey]
  /** What a state file still lists as alive: a new run must not overwrite it, or those would be orphans. */
  const alive = (s: State) => [...s.proof.users.filter((u) => !u.gone).map((u) => `account ${u.email}`), ...s.proof.vms.filter((v) => !v.gone).map((v) => `classic machine ${v.id}`)]
  const fresh = (): State => ({ proof: { tag: randomBytes(4).toString("hex"), users: [], team: null, vms: [], ledgers: [] }, accounts: [], next_machines: [] })

  if (cmd === "prepare-paid") {
    if (!cfg.classicBilling) throw new Error("prepare-paid needs --classic-billing-url (a classic deployment with test-mode checkout)")
    const state = fresh()
    const r = run(cfg, state, () => {})
    const a = await r.makeAccount("paid", null)
    writeFileSync(paidPath, `${JSON.stringify(a, null, 2)}\n`)
    const headers = await classicSession(http, { stackApi: cfg.stackApi, classic: cfg.classicBilling }, cfg.keys, a.id)
    const c = await http("POST", `${cfg.classicBilling}/api/billing/checkout`, { plan: "pro" }, headers)
    const url = String(c.body?.url ?? "")
    if (c.status !== 200 || !/\/pay\/cs_test_/.test(url)) throw new Error(`checkout is not a test-mode session (HTTP ${c.status}); refusing to continue`)
    writeFileSync(join(out, "checkout-url.txt"), `${url}\n`, { mode: 0o600 })
    console.log(`made ${a.email}; its test-mode checkout link is in ${join(out, "checkout-url.txt")}. Pay it with a test card, then run: account-proof.ts run`)
    return 0
  }
  if (cmd === "teardown") {
    const state = existsSync(statePath) ? (JSON.parse(readFileSync(statePath, "utf8")) as State) : fresh()
    if (existsSync(paidPath) && !state.accounts.some((a) => a.role === "paid")) {
      const p = JSON.parse(readFileSync(paidPath, "utf8")) as Account
      if (!isTaggedEmail(String(p.email), cfg.label)) throw new Error("paid.json names an account without this run's tag; refusing to delete it")
      state.accounts.push(p)
      state.proof.users.push({ id: p.id, email: p.email, role: "member" })
    }
    const r = run(cfg, state, () => writeFileSync(statePath, `${JSON.stringify(state, null, 2)}\n`))
    console.log(redact(await r.teardown(), hidden))
    return 0
  }
  if (cmd !== "run") throw new Error("usage: account-proof.ts prepare-paid|run|teardown --label NAME [--out DIR] [--classic-billing-url ORIGIN] [--keep]")

  if (existsSync(statePath)) {
    const old = alive(JSON.parse(readFileSync(statePath, "utf8")) as State)
    if (old.length > 0) throw new Error(`${statePath} still lists ${old.length} thing(s) of an earlier run (${old.slice(0, 3).join(", ")}); run teardown --out ${out} first`)
  }
  const state = fresh()
  const save = () => writeFileSync(statePath, `${JSON.stringify(state, null, 2)}\n`)
  save()
  const r = run(cfg, state, save)
  try {
    await r.steps()
  } finally {
    if (values.keep) console.log(`--keep: nothing deleted; run teardown --out ${out} when done`)
    else await r.check("teardown", "Delete every account and machine this run made, and nothing else", r.teardown)
  }
  for (const c of r.checks) c.detail = redact(c.detail, hidden)
  const meta = { classic: cfg.classic, "classic with test checkout": cfg.classicBilling ?? "(none)", "NEXT API": cfg.nextApi, platform: cfg.platform, tag: `migration-test-${cfg.label}`, run: state.proof.tag }
  const v = verdict(r.checks)
  writeFileSync(join(out, "account-proof.json"), `${JSON.stringify({ ok: v.ok, verdict: v.line, meta, checks: r.checks }, null, 2)}\n`)
  const md = renderChecks(r.checks, meta)
  writeFileSync(join(out, "account-proof.md"), md)
  process.stdout.write(`\n${md}`)
  return v.ok ? 0 : r.checks.some((c) => c.result === "fail") ? 1 : 3
}

if (import.meta.main) {
  main(process.argv.slice(2), process.env).then(
    (code) => process.exit(code),
    (e: unknown) => {
      process.stderr.write(`account-proof: ${message(e)}\n`)
      process.exit(1)
    },
  )
}
