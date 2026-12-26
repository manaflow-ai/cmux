// census: every classic account at once, counts and shapes only. It answers "does the migration cover every real
// case?" before a single account moves: each live classic VM is classified by the planner's own ownership rule
// (plan.ts classifyVm), sized by its own size rule (plan.ts vmSize), and checked against NEXT's admission
// (admission.ts), and every classic object the migration leaves behind is counted by kind.
//
// Read only, like `plan`: one READ ONLY transaction (source.ts withReadOnlyTransaction), SELECT statements only, a
// statement timeout, and fixed statements with no parameters. Its output holds counts and short salted hashes only:
// no email, name, Stack id or provider id leaves this function unless `revealIds` is set (staging test accounts).

import { createHash, randomBytes } from "node:crypto"
import { admit, emailDomain, nextPlanFor, type Admission } from "./admission.ts"
import { classifyVm, vmSize } from "./plan.ts"
import type { ClassicTeam, ClassicVm, OwnerTeamFacts, ReadOnlyQuery } from "./source.ts"

type Json = string | number | boolean | null | Json[] | { [k: string]: Json }
type Meta = { [k: string]: Json } | null

/** One classic VM row as the census reads it (live or not), joined with its creator and owner team facts. */
export interface CensusVmRow {
  vm: ClassicVm
  creator_in_mirror: boolean
  creator_meta: Meta
  creator_email_domain: string | null
  owner_team: OwnerTeamFacts | null
}

export type VmBucket =
  | "copy:admitted"
  | "copy:refused:cloud.plan.required"
  | "copy:refused:cloud.size.locked"
  | "needs-decision"
  | "not-migrated:destroyed"
  | "not-migrated:failed"
  | "not-migrated:provisioning"
  | "not-migrated:no-upstream"
  | "not-migrated:other-provider"

export interface VmVerdict {
  bucket: VmBucket
  owner: "personal" | "shared" | "needs-decision"
  /** The planner's ownership rule, with ids removed (a shape, not an account). */
  owner_rule: string
  plan: string
  size: string
  admission?: Admission
}

/** The planner's lifecycle rule (plan.ts buildPlan), as a bucket. */
const lifeBucket = (vm: ClassicVm): VmBucket | null =>
  vm.status === "destroyed" || vm.destroyed_at !== null
    ? "not-migrated:destroyed"
    : vm.status === "failed"
      ? "not-migrated:failed"
      : vm.status === "provisioning"
        ? "not-migrated:provisioning"
        : vm.provider !== "freestyle"
          ? "not-migrated:other-provider"
          : vm.provider_vm_id === null
            ? "not-migrated:no-upstream"
            : null

/** A rule text without the ids in it, so rules group into shapes. */
export const ruleShape = (reason: string) =>
  reason
    .replace(/\b(team|user|sub)_[A-Za-z0-9]+/g, "<$1>")
    .replace(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi, "<id>")
    .replace(/\([^)]*sub[^)]*\)/g, "(<subs>)")
    .replace(/\b\d+ members\b/, "2+ members")

const sizeLabel = (s: ReturnType<typeof vmSize>) =>
  `${s.cpu ?? "default"}cpu/${s.memory_mb ?? "default"}MiB/${s.disk_mb ?? "default"}MiB-disk`

/** Classifies one VM exactly as `plan` then the platform's admission would. Pure. */
export const verdictOf = (row: CensusVmRow): VmVerdict => {
  const facts = new Map<string, OwnerTeamFacts>(row.owner_team ? [[row.owner_team.id, row.owner_team]] : [])
  const own = classifyVm(row.vm, facts)
  const size = vmSize(row.vm)
  // A personal copy is admitted under the creator's own record; a shared one under the Stack team's record.
  const meta = own.owner === "shared" ? (row.owner_team?.team?.client_read_only_metadata ?? null) : row.creator_meta
  const plan = nextPlanFor(meta, row.creator_email_domain)
  const base = {
    owner: own.owner,
    owner_rule: ruleShape(own.reason),
    plan: plan.kind === "plan" ? plan.key : "none",
    size: sizeLabel(size),
  }
  const life = lifeBucket(row.vm)
  if (life) return { ...base, bucket: life }
  if (own.owner === "needs-decision") return { ...base, bucket: "needs-decision" }
  const admission = admit(plan, size)
  return {
    ...base,
    admission,
    bucket: admission.ok ? "copy:admitted" : admission.code === "cloud.plan.required" ? "copy:refused:cloud.plan.required" : "copy:refused:cloud.size.locked",
  }
}

