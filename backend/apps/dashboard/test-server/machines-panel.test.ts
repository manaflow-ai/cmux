/**
 * The control panel's actions beyond Start (pause, resize, delete, archive and delete, snapshots)
 * and its plan card, replayed against the protocol's committed wire vectors
 * (backend/catalog/cloud-vectors.json): each action sends the op and params its vector names, and
 * reads the answer the Cloud API sends back.
 */
import { expect, test } from "bun:test"
import vectors from "../../../catalog/cloud-vectors.json"
import {
  actionRequest,
  canArchiveDelete,
  canPause,
  canResize,
  canSnapshot,
  formatMb,
  growsOnly,
  keepsKey,
  loadPlan,
  loadSnapshots,
  needsConfirm,
  parseMachine,
  resizeChoices,
  runAction,
  runCostUsd,
  type MachineAction,
  type MachineRow,
  type MachineStatus
} from "../src/lib/machines"
import { machinesErrorText, machinesText } from "../src/lib/machines-strings"

interface Vector {
  readonly name: string
  readonly op: string
  readonly params: Record<string, unknown>
  readonly responses: ReadonlyArray<{ readonly http: { readonly status: number }; readonly body: unknown }>
}
const cases = (vectors as unknown as { cases: ReadonlyArray<Vector> }).cases
const vector = (name: string): Vector => {
  const found = cases.find((c) => c.name === name)
  if (!found) throw new Error(`no wire vector ${name}`)
  return found
}
const answer = (v: Vector) => ({ status: v.responses[0]!.http.status, body: v.responses[0]!.body })

const row = (over: Record<string, unknown> = {}): MachineRow =>
  parseMachine({ id: "vm_m0000000000000000001", status: "running", name: "build box", size: { cpu: 2, memory_mb: 4096, disk_mb: 16384 }, host: "host_h0000000000000000001", ...over })!

/** Replays one vector: the action must send the vector's op and params, and gets its answer. */
const replay = async (a: MachineAction, name: string) => {
  const v = vector(name)
  const sent: Array<[string, Record<string, unknown>]> = []
  const outcome = await runAction(
    async (op, params) => {
      sent.push([op, params])
      return answer(v)
    },
    a,
    "key-1"
  )
  return { outcome, sent, v }
}

test("Pause sends cloud.machine.pause for a running machine, and the API accepts it", async () => {
  const { outcome, sent, v } = await replay({ kind: "pause", machine: row() }, "machine.pause")
  expect(sent).toEqual([[v.op, v.params]])
  expect(outcome).toEqual({ ok: true })
})

test("Resize sends the grown size, and a refused shrink keeps the API's code with its own sentence", async () => {
  const grow = await replay({ kind: "resize", machine: row(), size: { cpu: 4, memory_mb: 8192, disk_mb: 32768 } }, "machine.resize")
  expect(grow.sent).toEqual([[grow.v.op, grow.v.params]])
  expect(grow.outcome.ok).toBe(true)
  // The page never sends a shrink: growsOnly refuses it before any request.
  const shrink = await replay({ kind: "resize", machine: row(), size: { cpu: 1 } }, "machine.resize.grow_only")
  expect(shrink.sent).toEqual([])
  expect(shrink.outcome).toEqual({ ok: false, code: "action.not_allowed", status: 0 })
  // The API's own refusal (another client raced) still reads as grow-only.
  const raced = await runAction(async () => answer(vector("machine.resize.grow_only")), { kind: "resize", machine: row({ size: { cpu: 1 } }), size: { cpu: 2 } }, "k")
  expect(raced).toEqual({ ok: false, code: "cloud.size.grow_only", status: 200 })
  expect(machinesErrorText("en", "cloud.size.grow_only")).not.toBe(machinesErrorText("en", "unknown"))
})

test("a cut-off delete keeps its idempotency key, so pressing Delete again retries the same op", async () => {
  const { outcome, sent, v } = await replay({ kind: "delete", machine: row({ id: "vm_m0000000000000000003" }) }, "machine.delete.indeterminate")
  expect(sent).toEqual([[v.op, v.params]])
  expect(outcome).toEqual({ ok: false, code: "mutation.indeterminate", status: 200 })
  expect(keepsKey(outcome)).toBe(true)
})

