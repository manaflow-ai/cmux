/**
 * The Machines page (#44784): the team's Cloud machines from `cloud.machine.list`, and Start on a
 * paused one (`cloud.machine.start`), so a person can wake a machine from a browser without the
 * Mac app. The same ops the Mac's Machines section and the phone's Cloud Machines page call
 * (packages/protocol/src/cloud-machine-ops.ts); this module holds no API code of its own.
 */

export type MachineStatus = "provisioning" | "starting" | "running" | "pausing" | "paused" | "deleting" | "failed"

const STATUSES: ReadonlySet<string> = new Set<MachineStatus>(["provisioning", "starting", "running", "pausing", "paused", "deleting", "failed"])

export type PauseReason = "idle" | "no_report" | "provider_stopped" | "provider_paused"

/** The part of a `cloud.machine.list` item the page reads. */
export interface MachineRow {
  readonly id: string
  readonly name: string | null
  readonly status: MachineStatus
  readonly pauseReason: PauseReason | null
  readonly error: string | null
  readonly createdAt: number | null
  /** vCPU, memory and disk as the API answers them; a field the API left out is null. */
  readonly size: MachineSize
  /** The overlay host the machine is bound to (its address on the cmux network); null until bound. */
  readonly host: string | null
  readonly hourlyRateUsd: number | null
  readonly pausedHourlyRateUsd: number | null
  /** When this run began (ms), for "running for"; null when not running or from an older API. */
  readonly runningSince: number | null
  /** Seconds this machine ran in the current billing period, from the API; null while it does not say. */
  readonly runningSecondsPeriod: number | null
  /** The team's spending cap paused it (paused_by: spend_cap), not idleness. */
  readonly pausedBySpendCap: boolean
  /** Kept: nothing deletes it automatically. */
  readonly keep: boolean
  /** When the plan's cleanup deletes it (ms), or null. */
  readonly evictAt: number | null
}

export interface MachineSize {
  readonly cpu: number | null
  readonly memoryMb: number | null
  readonly diskMb: number | null
}

/** One read the page sends: the dashboard's `read` server function, scoped to the URL's team. */
export type ReadOp = (op: string, params: Record<string, unknown>) => Promise<{ readonly status: number; readonly body: unknown }>

/** One op the page sends: the dashboard's `mutate` server function (POST /v1/ops), scoped to the URL's team. */
export type MutateOp = (op: string, params: Record<string, unknown>, idempotencyKey: string) => Promise<{ readonly status: number; readonly body: unknown }>

/** A refused read or op, by its API error code (`auth.unauthenticated`, `cloud.plan.required`...). */
export class MachinesError extends Error {
  constructor(
    readonly code: string,
    readonly status: number
  ) {
    super(code)
  }
}

/** Pages the list reads at most (100 machines a page): the same bound the phone uses. */
export const MAX_PAGES = 10

const record = (v: unknown): Record<string, unknown> | null => (v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null)

const num = (v: unknown): number | null => (typeof v === "number" && Number.isFinite(v) ? v : null)

const PAUSE_REASONS: ReadonlySet<string> = new Set<PauseReason>(["idle", "no_report", "provider_stopped", "provider_paused"])

/** One list item, or null for an item the page cannot show (an unknown status is a newer API: skip it). */
export const parseMachine = (item: unknown): MachineRow | null => {
  const m = record(item)
  if (!m || typeof m.id !== "string" || typeof m.status !== "string" || !STATUSES.has(m.status)) return null
  const error = record(m.error)
  return {
    id: m.id,
    name: typeof m.name === "string" && m.name ? m.name : null,
    status: m.status as MachineStatus,
    pauseReason: typeof m.pause_reason === "string" && PAUSE_REASONS.has(m.pause_reason) ? (m.pause_reason as PauseReason) : null,
    error: error && typeof error.message === "string" ? error.message : null,
    createdAt: num(m.created_at),
    size: { cpu: num(record(m.size)?.cpu), memoryMb: num(record(m.size)?.memory_mb), diskMb: num(record(m.size)?.disk_mb) },
    host: typeof m.host === "string" && m.host ? m.host : null,
    hourlyRateUsd: num(m.hourly_rate_usd),
    pausedHourlyRateUsd: num(m.paused_hourly_rate_usd),
    runningSince: num(m.running_since),
    runningSecondsPeriod: num(m.running_seconds_period),
    pausedBySpendCap: m.paused_by === "spend_cap",
    keep: m.keep === true,
    evictAt: num(m.evict_at)
  }
}