export interface CensusTotals {
  [k: string]: number
}

export interface Census {
  version: 1
  source: string
  /** Shapes only. Ids appear only as salted 10-hex hashes, and only for actionable buckets. */
  vms: {
    total: number
    by_bucket: Record<string, number>
    by_owner_rule: Record<string, number>
    /** Live VMs only (not destroyed/failed): plan x size, the admission matrix. */
    live_by_plan_and_size: Record<string, number>
    /** Accounts (copy owners) by how many live VMs they would get copies of. */
    accounts_by_live_vm_count: Record<string, number>
    /** Salted hashes of VMs in each refused or needs-decision bucket (operator re-finds them with the same salt). */
    actionable: Record<string, string[]>
  }
  left_on_classic: CensusTotals
  billing: {
    subscriptions_by_plan_status_scope: Record<string, number>
    /** Users with an active classic plan and an active NEXT plan at once (expected, allowed: two families). */
    users_with_both_families_active: number
    /** Users with 2+ active subscriptions of one family: already double billed on classic, before any migration. */
    users_double_billed_same_family: number
    /** Users whose metadata says paid (cmuxPlan) with no active subscription row and no App Store row: comps/grants. */
    users_paid_metadata_without_subscription: number
  }
  accounts: { users: number; teams: number; users_with_any_vm: number }
  salt_hint: string
}

const hashWith = (salt: string) => (id: string) => createHash("sha256").update(`${salt}:${id}`).digest("hex").slice(0, 10)

const bump = (m: Record<string, number>, k: string, n = 1) => {
  m[k] = (m[k] ?? 0) + n
}

const sorted = (m: Record<string, number>) =>
  Object.fromEntries(Object.entries(m).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))

const CLASSIC_PLANS = new Set(["go", "pro", "max", "founders"])
const NEXT_PLANS = new Set(["next_plus", "next_pro", "next_max"])
const ACTIVE = new Set(["active", "trialing", "past_due"])

export interface CensusInput {
  vms: CensusVmRow[]
  left_on_classic: CensusTotals
  subscriptions: { user: string; plan: string; status: string; scope: string }[]
  paid_metadata_users: { user: string; has_apple: boolean }[]
  users: number
  teams: number
}

