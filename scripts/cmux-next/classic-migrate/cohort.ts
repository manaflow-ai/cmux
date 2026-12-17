import { auditBilling } from "./entitlement.ts"
import { buildPlan, type Action } from "./plan.ts"
import { fixtureSource, type FixtureFile, type ReadOnlyQuery, type Subject } from "./source.ts"

// The cohort dry run: plan EVERY classic subject and print counts only. It answers "does the tool cover every
// real account shape" before one account is migrated. It reads classic inside the same READ ONLY transaction
// as `plan` (SELECT-only guard, host allowlist), writes nothing anywhere, and its report holds no id, no
// email, no name and no row: only counts, plan ids, statuses and reason classes.

type Table = keyof FixtureFile["tables"]

/**
 * One SELECT per table, columns the planner reads and nothing more. provider_metadata is cut down to the
 * one key the planner reads, so no provider detail leaves the database. Runs and transcripts are read as one
 * row per owner (presence), never per run.
 */
const BULK: ReadonlyArray<readonly [Table, string]> = [
  [
    "cloud_vms",
    `select id::text, user_id, owner_team_id, billing_team_id, provider::text, provider_vm_id, null as display_name,
       null as slug, image_id, image_version, status::text, destroyed_at,
       jsonb_build_object('cmuxResourceReservation', provider_metadata->'cmuxResourceReservation') as provider_metadata
     from cloud_vms order by id`,
  ],
  [
    "cloud_vm_snapshot_requests",
    `select vm_id::text, idempotency_key, status, provider_snapshot_id, null as snapshot_name
     from cloud_vm_snapshot_requests order by vm_id, idempotency_key`,
  ],
  [
    "cloud_vm_publications",
    `select id::text, owner_user_id, vm_id::text, domain_id::text, '' as hostname, access_mode, state
     from cloud_vm_publications order by id`,
  ],
  ["cloud_vm_domains", `select id::text, owner_user_id, '' as hostname, kind from cloud_vm_domains order by id`],
  [
    "cloud_vm_tunnels",
    `select id::text, user_id, '' as provider_tunnel_id, null as device_name, tunnel_purpose::text, revoked_at
     from cloud_vm_tunnels where revoked_at is null order by id`,
  ],
  ["stripe_customers", `select id, stack_user_id, stack_team_id, null as email from stripe_customers order by id`],
  [
    "stripe_subscriptions",
    `select id, customer_id, stack_user_id, stack_team_id, status, plan, scope, seats from stripe_subscriptions order by id`,
  ],
  [
    "coderouter_api_keys",
    `select id::text, team_id, stack_user_id, '' as key_prefix, '' as label, revoked_at from coderouter_api_keys
     where revoked_at is null order by id`,
  ],
  [
    "coderouter_route_tokens",
    `select id::text, team_id, stack_user_id, '' as label, vm_id, expires_at, revoked_at from coderouter_route_tokens
     where revoked_at is null order by id`,
  ],
  [
    "apple_subscriptions",
    `select original_transaction_id, user_id, product_id, plan_id, status, expires_at from apple_subscriptions
     order by original_transaction_id`,
  ],
  [
    "admin_plan_grants",
    `select g.id::text, '' as email, g.plan, g.applied_user_id, g.applied_at, g.revoked_at from admin_plan_grants g
     where g.applied_user_id is not null order by g.id`,
  ],
]

const uniq = (xs: Iterable<string | null | undefined>) =>
  [...new Set([...xs].filter((x): x is string => typeof x === "string" && x !== ""))].sort()

/**
 * Every classic row with Cloud or billing state, as one in-memory fixture, then the sign-in mirror rows of
 * only the users and teams those rows name. A grant not applied yet has no user and is counted apart.
 */
