// Settings > Accounts > Billing, below the meters: how usage counts (the standard machine the plan's
// hours are counted in, the time left on it, and the server's rates past the plan and for disk), this
// period's metered usage, and machine hours by day over the last 30 days. Every number is
// `cmux billing usage --json` (cmux-tui cli/billing_breakdown.rs); this only formats and draws it.
//
// Leo, 2026-12-01: "and billing in teh settings page. and usage meters. we can build this out if it
// isn't already there. because we know what numbers to show, we need to at least put that first pass in"
import { intl } from "../../../ui/intl";
import type { BillingByDay, BillingPeriod, BillingRates, BillingSummary } from "../ops";
import { locale, t } from "../strings";

function hours(value: number): string {
  return intl
    .NumberFormat(locale(), { style: "unit", unit: "hour", unitDisplay: "short", maximumFractionDigits: 1 })
    .format(value);
}

function plain(value: number, digits = 1): string {
  return intl.NumberFormat(locale(), { maximumFractionDigits: digits }).format(value);
}

function gigabytes(value: number): string {
  return intl
    .NumberFormat(locale(), { style: "unit", unit: "gigabyte", unitDisplay: "short", maximumFractionDigits: 1 })
    .format(value);
}

function usd(value: number): string {
  return intl.NumberFormat(locale(), { style: "currency", currency: "USD", maximumFractionDigits: 3 }).format(value);
}

function day(ms: number, style: "medium" | "short" = "medium"): string {
  return intl
    .DateTimeFormat(
      locale(),
      style === "short"
        ? { month: "short", day: "numeric", timeZone: "UTC" }
        : { dateStyle: "medium", timeZone: "UTC" },
    )
    .format(new Date(ms));
}

function Line({ label, value, id }: { label: string; value: string; id: string }) {
  return (
    <div className="flex items-baseline justify-between gap-4" data-billing-line={id}>
      <span>{label}</span>
      <span className="row-help text-right tabular-nums">{value}</span>
    </div>
  );
}

function HowUsageCounts({ rates, left }: { rates: BillingRates; left: number | null }) {
  const machine = t(
    "settingsPage.billing.rates.machine",
    plain(rates.standard_vcpus),
    gigabytes(rates.standard_memory_gib),
  );
  return (
    <div className="row flex flex-col gap-1.5" data-billing-rates="">
      <span className="font-medium">{t("settingsPage.billing.rates.title")}</span>
      <p className="row-help m-0">{t("settingsPage.billing.rates.help", machine)}</p>
      {left !== null && (
        <Line
          id="time-left"
          label={t("settingsPage.billing.rates.timeLeft")}
          value={t("settingsPage.billing.rates.about", hours(left), machine)}
        />
      )}
      {rates.included_hours !== null && (
        <Line
          id="plan-hours"
          label={t("settingsPage.billing.rates.planHours")}
          value={
            rates.released_hours !== null &&
            rates.next_release_ms !== null &&
            rates.released_hours < rates.included_hours
              ? t(
                  "settingsPage.billing.rates.released",
                  hours(rates.released_hours),
                  hours(rates.included_hours),
                  day(rates.next_release_ms),
                )
              : hours(rates.included_hours)
          }
        />
      )}
      {rates.overage_hour_usd !== null && (
        <Line
          id="overage"
          label={t("settingsPage.billing.rates.pastPlan")}
          value={t("settingsPage.billing.rates.perHour", usd(rates.overage_hour_usd))}
        />
      )}
      {rates.stored_gib_month_usd !== null && (
        <Line
          id="disk"
          label={t("settingsPage.billing.rates.disk")}
          value={t("settingsPage.billing.rates.perGibMonth", usd(rates.stored_gib_month_usd))}
        />
      )}
    </div>
  );
}

function ThisPeriod({ period }: { period: BillingPeriod }) {
  return (
    <div className="row flex flex-col gap-1.5" data-billing-period={period.name}>
      <span className="font-medium">{t("settingsPage.billing.period.title")}</span>
      <Line
        id="vcpu"
        label={t("settingsPage.billing.period.vcpu")}
        value={t("settingsPage.billing.period.vcpuValue", plain(period.vcpu_hours), hours(period.standard_hours))}
      />
      <Line
        id="memory"
        label={t("settingsPage.billing.period.memory")}
        value={t("settingsPage.billing.period.gibHours", plain(period.memory_gib_hours))}
      />
      <Line
        id="disk"
        label={t("settingsPage.billing.period.disk")}
        value={t("settingsPage.billing.period.gibMonths", plain(period.stored_gib_months, 2))}
      />
    </div>
  );
}

function ByDay({ byDay }: { byDay: BillingByDay }) {
  const busiest = byDay.days.reduce<BillingByDay["days"][number] | null>(
    (top, entry) => (top === null || entry.machine_hours > top.machine_hours ? entry : top),
    null,
  );
  const peak = busiest?.machine_hours ?? 0;
  const total = byDay.days.reduce((sum, entry) => sum + entry.machine_hours, 0);
  return (
    <div className="row flex flex-col gap-1.5" data-billing-by-day="">
      <div className="flex items-baseline justify-between gap-4">
        <span className="font-medium">{t("settingsPage.billing.byDay.title")}</span>
        <span className="row-help tabular-nums">
          {t("settingsPage.billing.byDay.total", hours(total), day(byDay.since_ms))}
        </span>
      </div>
      {peak > 0 ? (
        <>
          <div className="flex h-16 items-end gap-px" role="img" aria-label={t("settingsPage.billing.byDay.title")}>
            {byDay.days.map((entry) => (
              <div
                key={entry.day_ms}
                className="flex-1 rounded-t-sm bg-[var(--accent)]"
                style={{ height: `${Math.max((entry.machine_hours / peak) * 100, entry.machine_hours > 0 ? 3 : 0)}%` }}
                title={`${day(entry.day_ms, "short")}: ${hours(entry.machine_hours)}`}
                data-billing-day={entry.day_ms}
              />
            ))}
          </div>
          {busiest && (
            <p className="row-help m-0">
              {t("settingsPage.billing.byDay.busiest", day(busiest.day_ms), hours(busiest.machine_hours))}
            </p>
          )}
        </>
      ) : (
        <p className="row-help m-0">{t("settingsPage.billing.byDay.none")}</p>
      )}
      {!byDay.complete && (
        <p className="row-help m-0" data-billing-by-day-partial="">
          {t("settingsPage.billing.byDay.incomplete")}
        </p>
      )}
    </div>
  );
}

/** The three sections, each drawn only when the CLI sent it. */
export function BillingUsageDetail({ summary }: { summary: BillingSummary }) {
  const left = summary.meters.find((meter) => meter.id === "machine_hours")?.left ?? null;
  return (
    <>
      {summary.rates && <HowUsageCounts rates={summary.rates} left={left} />}
      {summary.period && <ThisPeriod period={summary.period} />}
      {summary.by_day && <ByDay byDay={summary.by_day} />}
    </>
  );
}
