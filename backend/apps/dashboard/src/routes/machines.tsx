import { createFileRoute, Link } from "@tanstack/react-router"
import { useRef, useState } from "react"
import { useLocale } from "../lib/approval-strings"
import { useLoad } from "../lib/hooks"
import {
  actionKey,
  keepsKey,
  listErrorCode,
  loadMachines,
  loadPlan,
  loadSnapshots,
  MachinesError,
  runAction,
  type ActionOutcome,
  type MachineAction,
  type MachineList,
  type MutateOp,
  type PlanView,
  type ReadOp,
  type SnapshotRow
} from "../lib/machines"
import { machinesErrorText, machinesText } from "../lib/machines-strings"
import { newKey, setSignedIn, useSignedIn } from "../lib/session"
import { useTeamApi } from "../lib/team-api"
import { MachinesView } from "./-machines-view"

export const Route = createFileRoute("/machines")({ component: Machines })

/** One page per team: a team switch starts fresh, so no row, notice or error of the last team stays clickable. */
function Machines() {
  const { team } = useTeamApi()
  return <MachinesPage key={team ?? "personal"} />
}

interface PanelData {
  readonly list: MachineList
  readonly snapshots: Array<SnapshotRow>
  readonly plan: PlanView | null
  readonly planError: string | null
}

/**
 * The AutoCloud user control panel (#44784, then the control panel lane): the team's Cloud machines
 * with their size, address and use; Start, Pause, Resize, Snapshot, Delete, Archive and delete;
 * the team's snapshots (restore, delete); and the plan's allocation. Every call is a protocol op
 * (`cloud.machine.*`, `cloud.snapshot.*`, `cloud.plan.get`) the Mac and the phone send too.
 * Event-driven: one read on open, one after each action, and Refresh; no timer.
 */
function MachinesPage() {
  const signedIn = useSignedIn()
  const locale = useLocale()
  const { read, mutate, team } = useTeamApi()
  const [busy, setBusy] = useState<string | null>(null)
  const [failure, setFailure] = useState<string | null>(null)
  const [notice, setNotice] = useState<string | null>(null)
  // An action whose outcome is unknown keeps its idempotency key, so pressing it again retries the same op.
  const keys = useRef(new Map<string, string>())

  const readOp: ReadOp = async (op, params) => {
    const r = await read({ data: { op, params } })
    return { status: r.status, body: r.body }
  }
  const mutateOp: MutateOp = async (op, params, idempotencyKey) => {
    const r = await mutate({ data: { op, params, idempotency_key: idempotencyKey } })
    return { status: r.status, body: r.body }
  }
  const errorText = (e: unknown) => {
    if (e instanceof MachinesError && e.status === 401) setSignedIn(false)
    return e instanceof MachinesError ? machinesErrorText(locale, listErrorCode(e.code)) : String(e)
  }

  const panel = useLoad<PanelData>(signedIn ? `machines:${team ?? "personal"}` : null, async () => {
    // The list decides the page; snapshots and the plan are extras that may fail on their own.
    const [list, snapshots, plan] = await Promise.allSettled([loadMachines(readOp), loadSnapshots(readOp), loadPlan(readOp)])
    if (list.status === "rejected") throw new Error(errorText(list.reason))
    return {
      list: list.value,
      snapshots: snapshots.status === "fulfilled" ? snapshots.value : [],
      plan: plan.status === "fulfilled" ? plan.value : null,
      planError: plan.status === "rejected" ? errorText(plan.reason) : null
    }
  })

  if (signedIn === false)
    return (
      <p>
        <Link to="/">{machinesText(locale, "page.signin")}</Link>
      </p>
    )

  const refresh = () => {
    setFailure(null)
    setNotice(null)
    panel.reload()
  }

  const act = async (a: MachineAction) => {
    if (busy || panel.loading) return
    const k = actionKey(a)
    setBusy(k)
    setFailure(null)
    setNotice(null)
    const key = keys.current.get(k) ?? newKey()
    keys.current.set(k, key)
    let outcome: ActionOutcome | "unreachable"
    try {
      outcome = await runAction(mutateOp, a, key)
    } catch {
      outcome = "unreachable"
    }
    if (!keepsKey(outcome)) keys.current.delete(k)
    const name = "machine" in a ? (a.machine.name ?? a.machine.id) : (a.snapshot.name ?? a.snapshot.id)
    if (outcome === "unreachable") setFailure(machinesErrorText(locale, "owner.unreachable"))
    else if (outcome.ok) setNotice(machinesText(locale, `done.${a.kind}`, { name }))
    else {
      if (outcome.status === 401) setSignedIn(false)
      setFailure(machinesErrorText(locale, outcome.code))
    }
    setBusy(null)
    panel.reload()
  }

  return (
    <MachinesView
      locale={locale}
      now={Date.now()}
      rows={panel.data?.list.rows ?? []}
      snapshots={panel.data?.snapshots ?? []}
      plan={panel.data?.plan ?? null}
      planError={panel.data?.planError ?? null}
      listError={panel.error ?? null}
      loading={panel.loading}
      loaded={panel.data !== undefined}
      incomplete={panel.data?.list.incomplete ?? false}
      failure={failure}
      notice={notice}
      busy={busy}
      onAction={(a) => void act(a)}
      onRefresh={refresh}
    />
  )
}
