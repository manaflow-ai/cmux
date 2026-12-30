// Settings > Accounts > Billing, on for everyone: the Cloud plan as the server reports it, what it costs and when
// this period ends, and one button, Manage subscription, which opens the billing page on cmux.com
// (`billing.openPortal`): the plans, the packs, the card and the invoices are all there, nothing is bought here.
// Under it, two rows a person reads at a glance: Model usage and Cloud machine time (BillingInference.tsx). The
// rest of the usage is under Details.
// The numbers are `cmux billing usage --json` (cmux-tui cli/billing_usage.rs) passed through by the
// app as `cmux.settings.billing.summary`: used, limit, left, the bar's fraction and its state all come
// from there, so this card only formats and draws them. A failed read says so plainly, with Retry.
import { useEffect, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import { Disclosure } from "../../../ui/Disclosure";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import "../paneStrings";
import { useT } from "../../../agent-session/acpmux/i18n";
import { useStore, useSettingsSelector } from "../context";
import { BillingExtraMinutes, BillingModelUsage, BillingUsageDetails, UsageRow } from "./BillingInference";
import { hasUsageDetails } from "./billingUsage";
import type { BillingMeter, BillingSummary } from "../ops";
import { settingsKeys } from "../queries";
import { locale, t } from "../strings";
import { useReleaseFlag } from "../../../experiments/releaseFlags";

const BILLING_KEY = [...settingsKeys.all, "billing"] as const;
const emptyActionParams: Record<string, unknown> = {};
const usdOpts: Intl.NumberFormatOptions = { style: "currency", currency: "USD" };
const usdWholeOpts: Intl.NumberFormatOptions = { style: "currency", currency: "USD", maximumFractionDigits: 0 };
const usdCentsOpts: Intl.NumberFormatOptions = { style: "currency", currency: "USD", maximumFractionDigits: 2 };
const creditsOpts: Intl.NumberFormatOptions = { maximumFractionDigits: 0 };
const hoursOpts: Intl.NumberFormatOptions = {
  style: "unit",
  unitDisplay: "short",
  maximumFractionDigits: 1,
  unit: "hour",
};
const gibOpts: Intl.NumberFormatOptions = {
  style: "unit",
  unitDisplay: "short",
  maximumFractionDigits: 1,
  unit: "gigabyte",
};
const defaultNumOpts: Intl.NumberFormatOptions = { maximumFractionDigits: 1 };
const dateMediumOpts: Intl.DateTimeFormatOptions = { dateStyle: "medium" };

function hasSignInButton(buttons: readonly { id: string }[] | undefined): boolean {
  if (!buttons) return false;
  for (let i = 0; i < buttons.length; i += 1) {
    if (buttons[i]!.id === "cmux.signIn") return true;
  }
  return false;
}

/** Reads on mount, on Refresh/Retry, and when the window regains focus after checkout/portal; never polls. */
export function BillingCard() {
  const store = useStore();
  const explicitlySignedOut = useSettingsSelector((state) => hasSignInButton(state.accounts?.cmux?.buttons));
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
      enabled: !explicitlySignedOut,
      staleTime: 60_000,
      retry: false,
    },
    store.queryClient,
  );
  const refetch = query.refetch;
  // Refresh after returning from Stripe Checkout or the Billing Portal in the browser.
  useEffect(() => {
    if (explicitlySignedOut) return;
    const focused = () => {
      if (!isPageHidden(document)) void refetch();
    };
    window.addEventListener("focus", focused);
    const stopVisibility = subscribePageVisibilityWake(focused);
    return () => {
      window.removeEventListener("focus", focused);
      stopVisibility();
    };
  }, [explicitlySignedOut, refetch]);

  const openBilling = () => {
    setBusy(true);
    setActionFailed(false);
    return store
      .runAction("billing.openPortal", emptyActionParams)
      .then((reply) => {
        if (!reply.ok) setActionFailed(true);
      })
      .finally(() => setBusy(false));
  };

  return (
    <BillingCardView
      summary={explicitlySignedOut ? null : (query.data ?? null)}
      failed={explicitlySignedOut || query.isError}
      signedOut={explicitlySignedOut || (query.isError && SIGNED_OUT.test(query.error.message))}
      loading={!explicitlySignedOut && query.isFetching}
      busy={busy}
      actionFailed={actionFailed}
      onRetry={() => {
        setActionFailed(false);
        void query.refetch();
      }}
      onManageBilling={() => void openBilling()}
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
  /** Opens the billing page on cmux.com. Absent: no button. */
  onManageBilling?(): void;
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
  if (unit === "usd") return intl.NumberFormat(language, usdOpts).format(value);
  // Plan credits (the AI models a plan includes): whole numbers, worded by the catalog.
  if (unit === "credits")
    return t("settingsPage.billing.credits", intl.NumberFormat(language, creditsOpts).format(value));
  // Hours and gigabytes are worded by Intl in the page's language: no catalog string to keep.
  const opts = unit === "hours" ? hoursOpts : unit === "gib" ? gibOpts : defaultNumOpts;
  return intl.NumberFormat(language, opts).format(value);
}

