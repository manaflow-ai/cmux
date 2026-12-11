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

export function AccountUsageCells({ usage, nowMs }: { usage: AcpmuxUsageLimits | null | undefined; nowMs: number }) {
  const now = Math.floor(nowMs / 1000);
  const cells = usageCells(usage?.windows as UsageWindow[] | undefined, now);
  if (!cells.length) return null;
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
