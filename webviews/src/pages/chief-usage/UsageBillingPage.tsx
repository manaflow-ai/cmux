// Usage & Billing (cmux-page://cmux.chief-usage/; `usage.open`, the sidebar profile menu's Usage row and
// the palette). Leo, 2026-12-07: "the bottom left menu the usage should be directing to the more
// encompassing model usage/cloud billing maybe." One page for what the account uses and pays:
//   Plan: the plan, when this period ends, Upgrade and Manage Billing (cmux.com's checkout and portal).
//   Model usage: the AI models the plan includes, top-up credits, then the agents on this Mac (the
//     Chief Usage ledger by Chief, subagent, model, harness or kind; left out where the build has no
//     local Chief).
//   Cloud: this period's machine meters, and Open Cloud.
// Every number is the server's or the usage tool's: the plan and meters are `cmux billing usage`
// (billing.ts), the agents are `optchat-chief usage` (store.ts). The page formats and draws them.
import { useEffect, useState, useSyncExternalStore, type ReactNode } from "react";
import { Button } from "../../ui/Button";
import { useReleaseFlag } from "../../experiments/releaseFlags";
import { useLasting } from "../../ui/lasting";
import { intl } from "../../ui/intl";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "../../ui/spinnerClock";
import { isPageHidden } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";
import { ChiefUsagePage } from "./ChiefUsagePage";
import { creditBalance, MODEL_METERS, type BillingMeter, type BillingStore, type BillingSummary } from "./billing";
import type { ChiefUsageStore } from "./store";

/** How the page lays out its three parts. `stacked` ships; the others are the gallery's alternatives. */
export type UsageBillingLayout = "stacked" | "overview" | "tabs";

export function UsageBillingPage({
  billing,
  chief,
  strings,
  layout = "stacked",
}: {
  billing: BillingStore;
  chief: ChiefUsageStore;
  strings: Strings;
  layout?: UsageBillingLayout;
}) {
  const snapshot = useSyncExternalStore(billing.subscribe, billing.getSnapshot, billing.getSnapshot);
  const chiefSnapshot = useSyncExternalStore(chief.subscribe, chief.getSnapshot, chief.getSnapshot);
  const [tab, setTab] = useState<"plan" | "models" | "cloud">("plan");

  useEffect(() => {
    const changed = () => (isPageHidden(document) || !document.hasFocus() ? billing.leave() : billing.reloadIfAway());
    window.addEventListener("focus", changed);
    window.addEventListener("blur", changed);
    document.addEventListener("visibilitychange", changed);
    const stopHidden = observeRootAttributes(document, [PAGE_HIDDEN_ATTRIBUTE], changed);
    return () => {
      stopHidden();
      window.removeEventListener("focus", changed);
      window.removeEventListener("blur", changed);
      document.removeEventListener("visibilitychange", changed);
    };
  }, [billing]);

  const refresh = () => {
    void billing.load();
    void chief.refresh();
  };
  // Parts behind a release flag that is off are left out: the plan (pricing) and Cloud's time (cmux Cloud).
  const pricingOn = useReleaseFlag("pricingRelease");
  const cloudOn = useReleaseFlag("cloudRelease");
  const tabs = (["plan", "models", "cloud"] as const).filter(
    (option) => (option !== "plan" || pricingOn) && (option !== "cloud" || cloudOn),
  );
  const shownTab = tabs.includes(tab) ? tab : "models";
  const plan = pricingOn ? <PlanSection billing={billing} strings={strings} /> : null;
  const models = <ModelSection billing={billing} chief={chief} strings={strings} />;
  const cloud = cloudOn ? <CloudSection billing={billing} strings={strings} /> : null;

  return (
    <div className="cu ub" data-usage-layout={layout} aria-busy={snapshot.loading || chiefSnapshot.loading}>
      <header className="cu-header">
        <h1 className="cu-title">{strings.t("usage.page.title")}</h1>
        <div className="cu-controls">
          {layout === "tabs" && (
            <fieldset className="cu-segmented" aria-label={strings.t("usage.page.title")}>
              {tabs.map((option) => (
                <Button
                  bare
                  key={option}
                  type="button"
                  aria-pressed={option === shownTab}
                  className={option === shownTab ? "cu-segment-button is-selected" : "cu-segment-button"}
                  onClick={() => setTab(option)}
                >
                  {strings.t(`usage.${option}.title`)}
                </Button>
              ))}
            </fieldset>
          )}
          <Button size="sm" disabled={snapshot.loading && chiefSnapshot.loading} onClick={refresh}>
            {strings.t("chiefUsage.page.refresh")}
          </Button>
        </div>
      </header>
      {layout === "overview" && <OverviewTiles billing={billing} chief={chief} strings={strings} />}
      {layout === "tabs" ? (
        shownTab === "plan" ? (
          plan
        ) : shownTab === "models" ? (
          models
        ) : (
          cloud
        )
      ) : (
        <>
          {plan}
          {models}
          {cloud}
        </>
      )}
    </div>
  );
}

