// Settings > Accounts > Billing: what the plan includes and how much of it is used, as two rows a person reads at
// a glance. "Model usage" is one bar, the window closest to its limit, with the data tier it counts ("ZDR" or
// "Non-ZDR") and when it resets. "Cloud machine time" is one bar, used of included. Credits and machine minutes
// bought on top of the plan show as a short value on their row, only when there is a balance. Everything else (the
// other windows, the other meters, a team's seats and members) is under Details. Nothing is bought here: Manage
// subscription opens the billing page on cmux.com, which sells the plans and the packs.
//
// Everything drawn is the account's own answer (`GET /v1/account/usage` of the Cloud control plane,
// cloud-ts/packages/protocol/src/ext/pricing.ts `AccountUsage`, carried on the billing summary as `account_usage`):
// this file has no plan's number, multiple, price or pack of its own.
import { Fragment, useMemo, type ReactNode } from "react";
import { intl } from "../../../ui/intl";
import "../paneStrings";
import { useT } from "../../../agent-session/acpmux/i18n";
import { useCardWindow, windowGap } from "../cardWindow";
import type { AccountUsage, AccountUsageBar } from "../ops";
import { locale, t } from "../strings";

const whole = (value: number) => intl.NumberFormat(locale(), { maximumFractionDigits: 0 }).format(value);

/** The model bars only: machine meters are the card's own rows. */
const isModelBar = (bar: AccountUsageBar) => bar.kind === "inference_zdr" || bar.kind === "inference_retained";
const share = (bar: AccountUsageBar) => (bar.limit > 0 ? Math.max(0, Math.min(1, bar.used / bar.limit)) : 1);

function windowWords(bar: AccountUsageBar): string {
  if (bar.window_hours === undefined) return t("settingsPage.billing.inference.month");
  if (bar.window_hours === 168) return t("settingsPage.billing.inference.week");
  return t("settingsPage.billing.inference.hours", whole(bar.window_hours));
}

/** One usage row, in the card's own meter look: a name with a quiet note, the figure, the bar, one line under it. */
export function UsageRow({
  title,
  tag,
  figure,
  fraction,
  state,
  note,
  extra,
  nested = false,
  attrs,
}: {
  title: string;
  /** A quiet note beside the name ("ZDR · this month"). */
  tag?: string;
  figure: string;
  /** 0 to 1; null draws no bar. */
  fraction: number | null;
  state: "ok" | "near" | "over";
  note: string;
  /** A short value at the end of the note's line ("640 extra credits"). */
  extra?: ReactNode;
  /** Inside Details: not a row of the card. */
  nested?: boolean;
  attrs?: Record<string, string | number>;
}) {
  return (
    <div className={`${nested ? "" : "row "}flex flex-col gap-1.5`} {...attrs}>
      <div className="flex items-baseline justify-between gap-4">
        <span className="min-w-0">
          {title}
          {tag && (
            <span className="row-help m-0 ps-2" data-usage-tag="">
              {tag}
            </span>
          )}
        </span>
        <span className="flex-none tabular-nums" data-usage-figure="">
          {figure}
        </span>
      </div>
      {fraction !== null && (
        <div
          className="h-1.5 overflow-hidden rounded-sm bg-input"
          role="meter"
          aria-label={title}
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={Math.round(fraction * 100)}
          aria-valuetext={figure}
        >
          <div
            className={
              state === "over"
                ? "h-full rounded-sm bg-[var(--danger)]"
                : state === "near"
                  ? "h-full rounded-sm bg-[var(--warning)]"
                  : "h-full rounded-sm bg-[var(--accent)]"
            }
            style={{ width: `${fraction * 100}%` }}
          />
        </div>
      )}
      <div className="flex items-baseline justify-between gap-4">
        <p className={state === "over" ? "row-error m-0" : "row-help m-0"} data-usage-note="">
          {note}
        </p>
        {extra}
      </div>
    </div>
  );
}

type Member = NonNullable<AccountUsageBar["member"]>;

/** One member row: a line of help text, and the 4 px above it on every row but the first. */
const MEMBER_ROW_ESTIMATE = 22;