/**
 * The API's error code in a refused answer: an op's `{ok: false, error: {code}}`, or an HTTP
 * refusal's top-level `{code}` (`{_tag: "Unauthenticated", code: "auth.unauthenticated"}`).
 */
export const errorCode = (status: number, body: unknown): string => {
  const b = record(body)
  const code = record(b?.error)?.code ?? b?.code
  if (typeof code === "string" && code) return code
  return status === 401 ? "auth.unauthenticated" : "unknown"
}

/** Running first, then the ones changing, then paused, then failed; newest first inside each. */
const RANK: Record<MachineStatus, number> = { running: 0, starting: 1, provisioning: 1, pausing: 2, paused: 3, failed: 4, deleting: 5 }

export const sortMachines = (rows: ReadonlyArray<MachineRow>): Array<MachineRow> =>
  [...rows].sort((a, b) => RANK[a.status] - RANK[b.status] || (b.createdAt ?? 0) - (a.createdAt ?? 0))

/** The team's machines, and whether the list stopped before its last page (MAX_PAGES, or a repeated cursor). */
export interface MachineList {
  readonly rows: Array<MachineRow>
  readonly incomplete: boolean
}

/** Every machine of the team: `cloud.machine.list` page by page, following `next_cursor`. */
export const loadMachines = async (read: ReadOp): Promise<MachineList> => {
  const rows: Array<MachineRow> = []
  const seenIds = new Set<string>()
  const seenCursors = new Set<string>()
  let cursor: string | null = null
  for (let page = 0; page < MAX_PAGES; page++) {
    const r = await read("cloud.machine.list", cursor ? { limit: 100, cursor } : { limit: 100 })
    if (r.status !== 200) throw new MachinesError(errorCode(r.status, r.body), r.status)
    const value = record(record(r.body)?.value)
    const items = Array.isArray(value?.machines) ? value.machines : []
    for (const item of items) {
      const row = parseMachine(item)
      if (row && !seenIds.has(row.id)) {
        seenIds.add(row.id)
        rows.push(row)
      }
    }
    cursor = typeof value?.next_cursor === "string" && value.next_cursor ? value.next_cursor : null
    if (!cursor) return { rows: sortMachines(rows), incomplete: false }
    // A cursor the server already gave would read the same page again: stop and say the list is partial.
    if (seenCursors.has(cursor)) break
    seenCursors.add(cursor)
  }
  return { rows: sortMachines(rows), incomplete: true }
}

/**
 * The sentence key for a list that did not load. The API answers most refusals of a list read as
 * auth.forbidden (a guest or billing role, Cloud off for the team), which is not about starting.
 */
export const listErrorCode = (code: string): string => (code === "auth.forbidden" ? "list.forbidden" : code)

/** A start whose outcome is unknown, retried with the same idempotency key (the protocol's rule). */
export const keepsKey = (outcome: StartOutcome | "unreachable"): boolean =>
  outcome === "unreachable" || (!outcome.ok && outcome.code === "mutation.indeterminate")

/** Only a paused machine can be started; the API answers cloud.machine.not_paused for any other. */
export const canStart = (m: Pick<MachineRow, "status">): boolean => m.status === "paused"

/** The op Start sends for this machine, or null when it may not be sent. */
export const startRequest = (m: MachineRow): { readonly op: "cloud.machine.start"; readonly params: { readonly machine: string } } | null =>
  canStart(m) ? { op: "cloud.machine.start", params: { machine: m.id } } : null

/** A change the next list settles: the page offers Refresh instead of reading again on a timer. */
export const isTransition = (m: Pick<MachineRow, "status">): boolean =>
  m.status === "provisioning" || m.status === "starting" || m.status === "pausing" || m.status === "deleting"

