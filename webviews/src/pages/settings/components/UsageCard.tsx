// Settings > Usage, on for everyone (Leo, 2026-12-10: "the bottom left i wanted the usage as an option, and
// usage data in settings. we can prob do something relateively simple barebones for now"): each signed-in
// Claude and Codex account with its plan limits, one row per window (5-hour, Weekly, Weekly · Opus): the
// share used as a thin bar and a percent, and when it resets. The information design follows T3 Code's usage
// panel; the look is the Billing card's.
// The data is acpmux's `_acpmux/accounts/usage` (acpmux server/accounts/summary.rs labels, orders and picks
// every window), passed through by the app as `cmux.settings.usage.summary`; this card only draws it. An older
// daemon (or none) answers `unavailable`: one plain line, no error. Reads on mount, Refresh and window focus;
// never on a timer.
import { useEffect } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import "../paneStrings";
import { useT } from "../../../agent-session/acpmux/i18n";
import { planPercent, planResetLabel } from "../../../agent-session/acpmux/usageLimits";
import { useStore } from "../context";
import { planName } from "../harnesses";
import type { UsageAccount, UsageSummary, UsageWindow } from "../ops";
import { settingsKeys } from "../queries";
import { locale, t } from "../strings";

const USAGE_KEY = [...settingsKeys.all, "usage"] as const;

export function UsageCard() {
  const store = useStore();
  const query = useQuery(
    {
      queryKey: USAGE_KEY,
      queryFn: async () => {
        const reply = await store.usageSummary();
        if (!reply.ok) throw new Error(reply.error.code);
        return reply.value;
      },
      staleTime: 30_000,
      retry: false,
    },
    store.queryClient,
  );
  const refetch = query.refetch;
  useEffect(() => {
    const focused = () => {
      if (document.visibilityState === "visible") void refetch();
    };
    window.addEventListener("focus", focused);
    document.addEventListener("visibilitychange", focused);
    return () => {
      window.removeEventListener("focus", focused);
      document.removeEventListener("visibilitychange", focused);
    };
  }, [refetch]);
  return (
    <UsageCardView
      data={query.data ?? null}
      loading={query.isFetching}
      error={query.isError}
      onRefresh={() => void refetch()}
    />
  );
}

export type UsageCardViewProps = {
  data: UsageSummary | null;
  loading?: boolean;
  error?: boolean;
  onRefresh(): void;
  /** Unix milliseconds the times are worded against (tests and the gallery pin it). */
  now?: number;
};

/** The bar's tone: neutral, the warning tone from 80%, danger from 95%. */
export function usageTone(usedPercent: number): "ok" | "near" | "over" {
  return usedPercent >= 95 ? "over" : usedPercent >= 80 ? "near" : "ok";
}

function checkedWords(checkedAt: number, now: number): string {
  const seconds = Math.round(checkedAt - now / 1000);
  const format = intl.RelativeTimeFormat(locale(), { numeric: "auto" });
  const ago =
    Math.abs(seconds) < 60
      ? format.format(0, "second")
      : Math.abs(seconds) < 3600
        ? format.format(Math.round(seconds / 60), "minute")
        : Math.abs(seconds) < 86_400
          ? format.format(Math.round(seconds / 3600), "hour")
          : format.format(Math.round(seconds / 86_400), "day");
  return t("settingsPage.usage.checked", ago);
}