/** A team admin's members, each with their own model usage this month. A team has as many members as it
 * has seats, with no cap, so only the rows near the page's viewport mount (cardWindow.ts, as Keys and the
 * Environment vault do); with no scroller (a gallery) every row draws. */
function MemberRows({
  members,
  memberBars,
  percentOf,
  tierOf,
}: {
  members: Member[];
  memberBars: AccountUsageBar[];
  percentOf(bar: AccountUsageBar): string;
  tierOf(bar: AccountUsageBar): string;
}) {
  const keys = useMemo(() => members.map((member) => member.id), [members]);
  // The first row has no space above it: a kind of its own, so its height stands for no other row.
  const rowWindow = useCardWindow(keys, MEMBER_ROW_ESTIMATE, (index) => (index === 0 ? "first" : ""));
  const { items: windowRows } = rowWindow;
  return (
    <div
      ref={rowWindow.list}
      style={{ paddingBottom: rowWindow.padBottom }}
      onFocus={rowWindow.onFocus}
      onBlur={rowWindow.onBlur}
    >
      {windowRows.map(({ index, key, gap }) => {
        const member = members[index]!;
        return (
          <Fragment key={key}>
            {windowGap(gap)}
            <div
              ref={rowWindow.measure}
              data-index={index}
              className={`flex items-baseline justify-between gap-4${index > 0 ? " pt-1" : ""}`}
              data-billing-member={member.id}
            >
              <span className="row-help m-0 min-w-0 truncate">{member.name}</span>
              <span className="row-help m-0 tabular-nums">
                {memberBars
                  .filter((bar) => bar.member!.id === member.id && bar.window_hours === undefined)
                  .map((bar) => `${tierOf(bar)} ${percentOf(bar)}`)
                  .join(" · ")}
              </span>
            </div>
          </Fragment>
        );
      })}
    </div>
  );
}

/** The one credit balance: the backend's, or the sum of an older backend's wallets (the soonest expiry). */
function creditBalance(usage: AccountUsage): { balance: number; canBuy: boolean; expiresAt: number | null } {
  const said = usage.credits;
  if (!Array.isArray(said))
    return { balance: said.balance, canBuy: said.can_buy !== false, expiresAt: said.expires_at ?? null };
  const expiries = said.flatMap((wallet) => (wallet.balance > 0 && wallet.expires_at ? [wallet.expires_at] : []));
  return {
    balance: said.reduce((sum, wallet) => sum + wallet.balance, 0),
    canBuy: true,
    expiresAt: expiries.length > 0 ? Math.min(...expiries) : null,
  };
}

/** The reader's own model bars of the data tier their calls count against now. */
function ownBars(usage: AccountUsage): AccountUsageBar[] {
  const own = usage.bars.filter((bar) => isModelBar(bar) && !bar.member);
  const kind = usage.retained.active ? "inference_retained" : "inference_zdr";
  const mine = own.filter((bar) => bar.kind === kind);
  return mine.length > 0 ? mine : own;
}

function useModelWords() {
  const p = useT();
  const percentOf = (bar: AccountUsageBar) =>
    intl.NumberFormat(locale(), { style: "percent", maximumFractionDigits: 0 }).format(share(bar));
  const tierOf = (bar: AccountUsageBar) =>
    p(
      bar.kind === "inference_zdr" ? "cloudIncluded.settings.billingTagZdr" : "cloudIncluded.settings.billingTagShared",
    );
  const row = (bar: AccountUsageBar, extra?: ReactNode, nested = false) => {
    const fraction = share(bar);
    return (
      <UsageRow
        key={`${bar.kind}:${bar.window_hours ?? "month"}`}
        title={p("cloudIncluded.settings.billingModelUsage")}
        tag={`${tierOf(bar)} · ${windowWords(bar)}`}
        figure={t("settingsPage.billing.inference.percentUsed", percentOf(bar))}
        fraction={fraction}
        state={fraction >= 1 ? "over" : fraction >= 0.8 ? "near" : "ok"}
        note={
          bar.resets_at === null
            ? t("settingsPage.billing.inference.rolling")
            : t(
                "settingsPage.billing.inference.resets",
                intl
                  .DateTimeFormat(locale(), { dateStyle: "medium", timeStyle: "short" })
                  .format(new Date(bar.resets_at)),
              )
        }
        extra={extra}
        nested={nested}
        attrs={{
          "data-inference-bar": bar.kind,
          "data-inference-window": bar.window_hours ?? "month",
          "data-inference-scope": bar.scope,
        }}
      />
    );
  };
  return { p, percentOf, tierOf, row };
}

