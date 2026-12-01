// Settings > Accounts > Billing, on for everyone: the Cloud plan as the server reports it, when this
// period ends, this period's usage as meters, and the card on file. Read-only: plans, checkout and the
// billing portal are Austin's billing work, so this card has no billing buttons.
// The numbers are `cmux billing usage --json` (cmux-tui cli/billing_usage.rs) passed through by the
// app as `cmux.settings.billing.summary`: used, limit, left, the bar's fraction and its state all come
// from there, so this card only formats and draws them. A failed read says so plainly, with Retry.
// Leo, 2026-12-01: "and billing in teh settings page. and usage meters. [...] we need to at least put
// that first pass in"; on the flag: "stop doing all these as off by default".
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import { useStore } from "../context";
import type { BillingMeter, BillingSummary } from "../ops";
import { settingsKeys } from "../queries";
import { locale, t } from "../strings";

const BILLING_KEY = [...settingsKeys.all, "billing"] as const;

/** One read when it mounts and on Retry; it never polls. */
export function BillingCard() {
  const store = useStore();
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
  return (
    <BillingCardView
      summary={query.data ?? null}
      failed={query.isError}
      signedOut={query.isError && SIGNED_OUT.test(query.error.message)}
      loading={query.isFetching}
      onRetry={() => void query.refetch()}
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
  onRetry(): void;
};

const METER_TITLE: Record<BillingMeter["id"], string> = {
  machine_hours: "settingsPage.billing.meter.machineHours",
  machines_running: "settingsPage.billing.meter.machinesRunning",
  memory: "settingsPage.billing.meter.memory",
  saved_machines: "settingsPage.billing.meter.savedMachines",
  spend_past_plan: "settingsPage.billing.meter.spendPastPlan",
};

function amount(unit: BillingMeter["unit"], value: number): string {
  const language = locale();
  if (unit === "usd") return intl.NumberFormat(language, { style: "currency", currency: "USD" }).format(value);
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
  onRetry,
}: BillingCardViewProps) {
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
  return (
    <section
      className="group"
      data-card="billing"
      data-billing-plan={summary.has_plan ? summary.plan_id : "none"}
      aria-labelledby="billing-card-title"
      aria-busy={loading}
    >
      {title}
      <div className="rows">
        <div className="row flex flex-col gap-1.5">
          <div className="flex flex-wrap items-center justify-between gap-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span data-billing-plan-name="">
                {summary.has_plan ? summary.plan_name : t("settingsPage.billing.noPlan")}
              </span>
              <p className="row-help m-0">{summary.has_plan ? ends : t("settingsPage.billing.noPlanHelp")}</p>
            </div>
          </div>
        </div>
        {summary.meters.map((meter) => (
          <MeterRow key={meter.id} meter={meter} />
        ))}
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