export const readCohort = async (q: ReadOnlyQuery): Promise<{ fixture: FixtureFile; open_grants: number }> => {
  const tables: Record<string, unknown[]> = {}
  for (const [name, sql] of BULK) tables[name] = await q(sql)
  const t = tables as unknown as Required<FixtureFile["tables"]>
  const users = uniq([
    ...t.cloud_vms.map((r) => r.user_id),
    ...t.stripe_customers.map((r) => r.stack_user_id),
    ...t.apple_subscriptions.map((r) => r.user_id),
    ...t.admin_plan_grants.map((r) => r.applied_user_id),
    ...t.coderouter_api_keys.map((r) => r.stack_user_id),
  ])
  const teams = uniq([
    ...t.cloud_vms.map((r) => r.owner_team_id),
    ...t.stripe_customers.map((r) => r.stack_team_id),
  ])
  // Memberships first: a team subject's plan carries every member, with state of their own or not.
  t.hexclave_team_memberships = (await q(
    `select team_id, user_id from hexclave_team_memberships
     where team_id = any($1::text[]) or user_id = any($2::text[]) order by team_id, user_id`,
    [teams, users],
  )) as never
  const people = uniq([...users, ...t.hexclave_team_memberships.map((m) => m.user_id)])
  t.hexclave_users = (await q(
    `select id, null as primary_email, null as display_name,
       jsonb_build_object('cmuxPlan', client_read_only_metadata->'cmuxPlan', 'cmuxVmPlan',
         client_read_only_metadata->'cmuxVmPlan', 'cmuxNextPlan', client_read_only_metadata->'cmuxNextPlan')
         as client_read_only_metadata
     from hexclave_users where id = any($1::text[]) order by id`,
    [people],
  )) as never
  const allTeams = uniq([...teams, ...t.hexclave_team_memberships.map((m) => m.team_id)])
  t.hexclave_teams = (await q(
    `select id, '' as display_name,
       jsonb_build_object('cmuxPlan', client_read_only_metadata->'cmuxPlan', 'cmuxVmPlan',
         client_read_only_metadata->'cmuxVmPlan', 'cmuxNextPlan', client_read_only_metadata->'cmuxNextPlan')
         as client_read_only_metadata,
       raw->'server_metadata' as server_metadata, raw->'client_metadata' as client_metadata
     from hexclave_teams where id = any($1::text[]) order by id`,
    [allTeams],
  )) as never
  // jsonb_build_object keeps a missing key as JSON null; the planner reads null as "not set".
  t.runs = (await q(
    `select min(id::text) as id, user_id, owner_team_id from runs
     where user_id = any($1::text[]) or owner_team_id = any($2::text[]) group by user_id, owner_team_id`,
    [users, teams],
  )) as never
  t.vault_sessions = (await q(
    `select min(id::text) as id, user_id from vault_sessions where user_id = any($1::text[]) group by user_id`,
    [users],
  )) as never
  const open = await q(`select count(*)::int as n from admin_plan_grants where applied_user_id is null and revoked_at is null`)
  return { fixture: { tables: t }, open_grants: Number(open[0]?.["n"] ?? 0) }
}

/** The subjects of a cohort: every user with state, and every team that owns a VM or a billing customer. */
export const cohortSubjects = (fixture: FixtureFile): Subject[] => {
  const t = fixture.tables
  const users = uniq([
    ...(t.cloud_vms ?? []).map((r) => r.user_id),
    ...(t.stripe_customers ?? []).filter((r) => r.stack_team_id === null).map((r) => r.stack_user_id),
    ...(t.apple_subscriptions ?? []).map((r) => r.user_id),
    ...(t.admin_plan_grants ?? []).map((r) => r.applied_user_id),
    ...(t.coderouter_api_keys ?? []).map((r) => r.stack_user_id),
  ])
  const userSet = new Set(users)
  const teams = uniq([
    ...(t.cloud_vms ?? []).map((r) => r.owner_team_id),
    ...(t.stripe_customers ?? []).map((r) => r.stack_team_id),
  ]).filter((id) => !userSet.has(id))
  return [...users.map((id) => ({ kind: "user" as const, id })), ...teams.map((id) => ({ kind: "team" as const, id }))]
}

