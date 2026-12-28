// Settings > Models: an account row's plan usage at rest, at the row's end: the 5-hour window and
// the week side by side. Each is a label line (the window's name and the time until it resets, the
// share used at the end) over a thin full-width bar. Both sit in fixed slots, so the bars line up
// down the whole list; a window an account does not report shows 0%. A bar turns amber
// from 80% used and red from 90%. Usage comes from acpmux `_acpmux/account/usage`, read when
// Settings opens.
import type { AcpmuxUsageLimits } from "../../../agent-session/acpmux/model";
import { timeLeft, usageCells, type UsageWindow } from "../../shared/accountUsage";
import { t } from "../strings";
import { Tooltip } from "../../../ui/Tooltip";

export function AccountUsageCells({
  usage,
  nowMs,
  pending = false,
  reserveSlot = false,
}: {
  usage: AcpmuxUsageLimits | null | undefined;
  nowMs: number;
  pending?: boolean;
  reserveSlot?: boolean;
}) {
  const now = Math.floor(nowMs / 1000);
  const cells = usageCells(usage?.windows as UsageWindow[] | undefined, now);
  if (!cells.length) {
    if (!pending && !reserveSlot) return null;
    // Reserve the exact two-column 148 px x 24 px bar geometry both while the first usage read is
    // in flight (`data-pending`) and after a read resolves with no windows (`data-empty`, hidden
    // via CSS) so clearing `pending` never collapses the slot or shifts the row.
    return (
      <div
        className="models-usage-cells"
        data-pending={pending ? "" : undefined}
        data-empty={!pending ? "" : undefined}
        aria-hidden="true"
      >
        {(["session", "weekly"] as const).map((id) => (
          <span className="models-usage-cell" key={id}>
            <span className="models-usage-head">
              <span className="models-usage-skeleton-text" />
              <span className="models-usage-skeleton-value" />
            </span>
            <span className="models-usage-bar">
              <span className="models-usage-bar-fill models-usage-bar-pending" />
            </span>
          </span>
        ))}
      </div>
    );
  }
  return (
    <div className="models-usage-cells">
      {cells.map((cell) => {
        const name = t(
          cell.id === "session" ? "settingsWindow.models.usage.session" : "settingsWindow.models.usage.weekly",
        );
        const reset = cell.resetsAt === undefined ? undefined : timeLeft(cell.resetsAt, now);
        return (
          <Tooltip
            key={cell.id}
            label={reset ? t("settingsWindow.models.usage.resetsIn", reset) : undefined}
            disabled={!reset}
          >
            <span className="models-usage-cell" data-tone={cell.tone}>
              <span className="models-usage-head">
                <span className="models-usage-name">{reset ? `${name} · ${reset}` : name}</span>
                <span className="models-usage-value">{cell.used}%</span>
              </span>
              <span className="models-usage-bar" aria-hidden="true">
                <span className="models-usage-bar-fill" style={{ inlineSize: `${cell.used}%` }} />
              </span>
            </span>
          </Tooltip>
        );
      })}
    </div>
  );
}