/** "Model usage": the one window closest to its limit, and the credits bought on top where there are any. */
export function BillingModelUsage({ usage }: { usage: AccountUsage }) {
  const { p, row } = useModelWords();
  const bars = ownBars(usage);
  if (bars.length === 0) return null;
  const closest = bars.reduce((most, bar) => (share(bar) > share(most) ? bar : most));
  const credits = creditBalance(usage);
  return row(
    closest,
    credits.balance > 0 ? (
      <span className="row-help m-0 flex-none tabular-nums" data-credits-balance="">
        {p("cloudIncluded.settings.billingExtraCredits", { credits: whole(credits.balance) })}
      </span>
    ) : undefined,
  );
}

/** The machine minutes bought on top of the plan, for the machine time row; nothing with no balance. */
export function BillingExtraMinutes({ usage }: { usage: AccountUsage }) {
  const p = useT();
  const minutes = usage.machine_credits?.minutes ?? 0;
  if (minutes <= 0) return null;
  return (
    <span className="row-help m-0 flex-none tabular-nums" data-machine-credits-balance="">
      {p("cloudIncluded.settings.billingExtraMinutes", { minutes: whole(minutes) })}
    </span>
  );
}

/** Whether Details has anything of the account's usage to show. */
export function hasUsageDetails(usage: AccountUsage): boolean {
  return (
    ownBars(usage).length > 1 ||
    (usage.plan.per_seat && !!usage.seats) ||
    usage.bars.some((bar) => isModelBar(bar) && bar.member)
  );
}

/** Under Details: every window of the reader's model usage, and a per-seat plan's seats, pooled machine time and,
 * for an admin, each member's own model usage. Seats are changed on the billing page. */
export function BillingUsageDetails({ usage }: { usage: AccountUsage }) {
  const { p, percentOf, tierOf, row } = useModelWords();
  const bars = ownBars(usage);
  const memberBars = usage.bars.filter((bar) => isModelBar(bar) && bar.member);
  const members = [...new Map(memberBars.map((bar) => [bar.member!.id, bar.member!])).values()];
  const pooled = usage.plan.per_seat
    ? usage.bars.filter((bar) => bar.kind === "machine_minutes" && bar.scope === "team")
    : [];
  return (
    <>
      {bars.length > 1 && bars.map((bar) => row(bar, undefined, true))}
      {usage.plan.per_seat && usage.seats && (
        <div className="flex items-baseline justify-between gap-4" data-billing-seats="">
          <span>{p("cloudIncluded.settings.billingTeam")}</span>
          <span className="row-help m-0 tabular-nums" data-seats-figure="">
            {p("cloudIncluded.settings.billingSeats", {
              used: whole(usage.seats.used),
              total: whole(usage.seats.total),
            })}
          </span>
        </div>
      )}
      {pooled.map((bar) => (
        <div className="flex items-baseline justify-between gap-4" key="pooled" data-billing-pooled="">
          <span>{p("cloudIncluded.settings.billingPooled")}</span>
          <span className="row-help m-0 tabular-nums" data-pooled-figure="">
            {p("cloudIncluded.settings.billingPooledUsed", { used: whole(bar.used), limit: whole(bar.limit) })}
          </span>
        </div>
      ))}
      {members.length > 0 && (
        <div className="flex flex-col gap-1" data-billing-members="">
          <span>{p("cloudIncluded.settings.billingMembers")}</span>
          <MemberRows members={members} memberBars={memberBars} percentOf={percentOf} tierOf={tierOf} />
        </div>
      )}
    </>
  );
}