/**
 * The rows one subject's plan can read, cut out of the cohort through indexes (a cohort is planned in one
 * pass, not one scan of every table per subject). The cut is a superset; fixtureSource then filters it
 * exactly as `plan` filters a database read, so a cohort plan and a single plan of one subject are equal,
 * with two known gaps of the counts-only read: no email is read, so a grant not applied yet is not in any
 * subject's plan (the report counts those apart), and runs are read as presence, so a `runs` entry says 1.
 */
export const slicer = (fixture: FixtureFile) => {
  const t = fixture.tables
  const index = <T>(rows: T[] | undefined, keys: (r: T) => (string | null | undefined)[]) => {
    const m = new Map<string, T[]>()
    for (const r of rows ?? [])
      for (const k of new Set(keys(r))) if (typeof k === "string" && k !== "") (m.get(k) ?? m.set(k, []).get(k)!).push(r)
    return (ids: Iterable<string>) => {
      const out = new Set<T>()
      for (const id of ids) for (const r of m.get(id) ?? []) out.add(r)
      return [...out]
    }
  }
  const users = index(t.hexclave_users, (r) => [r.id])
  const teams = index(t.hexclave_teams, (r) => [r.id])
  const members = index(t.hexclave_team_memberships, (r) => [r.team_id, r.user_id])
  const vms = index(t.cloud_vms, (r) => [r.user_id, r.owner_team_id])
  const snaps = index(t.cloud_vm_snapshot_requests, (r) => [r.vm_id])
  const pubs = index(t.cloud_vm_publications, (r) => [r.vm_id, r.owner_user_id])
  const domains = index(t.cloud_vm_domains, (r) => [r.id, r.owner_user_id])
  const tunnels = index(t.cloud_vm_tunnels, (r) => [r.user_id])
  const customers = index(t.stripe_customers, (r) => [r.stack_user_id, r.stack_team_id])
  const subs = index(t.stripe_subscriptions, (r) => [r.customer_id, r.stack_team_id])
  const keys = index(t.coderouter_api_keys, (r) => [r.team_id])
  const tokens = index(t.coderouter_route_tokens, (r) => [r.team_id])
  const apple = index(t.apple_subscriptions, (r) => [r.user_id])
  const grants = index(t.admin_plan_grants, (r) => [r.applied_user_id])
  const runs = index(t.runs, (r) => [r.user_id, r.owner_team_id])
  const vault = index(t.vault_sessions, (r) => [r.user_id])
  return (id: string): FixtureFile => {
    const myVms = vms([id])
    const scope = uniq([id, ...myVms.map((v) => v.owner_team_id)])
    const myMembers = members(scope)
    const vmIds = myVms.map((v) => v.id)
    const myPubs = pubs([id, ...vmIds])
    const myCustomers = customers(scope)
    return {
      tables: {
        hexclave_users: users([id, ...myMembers.map((m) => m.user_id)]),
        hexclave_teams: teams([...scope, ...myMembers.map((m) => m.team_id)]),
        hexclave_team_memberships: myMembers,
        cloud_vms: myVms,
        cloud_vm_snapshot_requests: snaps(vmIds),
        cloud_vm_publications: myPubs,
        cloud_vm_domains: domains([id, ...myPubs.flatMap((p) => (p.domain_id ? [p.domain_id] : []))]),
        cloud_vm_tunnels: tunnels([id]),
        stripe_customers: myCustomers,
        stripe_subscriptions: subs([...scope, ...myCustomers.map((c) => c.id)]),
        coderouter_api_keys: keys([id]),
        coderouter_route_tokens: tokens([id]),
        apple_subscriptions: apple([id]),
        admin_plan_grants: grants([id]),
        runs: runs([id]),
        vault_sessions: vault([id]),
      },
    }
  }
}

/** A value safe to print as a count key: short enum-like tokens only; anything else is "(other)". */
const token = (v: unknown) => (typeof v === "string" && /^[a-z0-9_.:-]{1,40}$/i.test(v) ? v : v === null ? "none" : "(other)")

