// Settings > Accounts > Billing > Inference & credits: the model usage a plan includes on each data tier, the
// bought credits, and the ways to get more. Everything drawn is the account's own answer (`GET /v1/account/usage`
// of the Cloud control plane, cloud-ts/packages/protocol/src/ext/pricing.ts `AccountUsage`, carried on the billing
// summary as `account_usage`): this file has no plan's number, multiple, price or pack of its own.
//
// A model quota reads as a share used with its reset time and "about N agent prompts a month", never as dollars.
// Shared-data mode is headlined by the server's multiple ("5x more included usage, free"). What is bought on top
// of a plan is two things, each with its own balance and its own packs: credits for model usage, and Cloud machine
// minutes (`machine_credits`; a backend with one balance answers none, and the page shows that one balance).
import { Fragment, useMemo } from "react";
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import { useT } from "../../../agent-session/acpmux/i18n";
import { useCardWindow, windowGap } from "../cardWindow";
import type { AccountUsage, AccountUsageBar } from "../ops";
import { locale, t } from "../strings";

export type BillingInferenceProps = {
  usage: AccountUsage;
  busy?: boolean;
  /** Opens the checkout for one pack, of credits or of machine minutes (the pack's id says which). Absent: no Buy
   * buttons. */
  onBuyCredits?(pack: string): void;
  /** A per-seat plan's Add seat and Remove (a team admin's). Absent: the seats are only said. */
  onSeats?(change: "add" | "remove"): void;
  /** Opens the shared-data mode agreement. Absent: the row only says the state. */
  onSharedData?(): void;
};

const whole = (value: number) => intl.NumberFormat(locale(), { maximumFractionDigits: 0 }).format(value);
const dollars = (value: number) =>
  intl
    .NumberFormat(locale(), { style: "currency", currency: "USD", maximumFractionDigits: value % 1 ? 2 : 0 })
    .format(value);

/** The model bars only: machine meters are the card's own rows above. */
const isModelBar = (bar: AccountUsageBar) => bar.kind === "inference_zdr" || bar.kind === "inference_retained";

function windowWords(bar: AccountUsageBar): string {
  if (bar.window_hours === undefined) return t("settingsPage.billing.inference.month");
  if (bar.window_hours === 168) return t("settingsPage.billing.inference.week");
  return t("settingsPage.billing.inference.hours", whole(bar.window_hours));
}

