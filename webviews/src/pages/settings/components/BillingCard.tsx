// Settings > Accounts > Billing, on for everyone: the Cloud plan as the server reports it, when this
// period ends, this period's usage as meters, the card on file, and quick actions to choose/upgrade
// a plan (`palette.pro.upgrade`) or open the billing portal (`billing.openPortal`).
// The numbers are `cmux billing usage --json` (cmux-tui cli/billing_usage.rs) passed through by the
// app as `cmux.settings.billing.summary`: used, limit, left, the bar's fraction and its state all come
// from there, so this card only formats and draws them. A failed read says so plainly, with Retry.
import { useEffect, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import {
  CLOUD_PLAN_IDS,
  CLOUD_PLANS,
  cloudPlanMachineWords,
  isCloudPlanId,
} from "../../../agent-session/acpmux/cloudPlans";
import { useT } from "../../../agent-session/acpmux/i18n";
import { useStore } from "../context";
import { BillingInference } from "./BillingInference";
import type { BillingMeter, BillingSummary } from "../ops";
import { settingsKeys } from "../queries";
import { locale, t } from "../strings";
import "./billingCard.css";

const BILLING_KEY = [...settingsKeys.all, "billing"] as const;

/** Reads on mount, on Refresh/Retry, and when the window regains focus after checkout/portal; never polls. */
export function BillingCard() {
  const store = useStore();
  const [busy, setBusy] = useState(false);
  const [actionFailed, setActionFailed] = useState(false);
  const query = useQuery(
    {
      queryKey: BILLING_KEY,
      queryFn: async () => {
        const reply = await store.billingSummary();
        if (!reply.ok) throw new Error(reply.error.code);
        return reply.value;
      },
      staleTime: 60_000,
      retry: false,
    },
    store.queryClient,
  );
  const refetch = query.refetch;
  // Refresh after returning from Stripe Checkout or the Billing Portal in the browser.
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

  const runBillingAction = async (
    action: "billing.openPortal" | "palette.pro.upgrade",
    args: Record<string, unknown>,
  ) => {
    setBusy(true);
    setActionFailed(false);
    try {
      const reply = await store.runAction(action, args);
      if (!reply.ok) setActionFailed(true);
    } finally {
      setBusy(false);
    }
  };

  return (
    <BillingCardView
      summary={query.data ?? null}
      failed={query.isError}
      signedOut={query.isError && SIGNED_OUT.test(query.error.message)}
      loading={query.isFetching}
      busy={busy}
      actionFailed={actionFailed}
      onRetry={() => {
        setActionFailed(false);
        void query.refetch();
      }}
      onUpgrade={(plan) => void runBillingAction("palette.pro.upgrade", { plan, source: "settings" })}
      onManageBilling={() => void runBillingAction("billing.openPortal", {})}
      // The billing page sells the packs (cmux.com's dashboard, Stripe Checkout); it is told which one was clicked.
      onBuyCredits={(pack) => void runBillingAction("billing.openPortal", { credits: "any", pack, source: "settings" })}
      // Seats are managed where the plan is paid for: the billing page, told which way.
      onSeats={(change) => void runBillingAction("billing.openPortal", { seats: change, source: "settings" })}
      // The agreement and its switch are Settings > Cloud's.
      onSharedData={() => void (window.location.hash = "#/settings/cloud")}
    />
  );
}

/** The read's refusal codes that mean no one is signed in to cmux (the app's Cloud ops and the cmux API). */
const SIGNED_OUT = /signed_out|not_signed_in|unauthenticated/;

export type BillingCardViewProps = {
  summary: BillingSummary | null;
  failed?: boolean;
  /** The read failed because no one is signed in: say so, with no Retry. */
  signedOut?: boolean;
  loading?: boolean;
  busy?: boolean;
  actionFailed?: boolean;
  onRetry(): void;
  onUpgrade?(plan: string): void;
  onManageBilling?(): void;
  onBuyCredits?(pack: string): void;
  onSeats?(change: "add" | "remove"): void;
  onSharedData?(): void;
};

const METER_TITLE: Record<BillingMeter["id"], string> = {
  machine_hours: "settingsPage.billing.meter.machineHours",
  machines_running: "settingsPage.billing.meter.machinesRunning",
  memory: "settingsPage.billing.meter.memory",
  saved_machines: "settingsPage.billing.meter.savedMachines",
  spend_past_plan: "settingsPage.billing.meter.spendPastPlan",
  ai_models: "settingsPage.billing.meter.aiModels",
};

function amount(unit: BillingMeter["unit"], value: number): string {
  const language = locale();
  if (unit === "usd") return intl.NumberFormat(language, { style: "currency", currency: "USD" }).format(value);
  // Plan credits (the AI models a plan includes): whole numbers, worded by the catalog.
  if (unit === "credits")
    return t("settingsPage.billing.credits", intl.NumberFormat(language, { maximumFractionDigits: 0 }).format(value));
  // Hours and gigabytes are worded by Intl in the page's language: no catalog string to keep.
  const style = unit === "hours" ? { unit: "hour" } : unit === "gib" ? { unit: "gigabyte" } : null;
  return intl
    .NumberFormat(
      language,
      style
        ? { style: "unit", unitDisplay: "short", maximumFractionDigits: 1, ...style }
        : { maximumFractionDigits: 1 },
    )
    .format(value);
}

function MeterRow({ meter }: { meter: BillingMeter }) {
  const title = t(METER_TITLE[meter.id]);
  const used = amount(meter.unit, meter.used);
  const figure = meter.limit === null ? used : t("settingsPage.billing.usedOf", used, amount(meter.unit, meter.limit));
  const note =
    meter.state === "over"
      ? t("settingsPage.billing.limitReached")
      : meter.left !== null
        ? t("settingsPage.billing.left", amount(meter.unit, meter.left))
        : t("settingsPage.billing.noLimit");
  return (
    <div className="row flex flex-col gap-1.5" data-billing-meter={meter.id} data-billing-state={meter.state}>
      <div className="flex items-baseline justify-between gap-4">
        <span>{title}</span>
        <span className="tabular-nums" data-billing-figure="">
          {figure}
        </span>
      </div>
      {meter.fraction !== null && (
        <div
          className="h-1.5 overflow-hidden rounded-sm bg-input"
          role="meter"
          aria-label={title}
          aria-valuemin={0}
          aria-valuemax={meter.limit ?? 0}
          aria-valuenow={Math.min(meter.used, meter.limit ?? meter.used)}
          aria-valuetext={figure}
        >
          <div
            className={
              meter.state === "over"
                ? "h-full rounded-sm bg-[var(--danger)]"
                : meter.state === "near"
                  ? "h-full rounded-sm bg-[var(--warning)]"
                  : "h-full rounded-sm bg-[var(--accent)]"
            }
            style={{ width: `${meter.fraction * 100}%` }}
          />
        </div>
      )}
      <p className={meter.state === "over" ? "row-error m-0" : "row-help m-0"} data-billing-note="">
        {note}
      </p>
    </div>
  );
}

function payment(summary: BillingSummary): string {
  const card = summary.payment;
  if (!card?.attached) return t("settingsPage.billing.noCard");
  if (!card.last4) return t("settingsPage.billing.cardOnFile");
  const brand = card.brand ? card.brand.charAt(0).toUpperCase() + card.brand.slice(1) : t("settingsPage.billing.card");
  return t("settingsPage.billing.cardEnding", brand, card.last4);
}

/** The card itself: a dumb renderer of the summary (the gallery draws it with fixtures). */
export function BillingCardView({
  summary,
  failed = false,
  signedOut = false,
  loading = false,
  busy = false,
  actionFailed = false,
  onRetry,
  onUpgrade,
  onManageBilling,
  onBuyCredits,
  onSeats,
  onSharedData,
}: BillingCardViewProps) {
  const p = useT();
  const title = (
    <h3 className="group-title" id="billing-card-title">
      {t("settingsPage.billing.title")}
    </h3>
  );
  if (!summary) {
    return (
      <section className="group" data-card="billing" aria-labelledby="billing-card-title" aria-busy={loading}>
        {title}
        <div className="rows">
          {failed && signedOut ? (
            <div className="row" data-billing-signed-out="">
              <p className="row-help m-0">{t("settingsPage.billing.signedOut")}</p>
            </div>
          ) : failed ? (
            <div className="row settings-error-row" data-billing-failed="">
              <p className="row-error" role="alert">
                {t("settingsPage.billing.loadFailed")}
              </p>
              <Button size="sm" disabled={loading} onClick={onRetry}>
                {t("settingsPage.billing.retry")}
              </Button>
            </div>
          ) : (
            <div className="row">
              <p className="row-help m-0">{t("settingsPage.billing.loading")}</p>
            </div>
          )}
        </div>
      </section>
    );
  }
  const ends =
    summary.period_end_ms === null
      ? null
      : t(
          "settingsPage.billing.periodEnds",
          intl.DateTimeFormat(locale(), { dateStyle: "medium" }).format(new Date(summary.period_end_ms)),
        );
  // Running low on anything the next plan has more of (a meter near or past its limit, a model quota four fifths
  // used): the upgrade leads, where otherwise it is one quiet button among the others.
  const runningLow =
    summary.meters.some((meter) => meter.state === "over" || meter.state === "near") ||
    (summary.account_usage?.bars ?? []).some((bar) => !bar.member && bar.limit > 0 && bar.used / bar.limit >= 0.8);
  // The plan that lifts the limits: the summary's, else the one the account's own usage names (the plan whose
  // included usage the rows below draw), so a plan with a way up always has its button.
  const usageUpgrade = summary.account_usage?.plan.upgrade_to;
  const upgradePlan = summary.upgrade_plan ?? (isCloudPlanId(usageUpgrade) ? usageUpgrade : null);
  // The button names the plan it leads to where the page knows it ("Upgrade to cmux NEXT Pro").
  const upgradeLabel = isCloudPlanId(upgradePlan)
    ? p("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[upgradePlan].name })
    : t("settingsPage.billing.upgrade");
  // What the plan costs, where the account's own answer says it ("$50 a month"), beside when the period ends.
  const price = summary.account_usage?.plan.price_usd;
  const priceWords =
    typeof price === "number" && price > 0
      ? p("cloudIncluded.settings.billingPlanPrice", {
          price: intl
            .NumberFormat(locale(), { style: "currency", currency: "USD", maximumFractionDigits: price % 1 ? 2 : 0 })
            .format(price),
        })
      : null;
  // The plans side by side, so a person sees which one they are on and what the next ones give: shown to a person
  // with no plan and to one on a cmux NEXT plan (any other plan's way up is its own button above).
  const current = summary.has_plan ? summary.plan_id : null;
  const rung = CLOUD_PLAN_IDS.findIndex((id) => id === current);
  const ladder = onUpgrade && (current === null || rung >= 0) ? CLOUD_PLAN_IDS : [];
  return (
    <section
      className="group"
      data-card="billing"
      data-billing-plan={summary.has_plan ? summary.plan_id : "none"}
      aria-labelledby="billing-card-title"
      aria-busy={loading || busy}
    >
      {title}
      <div className="rows">
        <div className="row flex flex-col gap-1.5">
          <div className="flex flex-wrap items-center justify-between gap-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span data-billing-plan-name="">
                {summary.has_plan ? summary.plan_name : t("settingsPage.billing.noPlan")}
              </span>
              <p className="row-help m-0" data-billing-plan-terms="">
                {summary.has_plan
                  ? [priceWords, ends].filter(Boolean).join(" · ")
                  : t("settingsPage.billing.noPlanHelp")}
              </p>
            </div>
            <div className="flex shrink-0 flex-wrap items-center gap-2">
              {!summary.has_plan && onUpgrade && ladder.length === 0 && (
                <Button
                  size="sm"
                  variant="solid"
                  data-billing-action="choose-plan"
                  disabled={busy}
                  onClick={() => onUpgrade(summary.upgrade_plan ?? "next_plus")}
                >
                  {t("settingsPage.billing.choosePlan")}
                </Button>
              )}
              {summary.has_plan && upgradePlan && onUpgrade && ladder.length === 0 && (
                <Button
                  size="sm"
                  variant={runningLow ? "solid" : "subtle"}
                  data-billing-action="upgrade"
                  {...(runningLow ? { "data-billing-nudge": "" } : {})}
                  disabled={busy}
                  onClick={() => onUpgrade(upgradePlan)}
                >
                  {upgradeLabel}
                </Button>
              )}
              {summary.has_plan && onManageBilling && (
                <Button
                  size="sm"
                  variant="subtle"
                  data-billing-action="manage"
                  disabled={busy}
                  onClick={onManageBilling}
                >
                  {t("settingsPage.billing.manageBilling")}
                </Button>
              )}
            </div>
          </div>
          {actionFailed && (
            <p className="row-error m-0" role="alert" data-billing-action-error="">
              {t("settingsPage.billing.actionFailed")}
            </p>
          )}
        </div>
        {ladder.length > 0 && onUpgrade && (
          <div className="row flex flex-col gap-2" data-billing-plans="">
            <span className="font-semibold">{p("cloudIncluded.settings.billingPlans")}</span>
            <div className="billing-plans">
              {ladder.map((id, index) => {
                const plan = CLOUD_PLANS[id];
                const mine = id === current;
                // The plan the person is nudged to: the next one up, or the first for a person with none.
                const lead = current === null ? id === (summary.upgrade_plan ?? "next_plus") : id === upgradePlan;
                return (
                  <div
                    key={id}
                    className="billing-plan"
                    data-billing-plan-option={id}
                    {...(mine ? { "data-current": "" } : {})}
                  >
                    <span className="billing-plan-name">{plan.name}</span>
                    <span className="row-help m-0 tabular-nums">
                      {p("cloudIncluded.settings.billingPlanPrice", { price: plan.price })}
                    </span>
                    <span className="row-help m-0">{cloudPlanMachineWords(id, p)}</span>
                    {mine ? (
                      <span className="billing-plan-current" data-billing-current="">
                        {p("cloudIncluded.settings.billingCurrentPlan")}
                      </span>
                    ) : index > rung ? (
                      <Button
                        size="sm"
                        variant={lead && (current === null || runningLow) ? "solid" : "subtle"}
                        data-billing-action={current === null ? "choose-plan" : "upgrade"}
                        {...(lead && runningLow ? { "data-billing-nudge": "" } : {})}
                        disabled={busy}
                        {...(current === null
                          ? {}
                          : { "aria-label": p("cloudStart.sizeLocked.upgrade", { plan: plan.name }) })}
                        onClick={() => onUpgrade(id)}
                      >
                        {current === null ? t("settingsPage.billing.choosePlan") : t("settingsPage.billing.upgrade")}
                      </Button>
                    ) : null}
                  </div>
                );
              })}
            </div>
          </div>
        )}
        {summary.meters.map((meter) => (
          <MeterRow key={meter.id} meter={meter} />
        ))}
        {summary.account_usage && (
          <BillingInference
            usage={summary.account_usage}
            busy={busy}
            {...(onBuyCredits ? { onBuyCredits } : {})}
            {...(onSeats ? { onSeats } : {})}
            {...(onSharedData ? { onSharedData } : {})}
          />
        )}
        {summary.missing.length > 0 && (
          <div className="row settings-error-row" data-billing-partial="">
            <p className="row-error">{t("settingsPage.billing.partial")}</p>
            <Button size="sm" disabled={loading} onClick={onRetry}>
              {t("settingsPage.billing.retry")}
            </Button>
          </div>
        )}
        <div className="row">
          <div className="flex items-center justify-between gap-4">
            <span>{t("settingsPage.billing.payment")}</span>
            <span className="row-help" data-billing-payment="">
              {payment(summary)}
              {summary.test_mode ? ` · ${t("settingsPage.billing.testMode")}` : ""}
            </span>
          </div>
        </div>
      </div>
    </section>
  );
}