function WindowRow({ account, window, now }: { account: UsageAccount; window: UsageWindow; now: number }) {
  const p = useT();
  const used = planPercent(window.usedPercent);
  const figure = intl.NumberFormat(locale(), { style: "percent", maximumFractionDigits: 0 }).format(used / 100);
  const tone = usageTone(window.usedPercent);
  const resets = planResetLabel(window, p, now, locale());
  const title = `${account.provider} ${window.label}`;
  return (
    <div className="flex flex-col gap-1" data-usage-window={window.id} data-usage-tone={tone}>
      <div className="flex items-baseline justify-between gap-4">
        <span className="min-w-0">{window.label}</span>
        <span className="flex-none tabular-nums" data-usage-percent="">
          {figure}
        </span>
      </div>
      <div
        className="h-1 overflow-hidden rounded-sm bg-input"
        role="meter"
        aria-label={title}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={used}
        aria-valuetext={figure}
      >
        <div
          className={
            tone === "over"
              ? "h-full rounded-sm bg-[var(--danger)]"
              : tone === "near"
                ? "h-full rounded-sm bg-[var(--warning)]"
                : "h-full rounded-sm bg-muted"
          }
          style={{ width: `${Math.min(100, Math.max(0, window.usedPercent))}%` }}
        />
      </div>
      {resets && (
        <p className="row-help m-0" data-usage-resets="">
          {resets}
        </p>
      )}
    </div>
  );
}

function AccountRow({ account, showDefault, now }: { account: UsageAccount; showDefault: boolean; now: number }) {
  const plan = planName(account.family, account.plan);
  const who = account.email ?? account.name;
  return (
    <div className="row flex flex-col gap-3" data-usage-account={account.id} data-usage-state={account.state}>
      <div className="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
        <span data-usage-provider="">{account.provider}</span>
        {who && (
          <span className="row-help m-0 min-w-0 truncate" data-usage-who="">
            {who}
          </span>
        )}
        {plan && (
          <span className="row-help m-0 rounded-sm border border-[var(--border)] px-1.5" data-usage-plan="">
            {plan}
          </span>
        )}
        {showDefault && account.default && (
          <span className="row-help m-0" data-usage-default="">
            {t("settingsPage.usage.default")}
          </span>
        )}
      </div>
      {account.state === "ok" && account.windows.length > 0 ? (
        account.windows.map((window) => <WindowRow key={window.id} account={account} window={window} now={now} />)
      ) : (
        <p className="row-help m-0" data-usage-note="">
          {account.note ?? t("settingsPage.usage.noLimits")}
        </p>
      )}
    </div>
  );
}

/** The card itself: a dumb renderer of the summary (the gallery draws it with fixtures). */
export function UsageCardView({
  data,
  loading = false,
  error = false,
  onRefresh,
  now = Date.now(),
}: UsageCardViewProps) {
  const header = (
    <h3 className="group-title" id="usage-card-title">
      {t("settingsPage.usage.title")}
    </h3>
  );
  const families = new Map<string, number>();
  for (const account of data?.accounts ?? []) families.set(account.family, (families.get(account.family) ?? 0) + 1);
  return (
    <section className="group" data-card="usage" aria-labelledby="usage-card-title" aria-busy={loading}>
      {header}
      <div className="rows">
        {error && !data ? (
          <div className="row settings-error-row" data-usage-failed="">
            <p className="row-error" role="alert">
              {t("settingsPage.usage.loadFailed")}
            </p>
          </div>
        ) : !data ? (
          <div className="row">
            <p className="row-help m-0" data-usage-loading="">
              {t("settingsPage.usage.loading")}
            </p>
          </div>
        ) : data.accounts.length === 0 ? (
          <div className="row">
            <p className="row-help m-0" data-usage-empty={data.unavailable ? "unavailable" : "none"}>
              {data.unavailable ? t("settingsPage.usage.unavailable") : t("settingsPage.usage.empty")}
            </p>
          </div>
        ) : (
          data.accounts.map((account) => (
            <AccountRow
              key={account.id}
              account={account}
              showDefault={(families.get(account.family) ?? 0) > 1}
              now={now}
            />
          ))
        )}
        {(data || error) && (
          <div className="row">
            <div className="flex items-center justify-between gap-4">
              {data && typeof data.checkedAt === "number" && data.accounts.length > 0 ? (
                <span className="row-help" data-usage-checked="">
                  {checkedWords(data.checkedAt, now)}
                </span>
              ) : (
                <span />
              )}
              <Button size="sm" variant="subtle" disabled={loading} onClick={onRefresh} data-usage-refresh="">
                {t("settingsPage.usage.refresh")}
              </Button>
            </div>
          </div>
        )}
      </div>
    </section>
  );
}