/** What Start came to: accepted (the machine is starting), or refused with the API's error code. */
export type StartOutcome = { readonly ok: true } | { readonly ok: false; readonly code: string; readonly status: number }

/**
 * Start a paused machine: `cloud.machine.start {machine}` with a fresh idempotency key. An op the
 * API refused answers HTTP 200 with `ok: false`; a refused request (401, 403...) answers its status.
 */
export const startMachine = async (mutate: MutateOp, machine: MachineRow, idempotencyKey: string): Promise<StartOutcome> => {
  const request = startRequest(machine)
  if (!request) return { ok: false, code: "cloud.machine.not_paused", status: 0 }
  const r = await mutate(request.op, request.params, idempotencyKey)
  if (r.status === 200 && record(r.body)?.ok === true) return { ok: true }
  return { ok: false, code: errorCode(r.status, r.body), status: r.status }
}

// ---------------------------------------------------------------------------------------------
// The control panel's other actions (AutoCloud user panel): pause, resize, delete, archive and
// delete, and snapshots. Each is one op of packages/protocol/src/cloud-machine-ops.ts with the
// same outcome rules as Start: a fresh idempotency key, kept for a retry while the outcome is unknown.

/** One thing a person can do on the page, by its target. */
export type MachineAction =
  | { readonly kind: "start" | "pause" | "delete" | "archive_delete" | "snapshot"; readonly machine: MachineRow }
  | { readonly kind: "resize"; readonly machine: MachineRow; readonly size: { readonly cpu?: number; readonly memory_mb?: number; readonly disk_mb?: number } }
  | { readonly kind: "restore" | "snapshot_delete"; readonly snapshot: SnapshotRow }

/** The op and params an action sends, or null when the target's state does not allow it. */
export const actionRequest = (a: MachineAction): { readonly op: string; readonly params: Record<string, unknown> } | null => {
  switch (a.kind) {
    case "start":
      return canStart(a.machine) ? { op: "cloud.machine.start", params: { machine: a.machine.id } } : null
    case "pause":
      return canPause(a.machine) ? { op: "cloud.machine.pause", params: { machine: a.machine.id } } : null
    case "delete":
      return canDelete(a.machine) ? { op: "cloud.machine.delete", params: { machine: a.machine.id } } : null
    case "archive_delete":
      return canArchiveDelete(a.machine) ? { op: "cloud.machine.archive_delete", params: { machine: a.machine.id } } : null
    case "snapshot":
      return canSnapshot(a.machine) ? { op: "cloud.snapshot.create", params: { machine: a.machine.id } } : null
    case "resize":
      return canResize(a.machine) && growsOnly(a.machine.size, a.size) ? { op: "cloud.machine.resize", params: { machine: a.machine.id, size: a.size } } : null
    case "restore":
      return a.snapshot.status === "ready" ? { op: "cloud.snapshot.restore", params: { snapshot: a.snapshot.id } } : null
    case "snapshot_delete":
      return a.snapshot.status === "ready" || a.snapshot.status === "failed" ? { op: "cloud.snapshot.delete", params: { snapshot: a.snapshot.id } } : null
  }
}

/** The map key an action's idempotency key lives under: one pending outcome per action and target. */
export const actionKey = (a: MachineAction): string => `${a.kind}:${"machine" in a ? a.machine.id : a.snapshot.id}`

/** Only a running machine pauses (cloud.machine.not_running otherwise). */
export const canPause = (m: Pick<MachineRow, "status">): boolean => m.status === "running"
/** Delete works in any settled state; a machine already deleting needs nothing. */
export const canDelete = (m: Pick<MachineRow, "status">): boolean => m.status !== "deleting"
/** Archive and delete keeps the disk as a snapshot first: a paused (or failed) machine only. */
export const canArchiveDelete = (m: Pick<MachineRow, "status">): boolean => m.status === "paused" || m.status === "failed"
/** A snapshot needs a running or paused, bound machine. */
export const canSnapshot = (m: Pick<MachineRow, "status" | "host">): boolean => (m.status === "running" || m.status === "paused") && m.host !== null
/** vCPU and memory grow on a running or paused machine (disk only on a running one, see resizeChoices). */
export const canResize = (m: Pick<MachineRow, "status">): boolean => m.status === "running" || m.status === "paused"