/** One of the page's three parts, with its heading and an optional action beside it. */
function Part({ id, title, action, children }: { id: string; title: string; action?: ReactNode; children: ReactNode }) {
  return (
    <section className="ub-part" data-usage-section={id} aria-labelledby={`ub-${id}`}>
      <div className="ub-part-head">
        <h2 className="ub-part-title" id={`ub-${id}`}>
          {title}
        </h2>
        {action}
      </div>
      {children}
    </section>
  );
}

function PlanSection({ billing, strings }: { billing: BillingStore; strings: Strings }) {
  const snapshot = useSyncExternalStore(billing.subscribe, billing.getSnapshot, billing.getSnapshot);
  const { summary } = snapshot;
  const title = strings.t("usage.plan.title");
  // The store reads again on its own; a failure is said only once it lasts.
  const failedLasting = useLasting(Boolean(snapshot.failed && !snapshot.failed.signedOut));
  if (!summary) {
    return (
      <Part id="plan" title={title}>
        <div className="ub-card">
          {snapshot.unavailable ? null : snapshot.failed?.signedOut ? (
            <div className="ub-row ub-row-split" data-usage-signed-out="">
              <p className="ub-help">{strings.t("usage.plan.signedOut")}</p>
              <Button size="sm" variant="solid" onClick={() => void billing.run("accounts.show")}>
                {strings.t("usage.plan.signIn")}
              </Button>
            </div>
          ) : failedLasting ? (
            <p className="ub-help ub-row" role="status" data-usage-failed="">
              {strings.t("usage.plan.failed")}
            </p>
          ) : (
            <p className="ub-help ub-row">{strings.t("usage.plan.loading")}</p>
          )}
        </div>
      </Part>
    );
  }
  const ends =
    summary.period_end_ms === null
      ? null
      : strings.format(
          "usage.plan.periodEnds",
          intl.DateTimeFormat(strings.language, { dateStyle: "medium" }).format(new Date(summary.period_end_ms)),
        );
  const upgrade = summary.upgrade_plan ?? summary.account_usage?.plan.upgrade_to ?? null;
  const runningLow = summary.meters.some((meter) => meter.state === "over" || meter.state === "near");
  return (
    <Part id="plan" title={title}>
      <div className="ub-card" data-usage-plan={summary.has_plan ? summary.plan_id : "none"}>
        <div className="ub-row ub-row-split">
          <div className="ub-plan">
            <span className="ub-plan-name" data-usage-plan-name="">
              {summary.has_plan ? summary.plan_name : strings.t("usage.plan.none")}
              {summary.test_mode && (
                <span className="ub-help" data-usage-test-mode="">
                  {` · ${strings.t("usage.plan.testMode")}`}
                </span>
              )}
            </span>
            {summary.has_plan && ends && <span className="ub-help">{ends}</span>}
          </div>
          <div className="ub-actions">
            {!summary.has_plan ? (
              <Button
                size="sm"
                variant="solid"
                data-usage-action="choose-plan"
                disabled={snapshot.busy}
                onClick={() =>
                  void billing.run("palette.pro.upgrade", { plan: upgrade ?? "next_plus", source: "usage" })
                }
              >
                {strings.t("usage.plan.choose")}
              </Button>
            ) : (
              <>
                {upgrade && (
                  <Button
                    size="sm"
                    variant={runningLow ? "solid" : "subtle"}
                    data-usage-action="upgrade"
                    disabled={snapshot.busy}
                    onClick={() => void billing.run("palette.pro.upgrade", { plan: upgrade, source: "usage" })}
                  >
                    {strings.t("usage.plan.upgrade")}
                  </Button>
                )}
                <Button
                  size="sm"
                  variant="subtle"
                  data-usage-action="manage"
                  disabled={snapshot.busy}
                  onClick={() => void billing.run("billing.openPortal")}
                >
                  {strings.t("usage.plan.manage")}
                </Button>
              </>
            )}
          </div>
        </div>
        {snapshot.actionFailed && (
          <p className="ub-error ub-row" role="alert">
            {strings.t("usage.plan.actionFailed")}
          </p>
        )}
        {failedLasting && <ReadFailedRow billing={billing} strings={strings} section="plan" />}
      </div>
    </Part>
  );
}

