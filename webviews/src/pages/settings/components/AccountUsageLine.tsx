// Settings > Models: an account row's plan usage at rest, at the row's end: the 5-hour window and
// the week side by side. Each is a label line (the window's name and the time until it resets, the
// share used at the end) over a thin full-width bar. Both sit in fixed slots, so the bars line up
// down the whole list; a window an account does not report shows 0%. A bar turns amber
// from 80% used and red from 90%. Usage comes from acpmux `_acpmux/account/usage`, read when
// Settings opens. When the numbers were read is on hover, and under the bars once the reading is
// a few minutes old (OLD_READING_MS), so numbers from an earlier read never pass for current ones.
import type { AcpmuxUsageLimits } from "../../../agent-session/acpmux/model";
import { OLD_READING_MS, readAt, readingTime, timeLeft, usageCells, type UsageWindow } from "../../shared/accountUsage";
import { locale, t } from "../strings";
import { Tooltip } from "../../../ui/Tooltip";

export function AccountUsageCells({ usage, nowMs }: { usage: AcpmuxUsageLimits | null | undefined; nowMs: number }) {
  const now = Math.floor(nowMs / 1000);
  const cells = usageCells(usage?.windows as UsageWindow[] | undefined, now);
  if (!cells.length) return null;
  const at = readAt(usage);
  const updated =
    at === undefined ? undefined : t("settingsWindow.models.usage.updated", readingTime(at, nowMs, locale()));
  const old = at !== undefined && nowMs - at >= OLD_READING_MS;
  return (
    <div className="models-usage-cells" data-old={old || undefined}>
      {cells.map((cell) => {
        const name = t(
          cell.id === "session" ? "settingsWindow.models.usage.session" : "settingsWindow.models.usage.weekly",
        );
        const reset = cell.resetsAt === undefined ? undefined : timeLeft(cell.resetsAt, now);
        const hint = [reset && t("settingsWindow.models.usage.resetsIn", reset), updated].filter(Boolean).join(" · ");
        return (
          <Tooltip key={cell.id} label={hint || undefined} disabled={!hint}>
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
      {old && <span className="models-usage-updated">{updated}</span>}
    </div>
  );
}
