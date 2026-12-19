// l10n-allow-file: the overview labels are intentionally short UI copy while the settings catalog catches up.
import type { AcpmuxUsageLimits } from "../../../agent-session/acpmux/model";
import { timeLeft, type UsageWindow } from "../../shared/accountUsage";
import { ModelProviderMark } from "./ModelProviderMark";
import type { ProviderStack, StackItem } from "./modelStacks";
import { t } from "../strings";

type UsageEntry = {
  stack: ProviderStack;
  id: string;
  name: string;
  email?: string | null;
  usage?: AcpmuxUsageLimits | null;
};

function signedIn(item: StackItem): boolean {
  if (item.mergedSignedIn !== undefined) return item.mergedSignedIn;
  return item.kind === "connection" ? item.connection.signedIn : item.account.signedIn;
}

function entryFor(stack: ProviderStack, item: StackItem): UsageEntry | null {
  if (!signedIn(item)) return null;
  if (item.kind === "connection") {
    return {
      stack,
      id: item.connection.id,
      name: item.harnessAccount?.name ?? item.connection.label,
      email: item.harnessAccount?.email ?? item.connection.email,
      usage: item.usage,
    };
  }
  return {
    stack,
    id: item.account.id,
    name: item.account.name,
    email: item.account.email,
    usage: item.usage,
  };
}

function weeklyWindow(usage: AcpmuxUsageLimits | null | undefined, nowSeconds: number): UsageWindow | null {
  const window = usage?.windows.find((candidate) => candidate.id === "weekly");
  if (!window) return null;
  const passed = window.resetsAt !== undefined && window.resetsAt <= nowSeconds;
  return {
    ...window,
    usedPercent: passed ? 0 : Math.round(Math.min(100, Math.max(0, window.usedPercent))),
  };
}

export function ProviderUsageOverview({ stacks, nowMs }: { stacks: readonly ProviderStack[]; nowMs: number }) {
  const nowSeconds = Math.floor(nowMs / 1000);
  const entries = stacks.flatMap(
    (stack) => stack.items.map((item) => entryFor(stack, item)).filter(Boolean) as UsageEntry[],
  );
  if (!entries.length) return null;

  return (
    <section className="models-usage-overview" data-models-usage-overview aria-labelledby="models-usage-overview-title">
      <div className="models-usage-overview-header">
        <div>
          <h2 id="models-usage-overview-title" className="models-usage-overview-title">
            Weekly usage
          </h2>
          <p className="models-usage-overview-subtitle">Across connected providers</p>
        </div>
        <span className="models-usage-overview-count">
          {entries.length} account{entries.length === 1 ? "" : "s"}
        </span>
      </div>
      <div className="models-usage-overview-list">
        {entries.map((entry) => {
          const weekly = weeklyWindow(entry.usage, nowSeconds);
          const reset = weekly?.resetsAt === undefined ? undefined : timeLeft(weekly.resetsAt, nowSeconds);
          const used = weekly?.usedPercent ?? 0;
          const tone = used >= 90 ? "critical" : used >= 80 ? "warn" : "normal";
          return (
            <div
              className="models-usage-overview-row"
              data-models-usage-account={entry.id}
              key={`${entry.stack.id}:${entry.id}`}
            >
              <div className="models-usage-overview-account">
                <ModelProviderMark mark={entry.stack.mark} />
                <div className="models-usage-overview-account-copy">
                  <strong>{entry.stack.name}</strong>
                  <span>
                    {entry.name}
                    {entry.email && entry.email.toLowerCase() !== entry.name.toLowerCase() ? ` · ${entry.email}` : ""}
                  </span>
                </div>
              </div>
              {weekly ? (
                <div className="models-usage-overview-meter" data-tone={tone}>
                  <div className="models-usage-overview-meter-head">
                    <span>
                      {t("settingsWindow.models.usage.weekly")}
                      {reset ? ` · ${reset}` : ""}
                    </span>
                    <span>{used}%</span>
                  </div>
                  <div className="models-usage-overview-bar" aria-hidden="true">
                    <span style={{ inlineSize: `${used}%` }} />
                  </div>
                </div>
              ) : (
                <span className="models-usage-overview-unavailable">Usage unavailable</span>
              )}
            </div>
          );
        })}
      </div>
    </section>
  );
}