/**
 * A reason with every id, number and quoted name removed, so equal rules count together and no id is printed.
 */
export const reasonClass = (reason: string) =>
  reason
    .replace(/\([^)]*\)/g, "(…)")
    .replace(/\b[0-9a-f]{8}-[0-9a-f-]{27,}\b/gi, "<id>")
    .replace(/(\b|--)(user|team|VM) (?=[^\s;,']*\d)[^\s;,']+/g, "$1$2 <id>")
    .replace(/\b[a-z]+_[A-Za-z0-9]{8,}\b/g, "<id>")
    .replace(/\d+/g, "N")
    .slice(0, 160)

const KNOWN_VM_STATUS = new Set(["running", "paused", "provisioning", "failed", "destroyed"])

export interface CohortReport {
  version: 1
  source: string
  subjects: { user: number; team: number }
  /** Subjects by what their migration needs. One subject counts once, in the first row that fits. */
  readiness: Record<"blocked" | "needs_decision" | "copy" | "nothing_to_copy", number>
  entries: Record<string, number>
  reasons: Record<string, number>
  vms: { total: number; to_copy: number; by_status: Record<string, number>; by_provider: Record<string, number>; copy_size: Record<string, number> }
  billing: {
    expected_next_plan: Record<string, number>
    expected_next_plan_grant_only: Record<string, number>
    paid_source: Record<string, number>
    findings: Record<string, number>
    live_subscriptions: number
    live_app_store_subscriptions: number
    open_grants: number
  }
  /** Values the tool has no rule for. Empty means every row of the cohort is a shape the planner knows. */
  unhandled: Record<string, number>
  plan_errors: Record<string, number>
}

const bump = (m: Record<string, number>, k: string, n = 1) => {
  m[k] = (m[k] ?? 0) + n
}
const sorted = (m: Record<string, number>) => Object.fromEntries(Object.entries(m).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))

/** Plans every subject of `fixture` and counts. Pure; a subject that fails to plan is counted, never fatal. */
export const buildCohortReport = async (
  fixture: FixtureFile,
  stackProjectId: string,
  source: string,
  openGrants = 0,
): Promise<CohortReport> => {
  const slice = slicer(fixture)
  const subjects = cohortSubjects(fixture)
  const r: CohortReport = {
    version: 1,
    source,
    subjects: { user: 0, team: 0 },
    readiness: { blocked: 0, needs_decision: 0, copy: 0, nothing_to_copy: 0 },
    entries: {},
    reasons: {},
    vms: { total: 0, to_copy: 0, by_status: {}, by_provider: {}, copy_size: {} },
    billing: {
      expected_next_plan: {},
      expected_next_plan_grant_only: {},
      paid_source: {},
      findings: {},
      live_subscriptions: 0,
      live_app_store_subscriptions: 0,
      open_grants: openGrants,
    },
    unhandled: {},
    plan_errors: {},
  }
  for (const vm of fixture.tables.cloud_vms ?? []) {
    r.vms.total++
    bump(r.vms.by_status, token(vm.status))
    bump(r.vms.by_provider, token(vm.provider))
    if (!KNOWN_VM_STATUS.has(vm.status)) bump(r.unhandled, `vm_status:${token(vm.status)}`)
  }
  for (const subject of subjects) {
    r.subjects[subject.kind]++
    try {
      const rows = await fixtureSource(slice(subject.id), source).read(subject)
      const plan = buildPlan(rows, stackProjectId, source)
      const audit = auditBilling(rows)
      const counts: Record<Action, number> = plan.counts
      for (const e of plan.entries) {
        bump(r.entries, `${e.kind}:${e.action}`)
        if ((e.action === "not-migrated" || e.action === "needs-decision") && e.reason)
          bump(r.reasons, `${e.kind}:${e.action}: ${reasonClass(e.reason)}`)
        if (e.copy) {
          r.vms.to_copy++
          const s = e.copy.size
          bump(r.vms.copy_size, s.cpu === undefined ? "platform default" : `${s.cpu}cpu/${s.memory_mb ?? "?"}MB/${s.disk_mb ?? "?"}MB`)
        }
      }
      const unknown = audit.mirror_source === "unknown"
      const paying = audit.live_subscriptions + audit.live_app_store_subscriptions > 0
      // "unknown": classic's database has no copy of the sign-in record. Split by paying or not: the first needs a
      // read of the sign-in service before its migration, the second has nothing to carry.
      const bucket = (v: string | null) => (unknown ? (paying ? "unknown (not in mirror; paying)" : "unknown (not in mirror; not paying)") : (v ?? "none"))
      bump(r.billing.expected_next_plan, bucket(audit.expected_next_plan))
      bump(r.billing.expected_next_plan_grant_only, bucket(audit.expected_next_plan_grant_only))
      bump(r.billing.paid_source, audit.paid_source)
      r.billing.live_subscriptions += audit.live_subscriptions
      r.billing.live_app_store_subscriptions += audit.live_app_store_subscriptions
      for (const f of audit.findings) {
        bump(r.billing.findings, `${f.level}:${f.code}`)
        if (f.code.startsWith("unknown_")) bump(r.unhandled, f.code)
      }
      const blocked = audit.findings.some((f) => f.level === "blocker")
      bump(
        r.readiness,
        blocked ? "blocked" : counts["needs-decision"] > 0 ? "needs_decision" : counts.copy > 0 ? "copy" : "nothing_to_copy",
      )
    } catch (e) {
      bump(r.plan_errors, e instanceof Error ? e.constructor.name : "error")
    }
  }
  for (const k of ["entries", "reasons", "unhandled", "plan_errors"] as const) r[k] = sorted(r[k])
  for (const k of ["by_status", "by_provider", "copy_size"] as const) r.vms[k] = sorted(r.vms[k])
  for (const k of ["expected_next_plan", "expected_next_plan_grant_only", "paid_source", "findings"] as const)
    r.billing[k] = sorted(r.billing[k])
  return r
}

