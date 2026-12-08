import { Term } from "./Term";
import { formatBytes, formatMs, turnLabel } from "./model";
import { useStrings } from "./strings";
import type { Status } from "./types";

/** The brain host now: settle progress, the running turn, compactor work, failures. */
export function LiveView({ status }: { status?: Status }) {
  const s = useStrings();
  if (!status) return <p className="muted">{s.t("loading")}</p>;
  const settle = status.settle;
  return (
    <section className="live" aria-label={s.t("tab.live")}>
      <div className="card">
        <h3>
          <Term id="settle">{s.t("term.settle")}</Term>
        </h3>
        {settle ? (
          <>
            <progress max={settle.total} value={settle.built} aria-label={s.t("live.settle.progress")} />
            <p>{s.f("live.settle.waiting", settle.total, settle.built)}</p>
          </>
        ) : status.settled ? (
          <p>{s.t("live.settle.settled")}</p>
        ) : (
          <p>{s.f("live.settle.unbuilt", status.unbuilt)}</p>
        )}
      </div>
      <div className="card">
        <h3>
          <Term id="turn">{s.t("term.turn")}</Term>
        </h3>
        {status.running_turn ? (
          <p>
            {s.f(
              "live.turn.running",
              turnLabel(status.running_turn, s.language),
              status.running_turn.harness ?? "?",
              formatMs(Date.now() - status.running_turn.ts),
            )}
          </p>
        ) : (
          <p>{s.t("live.turn.none")}</p>
        )}
        {status.last_turn && (
          <p className="muted">
            {s.f(
              "live.turn.last",
              turnLabel(status.last_turn, s.language),
              status.last_turn.status ?? s.t("turnStatus.running"),
              formatMs(status.last_turn.ms),
            )}
          </p>
        )}
      </div>
      <div className="card">
        <h3>
          <Term id="compactor">{s.t("term.compactor")}</Term>
        </h3>
        <p>
          {status.busy.length
            ? s.f("live.compactor.writing", status.busy.length, status.busy.join(", "))
            : s.t("live.compactor.idle")}
        </p>
        {status.failures.length > 0 && (
          <ul className="error">
            {status.failures.map((f) => (
              <li key={f.node}>
                {f.node}: {f.error}
              </li>
            ))}
          </ul>
        )}
      </div>
      <div className="card">
        <h3>{s.t("live.memory.title")}</h3>
        <p>
          {s.f("summary.messages", status.messages)} · <Term id="node">{s.t("nodesBuilt")}</Term>: {status.nodes_built}
        </p>
        <p>
          <Term id="view">{s.t("term.viewTitle")}</Term>:{" "}
          {s.f("live.memory.viewLines", status.view_lines, formatBytes(status.view_bytes), formatBytes(status.budget))}
        </p>
        <progress max={status.budget} value={status.view_bytes} aria-label={s.t("live.memory.budget")} />
      </div>
      {(status.fatal || status.last_error) && (
        <div className="card">
          <h3>{s.t("live.lastError")}</h3>
          {status.fatal && <p className="error">{s.f("live.fatal", status.fatal)}</p>}
          {status.last_error && (
            <p className="error">
              {new Date(status.last_error.ts).toLocaleString(s.language)} ({status.last_error.ev}
              {status.last_error.node ? ` ${status.last_error.node}` : ""}): {status.last_error.error}
            </p>
          )}
        </div>
      )}
      {!status.trace_on && <p className="muted">{s.t("live.noTrace")}</p>}
    </section>
  );
}
