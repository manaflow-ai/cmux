import { Term } from "./Term";
import { formatMs, formatPct, topTools, turnLabel } from "./model";
import { useStrings } from "./strings";
import type { TurnRow } from "./types";

/** One row per traced turn; a click opens that turn's prompt. */
export function TimelineView({ turns, onPick }: { turns: TurnRow[]; onPick: (key: string) => void }) {
  const s = useStrings();
  if (turns.length === 0) return <p className="muted">{s.t("timeline.empty")}</p>;
  const longest = Math.max(1, ...turns.map((t) => t.ms ?? 0));
  return (
    <section className="timeline" aria-label={s.t("tab.timeline")}>
      <table>
        <thead>
          <tr>
            <th>
              <Term id="turn">{s.t("term.turn")}</Term>
            </th>
            <th>{s.t("timeline.took")}</th>
            <th>
              <Term id="settle">{s.t("term.settleWait")}</Term>
            </th>
            <th>
              <Term id="cache">{s.t("term.cacheHit")}</Term>
            </th>
            <th>{s.t("timeline.tools")}</th>
            <th>{s.t("timeline.harnessModel")}</th>
            <th>
              <Term id="compactor">{s.t("nodesBuilt")}</Term>
            </th>
            <th>{s.t("timeline.status")}</th>
          </tr>
        </thead>
        <tbody>
          {[...turns].reverse().map((t) => (
            <tr key={t.turn} onClick={() => onPick(t.turn)}>
              <td>
                <button className="link" onClick={() => onPick(t.turn)}>
                  {turnLabel(t, s.language)}
                </button>
              </td>
              <td>
                <span className="latency" style={{ width: `${(60 * (t.ms ?? 0)) / longest}px` }} /> {formatMs(t.ms)}
              </td>
              <td>{formatMs(t.settle_ms)}</td>
              <td>{formatPct(t.hit_rate)}</td>
              <td title={JSON.stringify(t.tool_names ?? {})}>
                {t.tools ?? 0} {t.tools ? `(${topTools(t.tool_names)})` : ""}
              </td>
              <td>
                {t.harness ?? "–"}
                {t.model ? ` · ${t.model}` : ""}
              </td>
              <td title={s.t("timeline.nodesTitle")}>
                {t.nodes_before ?? 0} / {t.nodes_during ?? 0}
              </td>
              <td className={t.status === "ok" ? "" : "warn"}>
                {t.status ?? s.t("turnStatus.running")}
                {t.error ? `: ${t.error}` : ""}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </section>
  );
}