/** True when the planner has a rule for every row: no unknown value and no subject that failed to plan. */
export const cohortCovered = (r: CohortReport) =>
  Object.keys(r.unhandled).length === 0 && Object.keys(r.plan_errors).length === 0

export const renderCohortText = (r: CohortReport): string => {
  const block = (title: string, m: Record<string, number>) => [
    `${title}:`,
    ...(Object.keys(m).length === 0 ? ["  (none)"] : Object.entries(m).map(([k, n]) => `  ${String(n).padStart(7)}  ${k}`)),
  ]
  return `${[
    `cohort dry run (counts only; nothing was written): ${r.source}`,
    `subjects: ${r.subjects.user} users, ${r.subjects.team} teams`,
    ...block("readiness (one subject counts once)", r.readiness),
    `VMs: ${r.vms.total} rows, ${r.vms.to_copy} to copy`,
    ...block("VM status", r.vms.by_status),
    ...block("VM provider", r.vms.by_provider),
    ...block("size of the VMs to copy", r.vms.copy_size),
    ...block("plan entries (kind:action)", r.entries),
    ...block("why not migrated / needs decision", r.reasons),
    ...block("NEXT plan expected (billing plans count)", r.billing.expected_next_plan),
    ...block("NEXT plan expected (operator grants only)", r.billing.expected_next_plan_grant_only),
    ...block("paid source", r.billing.paid_source),
    ...block("billing findings (level:code)", r.billing.findings),
    `live subscriptions: ${r.billing.live_subscriptions}; App Store: ${r.billing.live_app_store_subscriptions}; grants not applied: ${r.billing.open_grants}`,
    ...block("UNHANDLED values (must be empty)", r.unhandled),
    ...block("subjects that failed to plan (must be empty)", r.plan_errors),
    cohortCovered(r) ? "covered: every row is a shape the planner has a rule for" : "NOT COVERED: see the two lists above",
  ].join("\n")}\n`
}