/** Every field the target names is at least the current one, and one is larger (cloud.size.grow_only). */
export const growsOnly = (from: MachineSize, to: { readonly cpu?: number; readonly memory_mb?: number; readonly disk_mb?: number }): boolean => {
  const pairs: Array<[number | null, number | undefined]> = [
    [from.cpu, to.cpu],
    [from.memoryMb, to.memory_mb],
    [from.diskMb, to.disk_mb]
  ]
  let grows = false
  for (const [now, next] of pairs) {
    if (next === undefined) continue
    if (now !== null && next < now) return false
    if (now === null || next > now) grows = true
  }
  return grows
}

/** One memory size the resize menu offers: larger than now, and locked when the plan reserves it for a higher plan. */
export interface ResizeChoice {
  readonly memoryMb: number
  readonly locked: boolean
}

/** The plan's memory sizes above the machine's own, smallest first; locked ones stay visible so the upgrade is clear. */
export const resizeChoices = (m: Pick<MachineRow, "size">, plan: PlanView | null): Array<ResizeChoice> => {
  if (!plan) return []
  const now = m.size.memoryMb ?? 0
  const locked = new Set(plan.lockedMemoryOptionsMb)
  return [...new Set([...plan.memoryOptionsMb, ...plan.lockedMemoryOptionsMb])]
    .filter((mb) => mb > now)
    .sort((a, b) => a - b)
    .map((mb) => ({ memoryMb: mb, locked: locked.has(mb) }))
}

/** What an action came to: accepted, or refused with the API's error code. */
export type ActionOutcome = StartOutcome

/** Send one action. An action the state does not allow is refused here without a request. */
export const runAction = async (mutate: MutateOp, a: MachineAction, idempotencyKey: string): Promise<ActionOutcome> => {
  const request = actionRequest(a)
  if (!request) return { ok: false, code: a.kind === "start" ? "cloud.machine.not_paused" : "action.not_allowed", status: 0 }
  const r = await mutate(request.op, request.params, idempotencyKey)
  if (r.status === 200 && record(r.body)?.ok === true) return { ok: true }
  return { ok: false, code: errorCode(r.status, r.body), status: r.status }
}

/** A destructive action asks first: the page shows a confirm with the machine's or snapshot's name. */
export const needsConfirm = (kind: MachineAction["kind"]): boolean => kind === "delete" || kind === "archive_delete" || kind === "snapshot_delete" || kind === "resize"

// Snapshots ------------------------------------------------------------------------------------

export type SnapshotStatus = "creating" | "ready" | "deleting" | "failed"
const SNAPSHOT_STATUSES: ReadonlySet<string> = new Set<SnapshotStatus>(["creating", "ready", "deleting", "failed"])

export interface SnapshotRow {
  readonly id: string
  readonly machine: string
  readonly name: string | null
  readonly sizeMb: number | null
  readonly status: SnapshotStatus
  readonly createdAt: number | null
  /** Set for an archive (archive and delete): the machine it kept and until when. */
  readonly archiveUntil: number | null
}

export const parseSnapshot = (item: unknown): SnapshotRow | null => {
  const s = record(item)
  if (!s || typeof s.id !== "string" || typeof s.machine !== "string" || typeof s.status !== "string" || !SNAPSHOT_STATUSES.has(s.status)) return null
  return {
    id: s.id,
    machine: s.machine,
    name: typeof s.name === "string" && s.name ? s.name : null,
    sizeMb: num(s.size_mb),
    status: s.status as SnapshotStatus,
    createdAt: num(s.created_at),
    archiveUntil: num(record(s.archive_of)?.until)
  }
}