/** A read that failed, said as failed (never as zero) with Retry: the whole read, or one part of it (`missing`). */
function ReadFailedRow({ billing, strings, section }: { billing: BillingStore; strings: Strings; section: string }) {
  const { loading } = useSyncExternalStore(billing.subscribe, billing.getSnapshot, billing.getSnapshot);
  return (
    <div className="ub-row ub-row-split" role="status" data-usage-failed={section}>
      <p className="ub-error">{strings.t("usage.plan.failed")}</p>
      <Button size="sm" disabled={loading} onClick={() => void billing.load()}>
        {strings.t("chiefUsage.page.refresh")}
      </Button>
    </div>
  );
}

function ModelSection({
  billing,
  chief,
  strings,
}: {
  billing: BillingStore;
  chief: ChiefUsageStore;
  strings: Strings;
}) {
  const { summary } = useSyncExternalStore(billing.subscribe, billing.getSnapshot, billing.getSnapshot);
  // Included models (Particle) and their credits are left out while their release flag is off.
  const particleOn = useReleaseFlag("particleInferenceRelease");
  const meters = (particleOn && summary?.meters.filter((meter) => MODEL_METERS.has(meter.id))) || [];
  const credits = particleOn ? creditBalance(summary?.account_usage) : null;
  return (
    <Part id="models" title={strings.t("usage.models.title")}>
      {(meters.length > 0 || credits !== null) && (
        <div className="ub-card">
          {meters.map((meter) => (
            <MeterRow key={meter.id} meter={meter} strings={strings} />
          ))}
          {credits !== null && (
            <div className="ub-row ub-row-split" data-usage-credits="">
              <span>{strings.t("usage.models.credits")}</span>
              <span className="ub-figure">{amount("credits", credits, strings)}</span>
            </div>
          )}
        </div>
      )}
      <ChiefUsagePage store={chief} strings={strings} embedded />
    </Part>
  );
}

function CloudSection({ billing, strings }: { billing: BillingStore; strings: Strings }) {
  const { summary } = useSyncExternalStore(billing.subscribe, billing.getSnapshot, billing.getSnapshot);
  if (!summary) return null;
  const meters = summary.meters.filter((meter) => !MODEL_METERS.has(meter.id));
  return (
    <Part
      id="cloud"
      title={strings.t("usage.cloud.title")}
      action={
        <Button
          size="sm"
          variant="subtle"
          data-usage-action="cloud"
          onClick={() => void billing.run("palette.openCloudPane")}
        >
          {strings.t("usage.cloud.open")}
        </Button>
      }
    >
      <div className="ub-card">
        {summary.missing.includes("machines") || summary.missing.includes("usage") ? (
          <ReadFailedRow billing={billing} strings={strings} section="cloud" />
        ) : meters.length === 0 ? (
          <p className="ub-help ub-row">{strings.t("usage.cloud.none")}</p>
        ) : (
          meters.map((meter) => <MeterRow key={meter.id} meter={meter} strings={strings} />)
        )}
      </div>
    </Part>
  );
}