/** Aggregates rows into the census. Pure; `salt` decides the hashes (random per run unless given). */
export const buildCensus = (input: CensusInput, source: string, opts: { salt?: string; revealIds?: boolean } = {}): Census => {
  const salt = opts.salt ?? randomBytes(8).toString("hex")
  const hash = opts.revealIds ? (id: string) => id : hashWith(salt)
  const by_bucket: Record<string, number> = {}
  const by_owner_rule: Record<string, number> = {}
  const live_by_plan_and_size: Record<string, number> = {}
  const perAccount = new Map<string, number>()
  const actionable: Record<string, string[]> = {}
  for (const row of input.vms) {
    const v = verdictOf(row)
    bump(by_bucket, v.bucket)
    if (!v.bucket.startsWith("not-migrated")) {
      bump(by_owner_rule, `${v.owner}: ${v.owner_rule}`)
      bump(live_by_plan_and_size, `${v.plan} @ ${v.size}`)
      const account = v.owner === "shared" ? `team:${row.vm.owner_team_id}` : `user:${row.vm.user_id}`
      perAccount.set(account, (perAccount.get(account) ?? 0) + 1)
    }
    if (v.bucket.startsWith("copy:refused") || v.bucket === "needs-decision") {
      const why = v.admission && !v.admission.ok ? ` (${v.plan}: ${v.admission.why})` : v.bucket === "needs-decision" ? ` (${v.owner_rule})` : ""
      ;(actionable[v.bucket] ??= []).push(`${hash(row.vm.id)}${why}`)
    }
  }
  const accounts_by_live_vm_count: Record<string, number> = {}
  for (const n of perAccount.values()) bump(accounts_by_live_vm_count, n >= 10 ? "10+" : String(n))

  const subscriptions_by_plan_status_scope: Record<string, number> = {}
  const activeFamilies = new Map<string, { classic: number; next: number }>()
  for (const s of input.subscriptions) {
    bump(subscriptions_by_plan_status_scope, `${s.plan} ${s.status} ${s.scope}`)
    if (!ACTIVE.has(s.status) || s.scope !== "user") continue
    const f = activeFamilies.get(s.user) ?? { classic: 0, next: 0 }
    if (CLASSIC_PLANS.has(s.plan)) f.classic++
    if (NEXT_PLANS.has(s.plan)) f.next++
    activeFamilies.set(s.user, f)
  }
  let both = 0
  let doubled = 0
  for (const f of activeFamilies.values()) {
    if (f.classic > 0 && f.next > 0) both++
    if (f.classic > 1 || f.next > 1) doubled++
  }
  const paidWithout = input.paid_metadata_users.filter((u) => !activeFamilies.has(u.user) && !u.has_apple).length
  for (const k of Object.keys(actionable)) actionable[k]!.sort()
  return {
    version: 1,
    source,
    vms: {
      total: input.vms.length,
      by_bucket: sorted(by_bucket),
      by_owner_rule: sorted(by_owner_rule),
      live_by_plan_and_size: sorted(live_by_plan_and_size),
      accounts_by_live_vm_count: sorted(accounts_by_live_vm_count),
      actionable,
    },
    left_on_classic: sorted(input.left_on_classic),
    billing: {
      subscriptions_by_plan_status_scope: sorted(subscriptions_by_plan_status_scope),
      users_with_both_families_active: both,
      users_double_billed_same_family: doubled,
      users_paid_metadata_without_subscription: paidWithout,
    },
    accounts: { users: input.users, teams: input.teams, users_with_any_vm: new Set(input.vms.map((r) => r.vm.user_id)).size },
    salt_hint: opts.revealIds ? "ids revealed (--reveal-ids)" : `sha256("<salt>:<classic vm id>")[:10], salt printed to stderr only`,
  }
}

// ---------------------------------------------------------------------------------------------------------------
// The reads. Fixed statements, no parameters; every one passes source.ts assertSelectOnly.

const VM_SQL = `select v.id::text as id, v.user_id, v.owner_team_id, v.billing_team_id, v.provider::text as provider,
  v.provider_vm_id, v.display_name, v.slug, v.image_id, v.image_version, v.status::text as status, v.destroyed_at,
  jsonb_build_object('cmuxResourceReservation', v.provider_metadata->'cmuxResourceReservation') as provider_metadata,
  (u.id is not null) as creator_in_mirror, u.client_read_only_metadata as creator_meta,
  split_part(lower(coalesce(u.primary_email, '')), '@', 2) as creator_email_domain,
  (t.id is not null) as team_in_mirror, t.display_name as team_display_name,
  t.client_read_only_metadata as team_cro, t.raw->'server_metadata' as team_sm, t.raw->'client_metadata' as team_cm,
  coalesce((select array_agg(m.user_id order by m.user_id) from hexclave_team_memberships m where m.team_id = v.owner_team_id), '{}') as members,
  coalesce((select array_agg(s.id order by s.id) from stripe_subscriptions s where s.stack_team_id = v.owner_team_id), '{}') as team_subs
from cloud_vms v
left join hexclave_users u on u.id = v.user_id
left join hexclave_teams t on t.id = v.owner_team_id and v.owner_team_id <> v.user_id
order by v.id`