function MeterRow({
  meter,
  title = t(METER_TITLE[meter.id]),
  extra,
  nested = false,
}: {
  meter: BillingMeter;
  title?: string;
  extra?: React.ReactNode;
  nested?: boolean;
}) {
  const used = amount(meter.unit, meter.used);
  const figure = meter.limit === null ? used : t("settingsPage.billing.usedOf", used, amount(meter.unit, meter.limit));
  const note =
    meter.state === "over"
      ? t("settingsPage.billing.limitReached")
      : meter.left !== null
        ? t("settingsPage.billing.left", amount(meter.unit, meter.left))
        : t("settingsPage.billing.noLimit");
  return (
    <UsageRow
      title={title}
      figure={figure}
      fraction={meter.fraction}
      state={meter.state === "no_limit" ? "ok" : meter.state}
      note={note}
      extra={extra}
      nested={nested}
      attrs={{ "data-billing-meter": meter.id, "data-billing-state": meter.state }}
    />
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
  onManageBilling,
}: BillingCardViewProps) {
  const p = useT();
  // The included models' meter (Particle) is left out while its release flag is off.
  const particleOn = useReleaseFlag("particleInferenceRelease");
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
          intl.DateTimeFormat(locale(), dateMediumOpts).format(new Date(summary.period_end_ms)),
        );
  // What the plan costs, where the account's own answer says it ("$50 a month"), beside when the period ends.
  const price = summary.account_usage?.plan.price_usd;
  const priceWords =
    typeof price === "number" && price > 0
      ? p("cloudIncluded.settings.billingPlanPrice", {
          price: intl.NumberFormat(locale(), price % 1 ? usdCentsOpts : usdWholeOpts).format(price),
        })
      : null;
  // The two rows: machine time is the summary's own meter; the rest of the meters are under Details.
  const usage = summary.account_usage ?? undefined;
  let machineTime: BillingMeter | undefined;
  const otherMeters: BillingMeter[] = [];
  for (let i = 0; i < summary.meters.length; i += 1) {
    const meter = summary.meters[i]!;
    if (meter.id === "machine_hours") {
      if (machineTime === undefined) machineTime = meter;
    } else if (particleOn || meter.id !== "ai_models") {
      otherMeters.push(meter);
    }
  }
  const details = otherMeters.length > 0 || (usage !== undefined && hasUsageDetails(usage));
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
                  ? priceWords
                    ? ends
                      ? `${priceWords} · ${ends}`
                      : priceWords
                    : (ends ?? "")
                  : t("settingsPage.billing.noPlanHelp")}
              </p>
            </div>
            <div className="flex shrink-0 flex-wrap items-center gap-2">
              {onManageBilling && (
                <Button
                  size="sm"
                  variant={summary.has_plan ? "subtle" : "solid"}
                  data-billing-action="manage"
                  disabled={busy}
                  onClick={onManageBilling}
                >
                  {summary.has_plan ? p("cloudIncluded.settings.billingManage") : t("settingsPage.billing.choosePlan")}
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
        {usage && <BillingModelUsage usage={usage} />}
        {machineTime && (
          <MeterRow
            meter={machineTime}
            title={p("cloudIncluded.settings.billingMachineTime")}
            extra={usage ? <BillingExtraMinutes usage={usage} /> : undefined}
          />
        )}
        {details && (
          <div className="row" data-billing-details="">
            <Disclosure label={p("cloudIncluded.settings.billingDetails")}>
              <div className="flex flex-col gap-3 pt-3">
                {otherMeters.map((meter) => (
                  <MeterRow key={meter.id} meter={meter} nested />
                ))}
                {usage && <BillingUsageDetails usage={usage} />}
              </div>
            </Disclosure>
          </div>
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
