import { createFileRoute } from "@tanstack/react-router"
import { useLocale } from "../lib/approval-strings"
import { machinesErrorText } from "../lib/machines-strings"
import { MACHINES_STATE_NAMES, MACHINES_STATES, PREVIEW_NOW } from "./-machines-fixtures"
import { MachinesView } from "./-machines-view"

/**
 * The Machines control panel's gallery: every sample state, sample data only (no sign-in, no Cloud
 * service calls). Not served on the production console.
 *   /preview/machines?state=pro|at_cap|resize|confirm|error|empty
 */
export const Route = createFileRoute("/preview/machines")({
  validateSearch: (s: Record<string, unknown>) => ({ state: typeof s.state === "string" ? s.state : undefined }),
  component: Preview
})

const PRODUCTION_HOST = "console.cmux.dev"

function Preview() {
  const { state } = Route.useSearch()
  const locale = useLocale()
  if (typeof location !== "undefined" && location.hostname === PRODUCTION_HOST) return <p className="muted">Not available here.</p>
  const states = state && MACHINES_STATES[state] ? [state] : MACHINES_STATE_NAMES
  return (
    <div>
      {states.map((s) => {
        const d = MACHINES_STATES[s]!
        return (
          <section key={s} data-state={s} style={{ marginBottom: 48 }}>
            <p className="muted mono">
              {s}: {d.note}
            </p>
            <MachinesView
              locale={locale}
              now={PREVIEW_NOW}
              rows={d.rows}
              snapshots={d.snapshots}
              plan={d.plan}
              planError={null}
              listError={null}
              loading={false}
              loaded
              incomplete={false}
              failure={d.failure ? machinesErrorText(locale, d.failure) : null}
              notice={d.notice ?? null}
              busy={null}
              initialResize={d.resizeOpen}
              initialConfirm={d.confirm === "delete" && d.rows[0] ? { kind: "delete", machine: d.rows[0] } : undefined}
              onAction={() => {}}
              onRefresh={() => {}}
            />
          </section>
        )
      })}
    </div>
  )
}