/** Objects the migration leaves on classic (plan.ts REASONS), counted the way the planner lists them. */
const LEFT_SQL: ReadonlyArray<readonly [string, string]> = [
  ["classic_snapshot_requests", `select count(*)::int as n from cloud_vm_snapshot_requests`],
  ["publications_live", `select count(*)::int as n from cloud_vm_publications where state::text not in ('deleted', 'revoked', 'removed')`],
  ["domains", `select count(*)::int as n from cloud_vm_domains`],
  ["tunnels_unrevoked", `select count(*)::int as n from cloud_vm_tunnels where revoked_at is null`],
  ["coderouter_api_keys_unrevoked", `select count(*)::int as n from coderouter_api_keys where revoked_at is null`],
  ["coderouter_route_tokens_live", `select count(*)::int as n from coderouter_route_tokens where revoked_at is null and expires_at > now()`],
  ["apple_subscriptions", `select count(*)::int as n from apple_subscriptions`],
  ["admin_plan_grants_open", `select count(*)::int as n from admin_plan_grants where revoked_at is null and applied_at is null`],
  ["runs", `select count(*)::int as n from runs`],
  ["vault_sessions", `select count(*)::int as n from vault_sessions`],
]

const SUBS_SQL = `select coalesce(stack_user_id, '') as "user", plan, status, scope from stripe_subscriptions`
const PAID_META_SQL = `select u.id as "user", exists(select 1 from apple_subscriptions a where a.user_id = u.id) as has_apple
  from hexclave_users u where coalesce(u.client_read_only_metadata->>'cmuxPlan', '') in ('go', 'pro', 'max', 'founders', 'team')`

const meta = (v: unknown): Meta => (v !== null && typeof v === "object" && !Array.isArray(v) ? (v as Meta) : null)

/** Runs `fn` in its own READ ONLY transaction (source.ts withReadOnlyTransaction over a fresh connection). */
export type ReadOnlyRun = <T>(fn: (q: ReadOnlyQuery) => Promise<T>) => Promise<T>

/**
 * A count that may name a table this deployment does not have. Each runs in its own transaction, because a failed
 * statement aborts the transaction it is in: the error is that count's answer, and the other reads are unaffected.
 */
const countOrMissing = async (run: ReadOnlyRun, sql: string): Promise<number | string> => {
  try {
    return await run(async (q) => Number((await q(sql))[0]?.["n"] ?? 0))
  } catch (e) {
    return `unreadable: ${(e instanceof Error ? e.message : String(e)).slice(0, 80)}`
  }
}

export const readCensusInput = async (run: ReadOnlyRun): Promise<{ input: CensusInput; unreadable: Record<string, string> }> => {
  const core = await run(async (q) => ({
    vmRows: await q(VM_SQL),
    subRows: await q(SUBS_SQL),
    paidRows: await q(PAID_META_SQL),
    users: Number((await q(`select count(*)::int as n from hexclave_users`))[0]?.["n"] ?? 0),
    teams: Number((await q(`select count(*)::int as n from hexclave_teams`))[0]?.["n"] ?? 0),
  }))
  const vms = core.vmRows.map((r): CensusVmRow => {
    const ownerTeamId = r["owner_team_id"] as string | null
    const isTeam = ownerTeamId !== null && ownerTeamId !== "" && ownerTeamId !== r["user_id"]
    const team: ClassicTeam | null = r["team_in_mirror"]
      ? {
          id: ownerTeamId!,
          display_name: String(r["team_display_name"] ?? ""),
          client_read_only_metadata: meta(r["team_cro"]),
          server_metadata: meta(r["team_sm"]),
          client_metadata: meta(r["team_cm"]),
        }
      : null
    return {
      vm: {
        id: String(r["id"]),
        user_id: String(r["user_id"]),
        owner_team_id: ownerTeamId,
        billing_team_id: (r["billing_team_id"] as string | null) ?? null,
        provider: String(r["provider"]),
        provider_vm_id: (r["provider_vm_id"] as string | null) ?? null,
        display_name: null,
        slug: null,
        image_id: String(r["image_id"] ?? ""),
        image_version: (r["image_version"] as string | null) ?? null,
        status: String(r["status"]),
        destroyed_at: (r["destroyed_at"] as string | null) ?? null,
        provider_metadata: meta(r["provider_metadata"]),
      },
      creator_in_mirror: Boolean(r["creator_in_mirror"]),
      creator_meta: meta(r["creator_meta"]),
      creator_email_domain: emailDomain(`x@${String(r["creator_email_domain"] ?? "")}`),
      owner_team: isTeam
        ? {
            id: ownerTeamId!,
            team,
            member_ids: (r["members"] as string[] | null) ?? [],
            team_subscription_ids: (r["team_subs"] as string[] | null) ?? [],
          }
        : null,
    }
  })
  const left: CensusTotals = {}
  const unreadable: Record<string, string> = {}
  for (const [k, sql] of LEFT_SQL) {
    const n = await countOrMissing(run, sql)
    if (typeof n === "number") left[k] = n
    else unreadable[k] = n
  }
  const subscriptions = core.subRows.map((r) => ({
    user: String(r["user"]),
    plan: String(r["plan"]),
    status: String(r["status"]),
    scope: String(r["scope"]),
  }))
  const paid_metadata_users = core.paidRows.map((r) => ({ user: String(r["user"]), has_apple: Boolean(r["has_apple"]) }))
  return { input: { vms, left_on_classic: left, subscriptions, paid_metadata_users, users: core.users, teams: core.teams }, unreadable }
}

