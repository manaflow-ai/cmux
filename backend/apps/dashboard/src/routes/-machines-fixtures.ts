import { parseMachine, parsePlan, parseSnapshot, type MachineRow, type PlanView, type SnapshotRow } from "../lib/machines"

const MIN = 60_000
const DAY = 86_400_000
/** The gallery's clock: every sample time is relative to it, so screenshots do not drift. */
export const PREVIEW_NOW = Date.UTC(2026, 10, 29, 3, 0)
const NOW = PREVIEW_NOW

const machine = (over: Record<string, unknown>): MachineRow =>
  parseMachine({
    team: "team_0123456789abcdef0123",
    creator: "user_01",
    image: { id: "img_next", daemon_version: "0.42.0" },
    classic: false,
    idle_policy: { idle_seconds: 1800 },
    error: null,
    last_active_at: NOW - 5 * MIN,
    revision: 1,
    ...over
  })!

const MACHINES: Array<MachineRow> = [
  machine({
    id: "cm_7f3a91c2e8b04d6a",
    name: "api-refactor",
    status: "running",
    size: { cpu: 4, memory_mb: 8192, disk_mb: 51200 },
    host: "h_9c1e4b77",
    created_at: NOW - 3 * DAY,
    running_since: NOW - 47 * MIN,
    running_seconds_period: 41 * 3600 + 12 * 60,
    hourly_rate_usd: 0.19,
    paused_hourly_rate_usd: 0.007
  }),
  machine({
    id: "cm_02bd5e6f11a94c38",
    name: "ios-ci-repro",
    status: "starting",
    size: { cpu: 2, memory_mb: 4096, disk_mb: 30720 },
    host: "h_2a7fd013",
    created_at: NOW - 9 * DAY,
    running_seconds_period: 6 * 3600,
    hourly_rate_usd: 0.1
  }),
  machine({
    id: "cm_c44e0a7d9b2f1e65",
    name: "data-pipeline",
    status: "paused",
    pause_reason: "idle",
    size: { cpu: 8, memory_mb: 16384, disk_mb: 102400 },
    host: "h_51b8e2c9",
    created_at: NOW - 14 * DAY,
    running_seconds_period: 12 * 3600 + 30 * 60,
    hourly_rate_usd: 0.38,
    paused_hourly_rate_usd: 0.014,
    keep: true
  }),
  machine({
    id: "cm_9e8d7c6b5a493827",
    name: "scratch",
    status: "paused",
    paused_by: "spend_cap",
    size: { cpu: 2, memory_mb: 4096, disk_mb: 20480 },
    host: "h_0d3c9a41",
    created_at: NOW - 20 * DAY,
    running_seconds_period: 90 * 60,
    hourly_rate_usd: 0.1,
    paused_hourly_rate_usd: 0.003,
    evict_at: NOW + 6 * DAY
  }),
  machine({
    id: "cm_5f4e3d2c1b0a9988",
    name: null,
    status: "failed",
    size: { cpu: 2, memory_mb: 4096, disk_mb: 20480 },
    host: null,
    created_at: NOW - 2 * DAY,
    error: { code: "cloud.provider.unavailable", message: "The provider did not finish creating the VM.", at: NOW - 2 * DAY }
  })
]

const SNAPSHOTS: Array<SnapshotRow> = [
  { id: "cs_aa11bb22cc33dd44", machine: "cm_7f3a91c2e8b04d6a", name: "before-migration", size_mb: 18432, status: "ready", created_at: NOW - DAY, revision: 1 },
  { id: "cs_ee55ff6600778899", machine: "cm_c44e0a7d9b2f1e65", name: null, size_mb: 40960, status: "creating", created_at: NOW - 2 * MIN, revision: 1 },
  {
    id: "cs_1234567890abcdef",
    machine: "cm_old0000000000001",
    name: "old-experiment",
    size_mb: 10240,
    status: "ready",
    created_at: NOW - 10 * DAY,
    archive_of: { machine: "cm_old0000000000001", name: "old-experiment", until: NOW + 20 * DAY },
    revision: 1
  }
].map((s) => parseSnapshot(s)!)

const plan = (over: Record<string, unknown> = {}, usage: Record<string, unknown> = {}): PlanView =>
  parsePlan({
    plan_id: "pro",
    upgrade_plan: "max",
    limits: { max_active: 3, max_saved: 10, memory_options_mb: [4096, 8192, 16384], locked_memory_options_mb: [32768, 65536], vm_hours_included: 200 },
    usage: { active: 2, saved: 5, vm_hours_used: 61.4, vm_hours_used_by_you: 41.2, period_end: NOW + 2 * DAY, ...usage },
    spend_cap: { state: "under", spent_usd: 11.8, cap_usd: 50, period_end: NOW + 2 * DAY, checked_at: NOW - MIN, pause_at: null, paused_at: null },
    ...over
  })!

export interface MachinesPreviewState {
  readonly note: string
  readonly rows: Array<MachineRow>
  readonly snapshots: Array<SnapshotRow>
  readonly plan: PlanView | null
  readonly failure?: string
  readonly notice?: string
  readonly resizeOpen?: string
  readonly confirm?: "delete"
}

/** Sample answers of cloud.machine.list, cloud.snapshot.list and cloud.plan.get for /preview/machines. */
export const MACHINES_STATES: Record<string, MachinesPreviewState> = {
  pro: { note: "cmux Pro: every machine state, snapshots, an archive, the plan under its cap", rows: MACHINES, snapshots: SNAPSHOTS, plan: plan() },
  at_cap: {
    note: "At the spending cap: running machines pause soon; hours meter not wired yet (null)",
    rows: MACHINES.slice(0, 4),
    snapshots: SNAPSHOTS.slice(0, 1),
    plan: plan({ spend_cap: { state: "at_cap", spent_usd: 50, cap_usd: 50, period_end: NOW + 2 * DAY, checked_at: NOW - MIN, pause_at: NOW + 3_600_000, paused_at: null } }, { active: 3, vm_hours_used: null, vm_hours_used_by_you: null })
  },
  resize: { note: "Resize open on a running machine: larger sizes, locked ones need Max", rows: MACHINES.slice(0, 1), snapshots: [], plan: plan(), resizeOpen: "cm_7f3a91c2e8b04d6a" },
  confirm: { note: "Delete asks first", rows: MACHINES.slice(2, 3), snapshots: [], plan: plan(), confirm: "delete" },
  error: { note: "A refused action (grow only) and an empty snapshot list", rows: MACHINES.slice(0, 2), snapshots: [], plan: plan(), failure: "cloud.size.grow_only" },
  empty: { note: "A new team: no machines yet, free plan", rows: [], snapshots: [], plan: plan({ plan_id: "free", upgrade_plan: "pro", limits: { max_active: 1, max_saved: 2, memory_options_mb: [4096], locked_memory_options_mb: [8192], vm_hours_included: 20 } }, { active: 0, saved: 0, vm_hours_used: 0, vm_hours_used_by_you: 0 }) }
}
export const MACHINES_STATE_NAMES = Object.keys(MACHINES_STATES)