function ModelBar({ bar, prompts }: { bar: AccountUsageBar; prompts: number | null }) {
  // A quota of nothing is full, not empty: nothing is ever drawn as unlimited.
  const fraction = bar.limit > 0 ? Math.max(0, Math.min(1, bar.used / bar.limit)) : 1;
  const percent = intl.NumberFormat(locale(), { style: "percent", maximumFractionDigits: 0 }).format(fraction);
  const title = `${t(bar.kind === "inference_zdr" ? "settingsPage.billing.inference.zdr" : "settingsPage.billing.inference.shared")} · ${windowWords(bar)}`;
  const figure = t("settingsPage.billing.inference.percentUsed", percent);
  const resets =
    bar.resets_at === null
      ? t("settingsPage.billing.inference.rolling")
      : t(
          "settingsPage.billing.inference.resets",
          intl.DateTimeFormat(locale(), { dateStyle: "medium", timeStyle: "short" }).format(new Date(bar.resets_at)),
        );
  // The estimate is a month's: it goes with the month's bar only.
  const about =
    bar.window_hours === undefined && prompts !== null && prompts > 0
      ? ` · ${t("settingsPage.billing.inference.prompts", whole(prompts))}`
      : "";
  const over = fraction >= 1;
  return (
    <div
      className="row flex flex-col gap-1.5"
      data-inference-bar={bar.kind}
      data-inference-window={bar.window_hours ?? "month"}
      data-inference-scope={bar.scope}
    >
      <div className="flex items-baseline justify-between gap-4">
        <span>{title}</span>
        <span className="tabular-nums" data-inference-figure="">
          {figure}
        </span>
      </div>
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
            over
              ? "h-full rounded-sm bg-[var(--danger)]"
              : fraction >= 0.8
                ? "h-full rounded-sm bg-[var(--warning)]"
                : "h-full rounded-sm bg-[var(--accent)]"
          }
          style={{ width: `${fraction * 100}%` }}
        />
      </div>
      <p className={over ? "row-error m-0" : "row-help m-0"} data-inference-note="">
        {resets}
        {about}
      </p>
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
}: {
  members: Member[];
  memberBars: AccountUsageBar[];
  percentOf(bar: AccountUsageBar): string;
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
                  .map(
                    (bar) =>
                      `${t(bar.kind === "inference_zdr" ? "settingsPage.billing.inference.zdr" : "settingsPage.billing.inference.shared")} ${percentOf(bar)}`,
                  )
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

export function BillingInference({ usage, busy = false, onBuyCredits, onSharedData, onSeats }: BillingInferenceProps) {
  const p = useT();
  // The reader's own model quotas; a team admin also gets each member's (`member`), listed under the team's rows.
  const bars = usage.bars.filter((bar) => isModelBar(bar) && !bar.member);
  const memberBars = usage.bars.filter((bar) => isModelBar(bar) && bar.member);
  const members = [...new Map(memberBars.map((bar) => [bar.member!.id, bar.member!])).values()];
  const pooled = usage.plan.per_seat
    ? usage.bars.filter((bar) => bar.kind === "machine_minutes" && bar.scope === "team")
    : [];
  const credits = creditBalance(usage);
  // Machine minutes bought apart (absent: the backend has one balance), and each kind's own packs.
  const minutes = usage.machine_credits ?? undefined;
  const minutePacks = usage.packs.filter((pack) => pack.kind === "machine_minutes" && (pack.minutes ?? 0) > 0);
  const creditPacks = usage.packs.filter((pack) => pack.kind !== "machine_minutes");
  const percentOf = (bar: AccountUsageBar) =>
    intl
      .NumberFormat(locale(), { style: "percent", maximumFractionDigits: 0 })
      .format(bar.limit > 0 ? Math.max(0, Math.min(1, bar.used / bar.limit)) : 1);
  const multiple =
    usage.retained.available && usage.retained_multiplier !== null && usage.retained_multiplier > 1
      ? intl.NumberFormat(locale(), { maximumFractionDigits: 1 }).format(usage.retained_multiplier)
      : undefined;
  const top = usage.auto_top_up;
  return (
    <>
      {/* A per-seat plan (cmux NEXT Team): the seats, the machine time the team pools, and, for an admin, each
          member's own model usage. A member sees only their own meters below. */}
      {usage.plan.per_seat && usage.seats && (
        <div className="row" data-billing-seats="">
          <div className="flex items-center justify-between gap-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span className="font-semibold">{p("cloudIncluded.settings.billingTeam")}</span>
              <p className="row-help m-0" data-seats-figure="">
                {p("cloudIncluded.settings.billingSeats", {
                  used: whole(usage.seats.used),
                  total: whole(usage.seats.total),
                })}
              </p>
            </div>
            {usage.seats.can_manage && onSeats && (
              <div className="flex flex-none items-center gap-2">
                <Button size="sm" disabled={busy} data-billing-action="remove-seat" onClick={() => onSeats("remove")}>
                  {p("cloudIncluded.settings.billingRemoveSeat")}
                </Button>
                <Button size="sm" disabled={busy} data-billing-action="add-seat" onClick={() => onSeats("add")}>
                  {p("cloudIncluded.settings.billingAddSeat")}
                </Button>
              </div>
            )}
          </div>
        </div>
      )}
      {pooled.map((bar) => (
        <div className="row flex items-baseline justify-between gap-4" key="pooled" data-billing-pooled="">
          <span>{p("cloudIncluded.settings.billingPooled")}</span>
          <span className="tabular-nums" data-pooled-figure="">
            {p("cloudIncluded.settings.billingPooledUsed", { used: whole(bar.used), limit: whole(bar.limit) })}
          </span>
        </div>
      ))}
      {members.length > 0 && (
        <div className="row flex flex-col gap-1" data-billing-members="">
          <span>{p("cloudIncluded.settings.billingMembers")}</span>
          <MemberRows members={members} memberBars={memberBars} percentOf={percentOf} />
        </div>
      )}
      <div className="row" data-billing-inference="">
        <span className="font-semibold">{t("settingsPage.billing.inference.title")}</span>
      </div>
      {bars.map((bar) => (
        <ModelBar
          key={`${bar.kind}:${bar.window_hours ?? "month"}`}
          bar={bar}
          prompts={bar.kind === "inference_zdr" ? usage.estimated_prompts.zdr : usage.estimated_prompts.retained}
        />
      ))}
      {usage.retained.available && (
        <div className="row" data-inference-shared={usage.retained.active ? "on" : "off"}>
          <div className="flex items-center justify-between gap-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span>
                {multiple
                  ? t("settingsPage.billing.inference.sharedMore", multiple)
                  : t("settingsPage.billing.inference.sharedPlain")}
              </span>
              <p className="row-help m-0">
                {usage.retained.active
                  ? t("settingsPage.billing.inference.sharedOn")
                  : usage.retained.team_required && !usage.retained.team_enabled
                    ? t("settingsPage.billing.inference.sharedTeamOff")
                    : t("settingsPage.billing.inference.sharedOff")}
              </p>
            </div>
            {!usage.retained.active &&
              onSharedData &&
              (!usage.retained.team_required || usage.retained.team_enabled) && (
                <Button size="sm" disabled={busy} data-billing-action="shared-data" onClick={onSharedData}>
                  {t("settingsPage.billing.inference.sharedTurnOn")}
                </Button>
              )}
          </div>
        </div>
      )}
      {/* Credits for model usage, with their own packs. Where the backend has one balance for everything, this
          row is that balance. */}
      <div className="row flex flex-col gap-1.5" data-credits="">
        <div className="flex items-baseline justify-between gap-4">
          <div className="flex min-w-0 flex-col gap-0.5">
            <span>
              {minutes ? t("settingsPage.billing.inference.creditsModels") : p("cloudIncluded.settings.billingCredits")}
            </span>
            <p className="row-help m-0">
              {p(
                minutes
                  ? "cloudIncluded.settings.billingModelCreditsHelp"
                  : "cloudIncluded.settings.billingCreditsHelp",
              )}
            </p>
          </div>
          <span className="tabular-nums" data-credits-balance="">
            {t("settingsPage.billing.inference.balance", whole(credits.balance))}
          </span>
        </div>
        {creditPacks.length > 0 && onBuyCredits && credits.canBuy ? (
          <div className="flex flex-wrap items-center gap-2">
            {creditPacks.map((pack) => (
              <Button
                key={pack.id}
                size="sm"
                disabled={busy}
                data-billing-action="buy-credits"
                data-credits-pack={pack.id}
                onClick={() => onBuyCredits(pack.id)}
              >
                {t("settingsPage.billing.inference.pack", dollars(pack.price_usd), whole(pack.grants ?? pack.credits))}
              </Button>
            ))}
          </div>
        ) : (
          <p className="row-help m-0" data-credits-unavailable="">
            {t("settingsPage.billing.inference.buyUnavailable")}
          </p>
        )}
        {credits.expiresAt !== null && credits.balance > 0 && (
          <p className="row-help m-0" data-credits-expiry="">
            {t(
              "settingsPage.billing.inference.expires",
              intl.DateTimeFormat(locale(), { dateStyle: "medium" }).format(new Date(credits.expiresAt)),
            )}
          </p>
        )}
        {usage.credit_draw && usage.credit_draw.limit !== null && (
          <p className="row-help m-0" data-credits-draw="">
            {p("cloudIncluded.settings.billingDraw", {
              used: whole(usage.credit_draw.used),
              limit: whole(usage.credit_draw.limit),
            })}
          </p>
        )}
      </div>
      {/* Cloud machine minutes: bought apart, kept apart. */}
      {minutes && (
        <div className="row flex flex-col gap-1.5" data-machine-credits="">
          <div className="flex items-baseline justify-between gap-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span>{p("cloudIncluded.settings.billingMinutes")}</span>
              <p className="row-help m-0">{p("cloudIncluded.settings.billingMinutesHelp")}</p>
            </div>
            <span className="tabular-nums" data-machine-credits-balance="">
              {p("cloudIncluded.settings.billingMinutesBalance", { minutes: whole(minutes.minutes) })}
            </span>
          </div>
          {minutePacks.length > 0 && onBuyCredits && minutes.can_buy !== false ? (
            <div className="flex flex-wrap items-center gap-2">
              {minutePacks.map((pack) => (
                <Button
                  key={pack.id}
                  size="sm"
                  disabled={busy}
                  data-billing-action="buy-minutes"
                  data-credits-pack={pack.id}
                  onClick={() => onBuyCredits(pack.id)}
                >
                  {p("cloudIncluded.settings.billingMinutesPack", {
                    price: dollars(pack.price_usd),
                    minutes: whole(pack.minutes ?? 0),
                  })}
                </Button>
              ))}
            </div>
          ) : (
            <p className="row-help m-0" data-machine-credits-unavailable="">
              {p("cloudIncluded.settings.billingMinutesUnavailable")}
            </p>
          )}
          {minutes.expires_at != null && minutes.minutes > 0 && (
            <p className="row-help m-0" data-machine-credits-expiry="">
              {p("cloudIncluded.settings.billingMinutesExpires", {
                date: intl.DateTimeFormat(locale(), { dateStyle: "medium" }).format(new Date(minutes.expires_at)),
              })}
            </p>
          )}
        </div>
      )}
      {top.available && (
        <div className="row" data-auto-top-up={top.enabled ? "on" : "off"}>
          <p className="row-help m-0">
            {top.enabled
              ? t("settingsPage.billing.inference.autoOn", dollars(top.used_usd), dollars(top.cap_usd))
              : t("settingsPage.billing.inference.autoOff")}
          </p>
        </div>
      )}
    </>
  );
}