export const renderCensusMarkdown = (c: Census, unreadable: Record<string, string> = {}): string => {
  const table = (title: string, m: Record<string, number>) =>
    [`### ${title}`, "", "| key | count |", "| --- | ---: |", ...Object.entries(m).map(([k, n]) => `| ${k.replaceAll("|", "\\|")} | ${n} |`), ""].join("\n")
  const live = Object.entries(c.vms.by_bucket)
    .filter(([k]) => !k.startsWith("not-migrated"))
    .reduce((a, [, n]) => a + n, 0)
  const admitted = c.vms.by_bucket["copy:admitted"] ?? 0
  return [
    `# Classic → NEXT census (${c.source})`,
    "",
    `Accounts: ${c.accounts.users} users, ${c.accounts.teams} teams, ${c.accounts.users_with_any_vm} users with any VM row.`,
    `VM rows: ${c.vms.total}; live (would be planned): ${live}; admitted by NEXT as is: ${admitted}.`,
    "",
    table("VMs by bucket", c.vms.by_bucket),
    table("Live VMs by ownership rule", c.vms.by_owner_rule),
    table("Live VMs by NEXT plan @ size", c.vms.live_by_plan_and_size),
    table("Copy owners by live VM count", c.vms.accounts_by_live_vm_count),
    table("Left on classic", c.left_on_classic),
    ...(Object.keys(unreadable).length ? [table("Unreadable counts (table missing on this database)", Object.fromEntries(Object.keys(unreadable).map((k) => [k, 0])))] : []),
    table("Subscriptions by plan, status, scope", c.billing.subscriptions_by_plan_status_scope),
    "### Billing checks",
    "",
    `- users with an active classic and an active NEXT plan: ${c.billing.users_with_both_families_active}`,
    `- users with 2+ active subscriptions of one family (already double billed): ${c.billing.users_double_billed_same_family}`,
    `- users with paid metadata and no subscription or App Store row (comps/grants): ${c.billing.users_paid_metadata_without_subscription}`,
    "",
    "### Actionable (hashed)",
    "",
    ...Object.entries(c.vms.actionable).flatMap(([k, ids]) => [`- ${k}: ${ids.length}`, ...ids.slice(0, 50).map((i) => `  - ${i}`)]),
    "",
    `Hashes: ${c.salt_hint}.`,
    "",
  ].join("\n")
}

/**
 * The migration subjects of every live classic VM, as `plan` takes them: a personal VM's creator (`--user`), a shared
 * VM's Stack team (`--team`). VMs whose owner needs a decision, and dead VMs, name no subject. Sorted, unique.
 */
export const subjectsOf = (input: Pick<CensusInput, "vms">): { kind: "user" | "team"; id: string }[] => {
  const seen = new Set<string>()
  const out: { kind: "user" | "team"; id: string }[] = []
  for (const row of input.vms) {
    const v = verdictOf(row)
    if (v.bucket.startsWith("not-migrated") || v.owner === "needs-decision") continue
    const s = v.owner === "shared" ? { kind: "team" as const, id: row.vm.owner_team_id! } : { kind: "user" as const, id: row.vm.user_id }
    const k = `${s.kind}:${s.id}`
    if (!seen.has(k)) {
      seen.add(k)
      out.push(s)
    }
  }
  return out.sort((a, b) => (`${a.kind}:${a.id}` < `${b.kind}:${b.id}` ? -1 : 1))
}