/** The overview layout's lead: the plan, the agents' spend, the included models and Cloud time as tiles. */
function OverviewTiles({
  billing,
  chief,
  strings,
}: {
  billing: BillingStore;
  chief: ChiefUsageStore;
  strings: Strings;
}) {
  const { summary } = useSyncExternalStore(billing.subscribe, billing.getSnapshot, billing.getSnapshot);
  const chiefSummary = useSyncExternalStore(chief.subscribe, chief.getSnapshot, chief.getSnapshot).summary;
  const meter = (id: BillingMeter["id"]) => summary?.meters.find((m) => m.id === id);
  // Tiles behind a release flag that is off are left out: plan (pricing), included models (Particle), Cloud time.
  const pricingOn = useReleaseFlag("pricingRelease");
  const particleOn = useReleaseFlag("particleInferenceRelease");
  const cloudOn = useReleaseFlag("cloudRelease");
  const tiles = [
    pricingOn && { key: "plan", label: strings.t("usage.plan.title"), value: planLabel(summary, strings) },
    chiefSummary && {
      key: "agents",
      label: strings.t("usage.models.local"),
      value: amount("usd", chiefSummary.totals.usd, strings),
    },
    particleOn &&
      meter("ai_models") && {
        key: "models",
        label: strings.t("usage.meter.aiModels"),
        value: figure(meter("ai_models")!, strings),
      },
    cloudOn &&
      meter("machine_hours") && {
        key: "cloud",
        label: strings.t("usage.meter.machineHours"),
        value: figure(meter("machine_hours")!, strings),
      },
  ].filter(Boolean) as { key: string; label: string; value: string }[];
  return (
    <section className="cu-tiles ub-tiles">
      {tiles.map((tile) => (
        <div key={tile.key} className="cu-tile" data-tile={tile.key}>
          <div className="cu-tile-label">{tile.label}</div>
          <div className="cu-tile-value">{tile.value}</div>
        </div>
      ))}
    </section>
  );
}

function planLabel(summary: BillingSummary | undefined, strings: Strings): string {
  if (!summary) return "";
  return summary.has_plan ? summary.plan_name : strings.t("usage.plan.none");
}

const METER_TITLE: Record<BillingMeter["id"], string> = {
  machine_hours: "usage.meter.machineHours",
  machines_running: "usage.meter.machinesRunning",
  memory: "usage.meter.memory",
  saved_machines: "usage.meter.savedMachines",
  spend_past_plan: "usage.meter.spendPastPlan",
  ai_models: "usage.meter.aiModels",
};

/** A meter's value in its unit, in the page's language (Intl words hours and gigabytes; no catalog string). */
function amount(unit: BillingMeter["unit"], value: number, strings: Strings): string {
  const language = strings.language;
  if (unit === "usd") return intl.NumberFormat(language, { style: "currency", currency: "USD" }).format(value);
  if (unit === "credits")
    return strings.format(
      "usage.unit.credits",
      intl.NumberFormat(language, { maximumFractionDigits: 0 }).format(value),
    );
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

function figure(meter: BillingMeter, strings: Strings): string {
  const used = amount(meter.unit, meter.used, strings);
  return meter.limit === null
    ? used
    : strings.format("usage.meter.usedOf", used, amount(meter.unit, meter.limit, strings));
}

function MeterRow({ meter, strings }: { meter: BillingMeter; strings: Strings }) {
  const title = strings.t(METER_TITLE[meter.id] ?? meter.id);
  const shown = figure(meter, strings);
  // No line under a meter without a limit (Leo: no subtitles); the figure says what was used.
  const note =
    meter.state === "over"
      ? strings.t("usage.meter.limitReached")
      : meter.left !== null
        ? strings.format("usage.meter.left", amount(meter.unit, meter.left, strings))
        : null;
  return (
    <div className="ub-row ub-meter" data-usage-meter={meter.id} data-usage-state={meter.state}>
      <div className="ub-row-split">
        <span>{title}</span>
        <span className="ub-figure">{shown}</span>
      </div>
      {meter.fraction !== null && (
        <div
          className="ub-bar"
          role="meter"
          aria-label={title}
          aria-valuemin={0}
          aria-valuemax={meter.limit ?? 0}
          aria-valuenow={Math.min(meter.used, meter.limit ?? meter.used)}
          aria-valuetext={shown}
        >
          <div className={`ub-bar-fill is-${meter.state}`} style={{ width: `${meter.fraction * 100}%` }} />
        </div>
      )}
      {note && <span className={meter.state === "over" ? "ub-error" : "ub-help"}>{note}</span>}
    </div>
  );
}
