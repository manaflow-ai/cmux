import { Link } from "@tanstack/react-router"
import { useState } from "react"
import type { Locale } from "../lib/approval-strings"
import {
  actionKey,
  canArchiveDelete,
  canDelete,
  canPause,
  canResize,
  canSnapshot,
  canStart,
  formatMb,
  isTransition,
  minutesBetween,
  needsConfirm,
  resizeChoices,
  runCostUsd,
  type MachineAction,
  type MachineRow,
  type PlanView,
  type SnapshotRow
} from "../lib/machines"
import { machinesText, pauseReasonText, snapshotStatusText, statusText } from "../lib/machines-strings"
import { keepTeam } from "../lib/team-scope"

export interface MachinesViewProps {
  readonly locale: Locale
  readonly now: number
  readonly rows: ReadonlyArray<MachineRow>
  readonly snapshots: ReadonlyArray<SnapshotRow>
  readonly plan: PlanView | null
  readonly planError: string | null
  readonly listError: string | null
  readonly loading: boolean
  readonly loaded: boolean
  readonly incomplete: boolean
  readonly failure: string | null
  readonly notice: string | null
  /** The action key (actionKey) being sent, or null. */
  readonly busy: string | null
  readonly onAction: (a: MachineAction) => void
  readonly onRefresh: () => void
  /** The gallery opens a dialog from the start; the page leaves these unset. */
  readonly initialResize?: string
  readonly initialConfirm?: MachineAction
}

const usd = (n: number) => (n < 0.01 && n > 0 ? n.toFixed(4) : n.toFixed(2))
const day = (ms: number, locale: Locale) => new Date(ms).toLocaleDateString(locale === "ja" ? "ja-JP" : "en-US", { month: "short", day: "numeric" })

/**
 * The AutoCloud user control panel: the plan's allocation, every machine with its size, address and
 * use, the actions its state allows, and the team's snapshots. Pure: data and handlers come in.
 */
