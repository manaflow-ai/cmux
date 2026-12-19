import type { CSSProperties } from "react";
import { VirtualList } from "../../../ui/VirtualList";
import { resolveAccountLabel, stackAccountLabel, useAccountLabels } from "../../shared/accountLabels";
import { timeLeft, usageCells, type UsageWindow } from "../../shared/accountUsage";
import { t } from "../strings";
import { ModelProviderMark } from "./ModelProviderMark";
import { stackItemSignedIn, type ProviderStack, type StackItem } from "./modelStacks";

// usageCells fills an omitted meter with zero. Here we need to distinguish a missing
// week from an unused one. A model-specific window is not the whole account's quota.
function weeklyUsage(windows: readonly UsageWindow[] = [], now: number) {
  const plan = windows.filter((w) => !w.group && !w.id.includes("_") && Number.isFinite(w.usedPercent));
  const week = plan.find((w) => w.id === "weekly") ?? plan.find((w) => w.windowMins === 10080);
  return week && usageCells([{ ...week, id: "weekly" }], now).find((cell) => cell.id === "weekly");
}

function accountLabel(item: StackItem, number: number, labels: Record<string, string>) {
  const account = item.kind === "connection" ? item.connection : item.account;
  const email = account.email ?? (item.kind === "connection" ? item.harnessAccount?.email : null);
  const name = item.kind === "connection" ? item.connection.label : item.account.name;
  const suffix = email && item.kind === "connection" && item.connection.kind === "chatgpt-plan" ? ` (${email})` : "";
  const raw = suffix && name.endsWith(suffix) ? name.slice(0, -suffix.length) : name;
  const fallback = stackAccountLabel(account.id, raw, email, number, (n) =>
    t("settingsWindow.models.account.numbered", n),
  );
  return resolveAccountLabel(account.id, fallback, labels);
}

const INLINE_ROWS = 6;

export function ProviderUsageOverview({
  stacks,
  nowMs,
  loading,
}: {
  stacks: readonly ProviderStack[];
  nowMs: number;
  loading: boolean;
}) {
  const labels = useAccountLabels();
  const now = Math.floor(nowMs / 1000);
  const entries = stacks.flatMap((stack) =>
    stack.items.flatMap((item, index) => {
      if (!stackItemSignedIn(item)) return [];
      const id = item.kind === "connection" ? item.connection.id : item.account.id;
      return [{ stack, item, id, number: index + 1, key: `${stack.id}:${item.kind}:${id}` }];
    }),
  );
  if (!entries.length) return null;

  const title = t("settingsWindow.models.usage.overview");
  const renderRow = (index: number, style?: CSSProperties, measure?: (element: Element | null) => void) => {
    const { stack, item, id, number, key } = entries[index]!;
    const weekly = weeklyUsage(item.usage?.windows, now);
    return (
      <div
        key={key}
        ref={measure}
        style={style}
        data-index={index}
        role="listitem"
        aria-posinset={index + 1}
        aria-setsize={entries.length}
        className="models-usage-overview-row"
        data-models-usage-account={id}
      >
        <div className="models-usage-overview-account">
          <ModelProviderMark mark={stack.mark} />
          <div className="models-usage-overview-account-copy">
            <strong>{stack.name}</strong>
            <span>{accountLabel(item, number, labels)}</span>
          </div>
        </div>
        {weekly ? (
          <span className="models-usage-cell" data-tone={weekly.tone}>
            <span className="models-usage-head">
              <span className="models-usage-name">
                {weekly.resetsAt === undefined
                  ? t("settingsWindow.models.usage.weekly")
                  : t("settingsWindow.models.usage.resetsIn", timeLeft(weekly.resetsAt, now))}
              </span>
              <span className="models-usage-value">{weekly.used}%</span>
            </span>
            <span className="models-usage-bar" aria-hidden="true">
              <span className="models-usage-bar-fill" style={{ inlineSize: `${weekly.used}%` }} />
            </span>
          </span>
        ) : (
          <span className="models-usage-overview-unavailable">
            {loading ? t("page.loading") : t("settingsWindow.models.usage.unavailable")}
          </span>
        )}
      </div>
    );
  };
  return (
    <section className="models-usage-overview" data-models-usage-overview aria-label={title}>
      <h2 className="models-usage-overview-title">{title}</h2>
      {entries.length <= INLINE_ROWS ? (
        <div role="list">{entries.slice(0, INLINE_ROWS).map((_, i) => renderRow(i))}</div>
      ) : (
        <VirtualList
          role="list"
          label={title}
          count={entries.length}
          scrollParent=".content"
          measureRows
          estimateSize={() => 50}
          itemKey={(i) => entries[i]!.key}
          renderRow={renderRow}
        />
      )}
    </section>
  );
}