test("Snapshot, Restore and Delete snapshot send their vectors' ops", async () => {
  const snap = await replay({ kind: "snapshot", machine: row() }, "snapshot.create")
  expect(snap.sent[0]![0]).toBe("cloud.snapshot.create")
  expect(snap.sent[0]![1].machine).toBe(snap.v.params.machine)
  const snapshots = await loadSnapshots(async () => answer(vector("snapshot.list.team")))
  const ready = snapshots.find((s) => s.id === "snap_s0000000000000000001")!
  const restore = await replay({ kind: "restore", snapshot: ready }, "snapshot.restore")
  expect(restore.sent).toEqual([["cloud.snapshot.restore", { snapshot: ready.id }]])
  expect(restore.outcome.ok).toBe(true)
  const del = await replay({ kind: "snapshot_delete", snapshot: ready }, "snapshot.delete")
  expect(del.sent).toEqual([["cloud.snapshot.delete", { snapshot: ready.id }]])
})

test("the team's snapshot list reads every snapshot, newest first", async () => {
  const sent: Array<[string, Record<string, unknown>]> = []
  const rows = await loadSnapshots(async (op, params) => {
    sent.push([op, params])
    return answer(vector("snapshot.list.team"))
  })
  expect(sent).toEqual([["cloud.snapshot.list", {}]])
  expect(rows.length).toBeGreaterThan(1)
  for (let i = 1; i < rows.length; i++) expect(rows[i - 1]!.createdAt! >= rows[i]!.createdAt!).toBe(true)
})

test("the plan card reads cloud.plan.get, and resize offers only larger sizes with the locked ones marked", async () => {
  const plan = (await loadPlan(async () => answer(vector("plan.get"))))!
  expect(plan.planId).toBe("pro")
  expect(plan.maxActive).toBe(5)
  expect(plan.vmHoursUsed).toBe(41.5)
  expect(resizeChoices(row(), plan)).toEqual([
    { memoryMb: 8192, locked: false },
    { memoryMb: 16384, locked: false },
    { memoryMb: 32768, locked: false },
    { memoryMb: 65536, locked: true }
  ])
  expect(resizeChoices(row({ size: { memory_mb: 65536 } }), plan)).toEqual([])
})

test("each action is offered only in a state its op accepts", () => {
  const all: Array<MachineStatus> = ["provisioning", "starting", "running", "pausing", "paused", "deleting", "failed"]
  expect(all.filter((status) => canPause({ status }))).toEqual(["running"])
  expect(all.filter((status) => canResize({ status }))).toEqual(["running", "paused"])
  expect(all.filter((status) => canArchiveDelete({ status }))).toEqual(["paused", "failed"])
  expect(canSnapshot({ status: "running", host: null })).toBe(false)
  expect(actionRequest({ kind: "pause", machine: row({ status: "paused" }) })).toBeNull()
  expect(actionRequest({ kind: "delete", machine: row({ status: "deleting" }) })).toBeNull()
})

test("destructive actions and resize ask first; start, pause and snapshot do not", () => {
  expect((["delete", "archive_delete", "snapshot_delete", "resize"] as const).every(needsConfirm)).toBe(true)
  expect((["start", "pause", "snapshot", "restore"] as const).some(needsConfirm)).toBe(false)
})

test("grow only: a smaller field refuses, an equal one with another larger passes", () => {
  const size = { cpu: 2, memoryMb: 4096, diskMb: 16384 }
  expect(growsOnly(size, { cpu: 2, memory_mb: 8192 })).toBe(true)
  expect(growsOnly(size, { cpu: 2 })).toBe(false)
  expect(growsOnly(size, { memory_mb: 2048 })).toBe(false)
})

test("the run's cost so far comes from running_since and the hourly rate, and is unknown without them", () => {
  const now = 1_800_000_000_000
  expect(runCostUsd(row({ running_since: now - 3_600_000, hourly_rate_usd: 0.2 }), now)).toBeCloseTo(0.2)
  expect(runCostUsd(row({ hourly_rate_usd: 0.2 }), now)).toBeNull()
  expect(runCostUsd(row({ status: "paused", running_since: now - 1, hourly_rate_usd: 0.2 }), now)).toBeNull()
  expect(formatMb(4096)).toBe("4 GB")
  expect(formatMb(1536)).toBe("1.5 GB")
})

test("every action has a done sentence in both languages", () => {
  for (const kind of ["start", "pause", "resize", "snapshot", "delete", "archive_delete", "restore", "snapshot_delete"] as const) {
    expect(machinesText("en", `done.${kind}`, { name: "x" })).toContain("x")
    expect(machinesText("ja", `done.${kind}`, { name: "x" })).toContain("x")
  }
})