export function MachinesView(p: MachinesViewProps) {
  const t = (k: Parameters<typeof machinesText>[1], v?: Record<string, string>) => machinesText(p.locale, k, v)
  // One open dialog at a time: a confirm for a destructive action, or the resize picker of one machine.
  const [confirm, setConfirm] = useState<MachineAction | null>(p.initialConfirm ?? null)
  const [resizing, setResizing] = useState<string | null>(p.initialResize ?? null)
  const nameOf = (id: string) => p.rows.find((m) => m.id === id)?.name ?? id
  const disabled = p.busy !== null || p.loading
  const ask = (a: MachineAction) => {
    if (needsConfirm(a.kind)) setConfirm(a)
    else p.onAction(a)
  }
  const button = (a: MachineAction, label: Parameters<typeof machinesText>[1], danger = false) => (
    <button key={a.kind} className={danger ? "danger" : undefined} disabled={disabled} aria-busy={p.busy === actionKey(a)} onClick={() => ask(a)}>
      {p.busy === actionKey(a) ? t("action.working") : t(label)}
    </button>
  )
  const confirmText = (a: MachineAction): string => {
    if (a.kind === "resize") return t("confirm.resize", { name: a.machine.name ?? a.machine.id, size: formatMb(a.size.memory_mb ?? 0) })
    if (a.kind === "snapshot_delete") return t("confirm.snapshot_delete", { name: a.snapshot.name ?? a.snapshot.id })
    if (a.kind === "restore" || !("machine" in a)) return ""
    return t(a.kind === "archive_delete" ? "confirm.archive_delete" : "confirm.delete", { name: a.machine.name ?? a.machine.id })
  }

  return (
    <>
      <h2>{t("page.title")}</h2>
      <p className="muted">{t("page.intro")}</p>
      <PlanCard plan={p.plan} error={p.planError} locale={p.locale} />
      {p.listError ? <p className="error">{p.listError}</p> : null}
      {p.failure ? (
        <p className="error" role="alert">
          {p.failure}
        </p>
      ) : null}
      {p.notice ? (
        <p className="muted" role="status">
          {p.notice}
        </p>
      ) : null}
      {confirm ? (
        <div className="card" role="dialog" aria-modal="false" data-confirm={confirm.kind}>
          <p>{confirmText(confirm)}</p>
          <button
            className={confirm.kind === "resize" ? undefined : "danger"}
            disabled={disabled}
            onClick={() => {
              const a = confirm
              setConfirm(null)
              setResizing(null)
              p.onAction(a)
            }}
          >
            {t("action.confirm")}
          </button>{" "}
          <button onClick={() => setConfirm(null)}>{t("action.cancel")}</button>
        </div>
      ) : null}
      <div className="card">
        <table>
          <thead>
            <tr>
              <th>{t("column.machine")}</th>
              <th>{t("column.status")}</th>
              <th>{t("column.size")}</th>
              <th>{t("column.usage")}</th>
              <th />
            </tr>
          </thead>
          <tbody>
            {p.rows.map((m) => {
              const choices = resizeChoices(m, p.plan)
              const cost = runCostUsd(m, p.now)
              return (
                <tr key={m.id} data-machine={m.id}>
                  <td>
                    {m.name ?? m.id}
                    <br />
                    <code className="muted">{m.id}</code>
                    <div className="muted">
                      {t("column.address")}: {m.host ? <code>{m.host}</code> : t("address.none")}
                    </div>
                  </td>
                  <td>
                    {statusText(p.locale, m.status)}
                    {m.status === "paused" && m.pausedBySpendCap ? <div className="muted">{t("reason.spend_cap")}</div> : null}
                    {m.status === "paused" && !m.pausedBySpendCap && m.pauseReason ? <div className="muted">{pauseReasonText(p.locale, m.pauseReason)}</div> : null}
                    {(m.status === "failed" || m.status === "paused") && m.error ? <div className="muted">{m.error}</div> : null}
                    {m.keep ? <div className="muted">{t("usage.kept")}</div> : m.evictAt ? <div className="muted">{t("usage.evicts", { date: day(m.evictAt, p.locale) })}</div> : null}
                  </td>
                  <td style={{ whiteSpace: "nowrap" }}>
                    {m.size.cpu !== null ? <div>{t("size.cpu", { n: String(m.size.cpu) })}</div> : null}
                    {m.size.memoryMb !== null ? <div>{formatMb(m.size.memoryMb)}</div> : null}
                    {m.size.diskMb !== null ? <div className="muted">{t("size.disk", { size: formatMb(m.size.diskMb) })}</div> : null}
                  </td>
                  <td style={{ whiteSpace: "nowrap" }}>
                    {m.status === "running" && m.runningSince !== null ? <div>{t("usage.running_for", { minutes: String(minutesBetween(m.runningSince, p.now)) })}</div> : null}
                    {m.runningSecondsPeriod !== null ? <div>{t("usage.period", { minutes: String(Math.floor(m.runningSecondsPeriod / 60)) })}</div> : null}
                    {m.status === "paused" && m.pausedHourlyRateUsd !== null ? (
                      <div className="muted">{t("usage.paused_rate", { rate: usd(m.pausedHourlyRateUsd) })}</div>
                    ) : m.hourlyRateUsd !== null ? (
                      <div className="muted">{t("usage.rate", { rate: usd(m.hourlyRateUsd) })}</div>
                    ) : null}
                    {cost !== null ? <div className="muted">{t("usage.run_cost", { usd: usd(cost) })}</div> : null}
                  </td>
                  <td>
                    <div style={{ display: "flex", flexWrap: "wrap", gap: 6 }}>
                      {canStart(m) ? button({ kind: "start", machine: m }, "action.start") : null}
                      {canPause(m) ? button({ kind: "pause", machine: m }, "action.pause") : null}
                      {canResize(m) ? (
                        <button disabled={disabled} aria-expanded={resizing === m.id} onClick={() => setResizing(resizing === m.id ? null : m.id)}>
                          {t("action.resize")}
                        </button>
                      ) : null}
                      {canSnapshot(m) ? button({ kind: "snapshot", machine: m }, "action.snapshot") : null}
                      {canArchiveDelete(m) ? button({ kind: "archive_delete", machine: m }, "action.archive_delete", true) : null}
                      {canDelete(m) ? button({ kind: "delete", machine: m }, "action.delete", true) : null}
                    </div>
                    {resizing === m.id ? (
                      <div style={{ marginTop: 8 }} data-resize={m.id}>
                        {choices.length === 0 ? (
                          <span className="muted">{t("resize.none")}</span>
                        ) : (
                          <label>
                            {t("resize.pick")}{" "}
                            <select
                              value=""
                              disabled={disabled}
                              onChange={(e) => {
                                const mb = Number(e.target.value)
                                if (mb) ask({ kind: "resize", machine: m, size: { memory_mb: mb } })
                              }}
                            >
                              <option value="">{m.size.memoryMb !== null ? formatMb(m.size.memoryMb) : "—"}</option>
                              {choices.map((c) => (
                                <option key={c.memoryMb} value={c.memoryMb} disabled={c.locked}>
                                  {c.locked ? t("resize.locked", { size: formatMb(c.memoryMb) }) : formatMb(c.memoryMb)}
                                </option>
                              ))}
                            </select>
                          </label>
                        )}
                      </div>
                    ) : null}
                  </td>
                </tr>
              )
            })}
            {p.loaded && p.rows.length === 0 ? (
              <tr>
                <td colSpan={5} className="muted">
                  {t("page.empty")}
                </td>
              </tr>
            ) : null}
          </tbody>
        </table>
        {p.loading ? <p className="muted">{t("page.loading")}</p> : null}
      </div>
      {p.incomplete ? <p className="muted">{t("page.incomplete")}</p> : null}
      {p.rows.some(isTransition) || p.snapshots.some((s) => s.status === "creating" || s.status === "deleting") ? <p className="muted">{t("page.changing")}</p> : null}

      <h3>{t("snapshots.title")}</h3>
      <div className="card">
        {p.snapshots.length === 0 ? (
          <p className="muted">{t("snapshots.empty")}</p>
        ) : (
          <table>
            <tbody>
              {p.snapshots.map((s) => (
                <tr key={s.id} data-snapshot={s.id}>
                  <td>
                    {s.name ?? s.id}
                    <br />
                    <span className="muted">
                      {nameOf(s.machine)}
                      {s.createdAt !== null ? ` · ${day(s.createdAt, p.locale)}` : ""}
                      {s.sizeMb !== null ? ` · ${formatMb(s.sizeMb)}` : ""}
                    </span>
                    {s.archiveUntil !== null ? <div className="muted">{t("snapshots.archive", { date: day(s.archiveUntil, p.locale) })}</div> : null}
                  </td>
                  <td>{snapshotStatusText(p.locale, s.status)}</td>
                  <td style={{ whiteSpace: "nowrap" }}>
                    {s.status === "ready" ? button({ kind: "restore", snapshot: s }, "action.restore") : null}{" "}
                    {s.status === "ready" || s.status === "failed" ? button({ kind: "snapshot_delete", snapshot: s }, "action.snapshot_delete", true) : null}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
      </div>
      <button onClick={p.onRefresh} disabled={p.loading}>
        {t("page.refresh")}
      </button>
    </>
  )
}

/** The plan's allocation: running and saved machines against their limits, VM hours, the spending cap. */
function PlanCard({ plan, error, locale }: { plan: PlanView | null; error: string | null; locale: Locale }) {
  const t = (k: Parameters<typeof machinesText>[1], v?: Record<string, string>) => machinesText(locale, k, v)
  if (error) return <p className="error">{t("plan.error", { error })}</p>
  if (!plan) return null
  const meter = (used: number, max: number) => (
    <span>
      <strong>{used}</strong> / {max}
      <span
        aria-hidden
        style={{ display: "inline-block", verticalAlign: "middle", marginLeft: 8, width: 80, height: 6, borderRadius: 3, background: "var(--line)", overflow: "hidden" }}
      >
        <span style={{ display: "block", height: "100%", width: `${max > 0 ? Math.min(100, (used / max) * 100) : 0}%`, background: used >= max ? "var(--bad)" : "var(--accent)" }} />
      </span>
    </span>
  )
  const cap = plan.spendCap
  return (
    <div className="card" data-plan={plan.planId}>
      <div style={{ display: "flex", justifyContent: "space-between", flexWrap: "wrap", gap: 8 }}>
        <strong>{t("plan.name", { plan: plan.planId })}</strong>
        <span>
          {plan.upgradePlan ? (
            <>
              <Link to="/billing" search={keepTeam}>
                {t("plan.upgrade")}
              </Link>
              {" · "}
            </>
          ) : null}
          <Link to="/billing" search={keepTeam}>
            {t("plan.billing")}
          </Link>
        </span>
      </div>
      <table style={{ marginTop: 8 }}>
        <tbody>
          <tr>
            <td>{t("plan.active")}</td>
            <td>{meter(plan.active, plan.maxActive)}</td>
          </tr>
          <tr>
            <td>{t("plan.saved")}</td>
            <td>{meter(plan.saved, plan.maxSaved)}</td>
          </tr>
          {plan.vmHoursIncluded !== null || plan.vmHoursUsed !== null ? (
            <tr>
              <td>{t("plan.hours")}</td>
              <td>
                {plan.vmHoursUsed !== null && plan.vmHoursIncluded !== null ? (
                  meter(Math.round(plan.vmHoursUsed), plan.vmHoursIncluded)
                ) : plan.vmHoursUsed !== null ? (
                  <strong>{Math.round(plan.vmHoursUsed)} h</strong>
                ) : (
                  <span className="muted">{t("plan.hours_unknown", { included: String(plan.vmHoursIncluded) })}</span>
                )}
                {plan.vmHoursUsedByYou !== null ? <div className="muted">{t("plan.hours_by_you", { hours: String(Math.round(plan.vmHoursUsedByYou)) })}</div> : null}
              </td>
            </tr>
          ) : null}
          {cap ? (
            <tr>
              <td>{t("plan.cap")}</td>
              <td>
                {cap.capUsd === null ? (
                  t("plan.cap_none")
                ) : (
                  <>
                    ${usd(cap.spentUsd ?? 0)} / ${usd(cap.capUsd)}
                  </>
                )}
                {cap.state === "near" ? <div className="muted">{t("plan.cap_near")}</div> : null}
                {cap.state === "at_cap" && cap.pauseAt !== null ? <div className="error">{t("plan.cap_at", { date: day(cap.pauseAt, locale) })}</div> : null}
              </td>
            </tr>
          ) : null}
        </tbody>
      </table>
      {plan.periodEnd !== null ? <p className="muted">{t("plan.period_end", { date: day(plan.periodEnd, locale) })}</p> : null}
    </div>
  )
}