/** The team's snapshots (`cloud.snapshot.list` with no machine), newest first. */
export const loadSnapshots = async (read: ReadOp): Promise<Array<SnapshotRow>> => {
  const r = await read("cloud.snapshot.list", {})
  if (r.status !== 200) throw new MachinesError(errorCode(r.status, r.body), r.status)
  const items = record(record(r.body)?.value)?.snapshots
  const rows = (Array.isArray(items) ? items : []).map(parseSnapshot).filter((x): x is SnapshotRow => x !== null)
  return rows.sort((a, b) => (b.createdAt ?? 0) - (a.createdAt ?? 0))
}

// Plan -----------------------------------------------------------------------------------------

/** The part of `cloud.plan.get` the allocation card shows. */
export interface PlanView {
  readonly planId: string
  readonly upgradePlan: string | null
  readonly maxActive: number
  readonly maxSaved: number
  readonly active: number
  readonly saved: number
  readonly memoryOptionsMb: Array<number>
  readonly lockedMemoryOptionsMb: Array<number>
  readonly vmHoursIncluded: number | null
  /** Null while the VM-hours meter is not wired: unknown, never a made-up 0. */
  readonly vmHoursUsed: number | null
  readonly vmHoursUsedByYou: number | null
  readonly periodEnd: number | null
  readonly spendCap: { readonly state: "under" | "near" | "at_cap" | null; readonly spentUsd: number | null; readonly capUsd: number | null; readonly pauseAt: number | null } | null
}

const ints = (v: unknown): Array<number> => (Array.isArray(v) ? v.filter((x): x is number => typeof x === "number" && Number.isFinite(x)) : [])

export const parsePlan = (value: unknown): PlanView | null => {
  const p = record(value)
  const limits = record(p?.limits)
  const usage = record(p?.usage)
  if (!p || typeof p.plan_id !== "string" || !limits || !usage) return null
  const cap = record(p.spend_cap)
  const state = cap?.state
  return {
    planId: p.plan_id,
    upgradePlan: typeof p.upgrade_plan === "string" ? p.upgrade_plan : null,
    maxActive: num(limits.max_active) ?? 0,
    maxSaved: num(limits.max_saved) ?? 0,
    active: num(usage.active) ?? 0,
    saved: num(usage.saved) ?? 0,
    memoryOptionsMb: ints(limits.memory_options_mb),
    lockedMemoryOptionsMb: ints(limits.locked_memory_options_mb),
    vmHoursIncluded: num(limits.vm_hours_included),
    vmHoursUsed: num(usage.vm_hours_used),
    vmHoursUsedByYou: num(usage.vm_hours_used_by_you),
    periodEnd: num(usage.period_end),
    spendCap: cap
      ? {
          state: state === "under" || state === "near" || state === "at_cap" ? state : null,
          spentUsd: num(cap.spent_usd),
          capUsd: num(cap.cap_usd),
          pauseAt: num(cap.pause_at)
        }
      : null
  }
}

/** The team's plan, limits and usage (`cloud.plan.get`). */
export const loadPlan = async (read: ReadOp): Promise<PlanView | null> => {
  const r = await read("cloud.plan.get", {})
  if (r.status !== 200) throw new MachinesError(errorCode(r.status, r.body), r.status)
  return parsePlan(record(r.body)?.value)
}

// Display helpers ------------------------------------------------------------------------------

/** "4 vCPU · 8 GB · 50 GB disk" pieces; the view joins them. */
export const formatMb = (mb: number): string => (mb >= 1024 ? `${+(mb / 1024).toFixed(mb % 1024 === 0 ? 0 : 1)} GB` : `${mb} MB`)

/** Minutes from a duration in ms, for "running for". */
export const minutesBetween = (from: number, to: number): number => Math.max(0, Math.floor((to - from) / 60_000))

/** The cost of the current run so far at the machine's hourly rate, or null when either is unknown. */
export const runCostUsd = (m: Pick<MachineRow, "status" | "runningSince" | "hourlyRateUsd">, now: number): number | null =>
  m.status === "running" && m.runningSince !== null && m.hourlyRateUsd !== null ? (Math.max(0, now - m.runningSince) / 3_600_000) * m.hourlyRateUsd : null
