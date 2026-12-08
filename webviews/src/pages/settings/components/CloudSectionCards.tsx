// Settings > Cloud (V1 Paged Card — Ultra-Lean Monochrome Phase 1):
// Exact section order: Models -> GitHub -> Billing & Usage -> Defaults -> Machines.
// Reuses shipped Settings components (CloudModelsCard, GitHubAccountsCard, DefaultMachineSizeEditor,
// Switch, Select, Button) so Settings > Cloud matches shipped Settings 1:1.
import { useCallback, useEffect, useId, useMemo, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import {
  ACTION_RUN,
  CloudOps,
  type CloudMachine,
  type CloudPlan,
  type CloudSnapshot,
  type MachineEvent,
} from "../../cloud/ops";
import { applyEvent, machineTitle } from "../../cloud/model";
import { hoursOf, poolOf } from "../../cloud/pool";
import { useRowState, useSettingsSelector, useStore } from "../context";
import { DefaultMachineSizeEditor, DEFAULT_MACHINE_SIZE_KEY } from "../editors/DefaultMachineSizeEditor";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import { newIdempotencyKey, type BillingSummary } from "../ops";
import { rowsByKey } from "../schema";
import { cloudBillingQuery, cloudMachinesQuery, cloudPlanQuery, cloudSnapshotsQuery } from "../sectionQueries";
import { locale, t } from "../strings";
import {
  CLOUD_GITHUB_AUTH_MODE_KEY,
  CLOUD_USE_MY_GITHUB_LOGIN_KEY,
  CloudGitHubLoginRowBody,
  syncCloudUseMyGitHubLogin,
  useLocalGitHubAccountName,
} from "./CloudGitHubRows";
import { GitHubAccountsCard } from "./GitHubAccountsCard";
import { CloudModelsCard } from "./ModelsCard";
import { RowStatus } from "./SettingRow";
import { useSettingsSignIn } from "./useSettingsSignIn";

const MACHINES_PER_PAGE = 5;
const CLOUD_CACHE_KEY = "cmux.settings.cloud.snapshot.v1";

type CloudSnapshotCache = {
  account: string;
  billing: BillingSummary | null;
  plan: CloudPlan | null;
  machines: CloudMachine[] | null;
  snapshots: CloudSnapshot[];
};

function canUseCloudCache(): boolean {
  if (typeof window === "undefined") return false;
  // Keep unit test jsdom instances (http://localhost/) isolated from cross-test persistence.
  if (window.location?.hostname === "localhost") return false;
  try {
    return typeof window.localStorage !== "undefined";
  } catch {
    return false;
  }
}

function readCloudCache(account: string): CloudSnapshotCache | null {
  if (!canUseCloudCache()) return null;
  try {
    const raw = window.localStorage.getItem(CLOUD_CACHE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<CloudSnapshotCache>;
    if (!parsed || typeof parsed !== "object" || parsed.account !== account) return null;
    return {
      account,
      billing: parsed.billing ?? null,
      plan: parsed.plan ?? null,
      machines: Array.isArray(parsed.machines) ? parsed.machines : null,
      snapshots: Array.isArray(parsed.snapshots) ? parsed.snapshots : [],
    };
  } catch {
    return null;
  }
}

function writeCloudCache(snapshot: CloudSnapshotCache): void {
  if (!canUseCloudCache()) return;
  try {
    window.localStorage.setItem(CLOUD_CACHE_KEY, JSON.stringify(snapshot));
  } catch {
    // Storage quota or private browsing restrictions are non-fatal.
  }
}

function clearCloudCache(): void {
  if (!canUseCloudCache()) return;
  try {
    window.localStorage.removeItem(CLOUD_CACHE_KEY);
  } catch {
    // Ignore storage cleanup failures.
  }
}

/** Matches Swift `BillingStrings.planName` so raw plan ids never flash lowercase ("pro"). */
function formatPlanName(planId: string | null | undefined): string {
  switch (planId) {
    case "max":
      return "cmux Max";
    case "next_plus":
      return "cmux NEXT Plus";
    case "next_pro":
      return "cmux NEXT Pro";
    case "next_max":
      return "cmux NEXT Max";
    case "team":
      return "cmux Team";
    case "go":
      return "cmux Plus";
    case "pro":
      return "cmux Pro";
    default:
      return planId ? `cmux ${planId.charAt(0).toUpperCase()}${planId.slice(1)}` : "cmux Cloud";
  }
}

type MachineFilter = "all" | "running" | "paused" | "issues" | "archived";

const IDLE_HOURS_OPTIONS = [4, 12, 24, 72, 0] as const;

function ExtArrowIcon() {
  return (
    <svg className="cloud-ext-ico" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path
        d="M3.5 8.5 8.5 3.5M4.5 3.5h4v4"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function SearchIcon() {
  return (
    <svg className="cloud-inline-search-ico" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <circle cx="7" cy="7" r="4.5" stroke="currentColor" strokeWidth="1.5" />
      <path d="m10.5 10.5 3 3" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  );
}

function ChevronIcon({ open }: { open: boolean }) {
  return (
    <svg className={open ? "cloud-chev is-open" : "cloud-chev"} viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path d="m6 4 4 4-4 4" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

function CloudMark() {
  return (
    <span className="accounts-service-icon" aria-hidden="true">
      <svg viewBox="0 0 20 20" width="16" height="16" fill="none">
        <path
          d="M6.2 15.2h8a3.2 3.2 0 0 0 .4-6.38A4.8 4.8 0 0 0 5.4 7.7a3.6 3.6 0 0 0 .8 7.5Z"
          stroke="currentColor"
          strokeWidth="1.5"
          strokeLinecap="round"
          strokeLinejoin="round"
        />
      </svg>
    </span>
  );
}

function finiteNumber(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

function formatMoney(usd: number): string {
  return intl
    .NumberFormat(locale(), { style: "currency", currency: "USD", minimumFractionDigits: 2, maximumFractionDigits: 2 })
    .format(usd);
}

function formatInt(n: number): string {
  return intl.NumberFormat(locale(), { maximumFractionDigits: 0 }).format(Math.round(n));
}

function formatAge(ms: number): string {
  const diff = Math.max(0, Date.now() - ms);
  const mins = Math.floor(diff / 60_000);
  if (mins < 60) return t("settingsPage.cloud.age.minutes", Math.max(1, mins));
  const hrs = Math.floor(mins / 60);
  if (hrs < 24) return t("settingsPage.cloud.age.hours", hrs);
  return t("settingsPage.cloud.age.days", Math.floor(hrs / 24));
}

function formatUntil(ms: number): string {
  const days = Math.max(1, Math.ceil((ms - Date.now()) / 86_400_000));
  return t("settingsPage.cloud.deletesIn", days);
}

function machineStatusMeta(machine: CloudMachine): {
  label: string;
  active: boolean;
  paused: boolean;
  issue: boolean;
} {
  if (machine.paused_by === "spend_cap") {
    return { label: t("settingsPage.cloud.status.spendCap"), active: false, paused: true, issue: true };
  }
  switch (machine.status) {
    case "running":
      return { label: t("settingsPage.cloud.status.running"), active: true, paused: false, issue: false };
    case "starting":
    case "provisioning":
      return { label: t("settingsPage.cloud.status.starting"), active: true, paused: false, issue: false };
    case "pausing":
      return { label: t("settingsPage.cloud.status.pausing"), active: true, paused: false, issue: false };
    case "paused":
      return { label: t("settingsPage.cloud.status.paused"), active: false, paused: true, issue: false };
    case "failed":
      return { label: t("settingsPage.cloud.status.failed"), active: false, paused: false, issue: true };
    case "deleting":
      return { label: t("settingsPage.cloud.status.deleting"), active: false, paused: false, issue: false };
    default:
      return { label: t("settingsPage.cloud.status.unknown"), active: false, paused: false, issue: false };
  }
}

function machineSizeLabel(machine: CloudMachine): string {
  const parts: string[] = [];
  if (typeof machine.size?.cpu === "number") parts.push(`${machine.size.cpu} vCPU`);
  if (typeof machine.size?.memory_mb === "number") parts.push(`${Math.round(machine.size.memory_mb / 1024)} GB`);
  return parts.join(", ");
}

function machineUptime(machine: CloudMachine): string {
  if (machine.status === "running" && typeof machine.running_since === "number") {
    const mins = Math.max(1, Math.floor((Date.now() - machine.running_since) / 60_000));
    const h = Math.floor(mins / 60);
    const m = mins % 60;
    return h > 0 ? `${h}h ${m}m` : `${m}m`;
  }
  if (machine.status === "paused" && typeof machine.last_active_at === "number") {
    return t("settingsPage.cloud.pausedAgo", formatAge(machine.last_active_at));
  }
  if (machine.status === "failed" && machine.error?.at) {
    return t("settingsPage.cloud.failedAgo", formatAge(machine.error.at));
  }
  return machineStatusMeta(machine).label;
}

function cardSummary(summary: BillingSummary): string | null {
  const card = summary.payment;
  if (!card?.attached) return null;
  if (!card.last4) return t("settingsPage.billing.cardOnFile");
  const brand = card.brand ? card.brand.charAt(0).toUpperCase() + card.brand.slice(1) : t("settingsPage.cloud.card");
  return `${brand} •••• ${card.last4}`;
}

export function CloudSectionCards({ focus, reveal }: { focus: string | null; reveal: boolean }) {
  const store = useStore();
  const accounts = useSettingsSelector((state) => state.accounts);
  const signIn = useSettingsSignIn();

  // Refresh accounts on focus so sign-in or GitHub App changes reflect cleanly.
  useEffect(() => {
    const onVisible = () => {
      if (document.visibilityState === "visible") void store.runAccounts({ action: "focus" });
    };
    window.addEventListener("focus", onVisible);
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.removeEventListener("focus", onVisible);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [store]);

  const explicitlySignedOut = Boolean(accounts?.cmux?.buttons.some((button) => button.id === "cmux.signIn"));
  const targetingModel = Boolean(focus && (focus.startsWith("cloudModels") || focus === "card.cloudModels"));
  const accountKey = accounts?.cmux?.detail || accounts?.cmux?.title || "signed-in";

  useEffect(() => {
    if (explicitlySignedOut) clearCloudCache();
  }, [explicitlySignedOut]);

  if (explicitlySignedOut && !targetingModel) {
    return <CloudSignedOutCard busy={accounts?.cmux?.busy ?? false} />;
  }

  return (
    <>
      <CloudModelsCard focus={focus} reveal={reveal} />
      <GitHubAccountsCard signIn={signIn} hideCli footer={<ShareGitHubLoginRow />} />
      <CloudFleetAndBilling accountKey={accountKey} />
    </>
  );
}

function CloudSignedOutCard({ busy }: { busy: boolean }) {
  const store = useStore();
  return (
    <section className="group" data-card="cloud-signed-out">
      <div className="rows">
        <div className="cloud-signedout-callout">
          <CloudMark />
          <div className="cloud-signedout-copy">
            <div className="cloud-signedout-title">{t("settingsPage.cloud.signedOut.title")}</div>
            <div className="cloud-signedout-body">{t("settingsPage.cloud.signedOut.body")}</div>
          </div>
          <Button
            type="button"
            variant="solid"
            size="sm"
            className="button accounts-primary-btn"
            disabled={busy}
            data-cloud-signin=""
            onClick={() => void store.runAccounts({ action: "cmux.signIn" })}
          >
            {t("settingsPage.cloud.signIn")}
          </Button>
        </div>
        <div className="row">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">{t("settingsPage.cloud.signedOut.modelsTitle")}</div>
              <div className="row-help">{t("settingsPage.cloud.signedOut.modelsBody")}</div>
            </div>
          </div>
        </div>
        <div className="row">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">{t("settingsPage.cloud.signedOut.machinesTitle")}</div>
              <div className="row-help">{t("settingsPage.cloud.signedOut.machinesBody")}</div>
            </div>
          </div>
        </div>
        <div className="row">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title">{t("settingsPage.cloud.signedOut.dashboardTitle")}</div>
              <div className="row-help">{t("settingsPage.cloud.signedOut.dashboardBody")}</div>
            </div>
          </div>
        </div>
      </div>
      <div className="cloud-signedout-foot">{t("settingsPage.cloud.signedOut.foot")}</div>
    </section>
  );
}

function ShareGitHubLoginRow() {
  const store = useStore();
  const state = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const modeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const hasConnectedApp = useSettingsSelector((s) => (s.accounts?.github?.connections.length ?? 0) > 0);
  const localGitHubAccount = useLocalGitHubAccountName();
  const labelId = useId();
  const checked = state.value === true;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  const modeWritable = modeState.connected && modeState.readable && modeState.managed === null;
  const summary = localGitHubAccount
    ? t("settingsPage.cloudUseMyGitHubLogin.summaryAccount", localGitHubAccount)
    : t("settingsPage.cloud.github.summaryMac");
  return (
    <div
      className="row"
      data-row-key={CLOUD_USE_MY_GITHUB_LOGIN_KEY}
      data-managed={state.managed ? "" : undefined}
      tabIndex={-1}
    >
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {t("settingsPage.cloud.github.proxyLocalLogin")}
          </div>
          <div className="row-help">{summary}</div>
          <RowStatus settingKey={CLOUD_USE_MY_GITHUB_LOGIN_KEY} state={state} />
        </div>
        <div className="row-control">
          <Switch
            checked={checked}
            disabled={disabled}
            labelId={labelId}
            onToggle={(next) =>
              syncCloudUseMyGitHubLogin(store, next, {
                modeValue: modeState.value,
                modeWritable,
                hasConnectedApp,
              })
            }
          />
        </div>
      </div>
      <CloudGitHubLoginRowBody />
    </div>
  );
}

function CloudDefaultsCard() {
  const row = rowsByKey.get(DEFAULT_MACHINE_SIZE_KEY);
  const state = useRowState(DEFAULT_MACHINE_SIZE_KEY);
  const labelId = useId();
  if (!row) return null;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  return (
    <section className="group" data-card="cloud-defaults">
      <div className="cloud-sec-head">
        <h3 className="group-title">{t("settingsPage.cloud.defaults.title")}</h3>
      </div>
      <div className="rows">
        <div className="row" data-row-key={DEFAULT_MACHINE_SIZE_KEY}>
          <div className="row-main">
            <div className="row-label">
              <div className="row-title" id={labelId}>
                {t("settingsPage.cloud.defaults.machineSize")}
              </div>
              <div className="row-help">{t("settingsPage.cloud.defaults.machineSizeHelp")}</div>
            </div>
            <div className="row-control">
              <DefaultMachineSizeEditor row={row} value={state.value} disabled={disabled} labelId={labelId} />
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}

function CloudFleetAndBilling({ accountKey }: { accountKey: string }) {
  const store = useStore();
  const [liveMachines, setLiveMachines] = useState<CloudMachine[] | null>(null);
  const cached = useMemo(() => readCloudCache(accountKey), [accountKey]);

  const billingQuery = useQuery(
    {
      ...cloudBillingQuery(store),
      placeholderData: cached?.billing ?? undefined,
    },
    store.queryClient,
  );

  const planQuery = useQuery(
    {
      ...cloudPlanQuery(store),
      placeholderData: cached?.plan ?? undefined,
    },
    store.queryClient,
  );

  const machinesQuery = useQuery(
    {
      ...cloudMachinesQuery(store),
      placeholderData: cached?.machines ?? undefined,
    },
    store.queryClient,
  );

  const snapshotsQuery = useQuery(
    {
      ...cloudSnapshotsQuery(store),
      placeholderData: cached?.snapshots ?? undefined,
    },
    store.queryClient,
  );

  // Persist the latest settled Cloud snapshot so future opens paint "cmux Pro" and fleet state on frame 0.
  useEffect(() => {
    const billing = billingQuery.data ?? cached?.billing ?? null;
    const plan = planQuery.data ?? cached?.plan ?? null;
    const machines = liveMachines ?? machinesQuery.data ?? cached?.machines ?? null;
    const snapshots = snapshotsQuery.data ?? cached?.snapshots ?? [];
    if (!billing && !plan && !machines) return;
    writeCloudCache({ account: accountKey, billing, plan, machines, snapshots });
  }, [accountKey, billingQuery.data, planQuery.data, liveMachines, machinesQuery.data, snapshotsQuery.data, cached]);

  useEffect(() => {
    if (machinesQuery.data) setLiveMachines(machinesQuery.data);
  }, [machinesQuery.data]);

  // Subscribe to live Cloud machine watch events without polling.
  useEffect(() => {
    let cancelled = false;
    let unsub: (() => void) | undefined;
    void store.cloudCalls
      .subscribe<MachineEvent>(CloudOps.machineWatch, (event) => {
        if (cancelled) return;
        setLiveMachines((current) => applyEvent(current ?? [], event));
      })
      .then((stop) => {
        if (cancelled) stop();
        else unsub = stop;
      })
      .catch(() => undefined);
    return () => {
      cancelled = true;
      unsub?.();
    };
  }, [store]);

  // Refresh billing & fleet when returning from Stripe checkout or billing portal.
  const refetchBilling = billingQuery.refetch;
  const refetchPlan = planQuery.refetch;
  useEffect(() => {
    const onVisible = () => {
      if (document.visibilityState !== "visible") return;
      void refetchBilling();
      void refetchPlan();
    };
    window.addEventListener("focus", onVisible);
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.removeEventListener("focus", onVisible);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [refetchBilling, refetchPlan]);

  const machines = liveMachines ?? machinesQuery.data ?? [];
  const snapshots = snapshotsQuery.data ?? [];
  const archives = useMemo(() => snapshots.filter((snap) => Boolean(snap.archive_of)), [snapshots]);
  const machineSnapshots = useMemo(() => snapshots.filter((snap) => !snap.archive_of), [snapshots]);
  const refreshAll = useCallback(() => {
    void machinesQuery.refetch();
    void snapshotsQuery.refetch();
    void planQuery.refetch();
  }, [machinesQuery, snapshotsQuery, planQuery]);

  const billing = billingQuery.data ?? null;
  const plan = planQuery.data ?? null;
  const hasBillingOrPlan = billing !== null || plan !== null;

  return (
    <>
      {hasBillingOrPlan && (
        <CloudBillingUsageCard
          summary={billing}
          plan={plan}
          billingPending={billing === null && billingQuery.isPending}
          machineCount={machines.length}
          snapshotCount={machineSnapshots.length}
        />
      )}
      <CloudDefaultsCard />
      {machinesQuery.data !== null && (
        <CloudMachinesCard
          machines={machines}
          snapshots={machineSnapshots}
          archives={archives}
          plan={plan}
          hasPlan={billing?.has_plan ?? Boolean(plan && plan.plan_id !== "none" && plan.plan_id !== "free")}
          onMutated={refreshAll}
        />
      )}
    </>
  );
}

function CloudBillingUsageCard({
  summary,
  plan,
  billingPending,
  machineCount,
  snapshotCount,
}: {
  summary: BillingSummary | null;
  plan: CloudPlan | null;
  billingPending: boolean;
  machineCount: number;
  snapshotCount: number;
}) {
  const store = useStore();
  const [busy, setBusy] = useState(false);
  const hasPlan = summary ? summary.has_plan : Boolean(plan && plan.plan_id !== "none" && plan.plan_id !== "free");
  const planName = hasPlan
    ? summary?.plan_name || formatPlanName(plan?.plan_id)
    : t("settingsPage.cloud.billing.planNone");

  const ends =
    summary?.period_end_ms != null
      ? t(
          "settingsPage.cloud.billing.renews",
          intl.DateTimeFormat(locale(), { dateStyle: "medium" }).format(new Date(summary.period_end_ms)),
        )
      : null;
  const card = summary ? cardSummary(summary) : null;
  const planSub = hasPlan
    ? [ends, card].filter(Boolean).join(" · ") ||
      (billingPending ? null : t("settingsPage.cloud.billing.activeSubscription"))
    : t("settingsPage.cloud.billing.noPlan");

  const pool = poolOf(plan ?? undefined);
  const machineMeter = summary?.meters.find((m) => m.id === "machine_hours");
  let usedHrs = 0;
  let maxHrs = 0;
  let pct = 0;
  if (pool && pool.included_minutes > 0) {
    usedHrs = hoursOf(pool.used_minutes, pool);
    maxHrs = hoursOf(pool.included_minutes, pool);
    pct = Math.max(0, Math.min(100, pool.percent));
  } else if (machineMeter && machineMeter.limit !== null && machineMeter.limit > 0) {
    usedHrs = machineMeter.used;
    maxHrs = machineMeter.limit;
    pct = Math.max(0, Math.min(100, (machineMeter.fraction ?? usedHrs / maxHrs) * 100));
  } else if (plan) {
    const u = finiteNumber(plan.usage.vm_hours_used);
    const lim = finiteNumber(plan.limits.vm_hours_included);
    if (u !== null && lim !== null && lim > 0) {
      usedHrs = u;
      maxHrs = lim;
      pct = Math.max(0, Math.min(100, (u / lim) * 100));
    } else if (u !== null && u > 0) {
      usedHrs = u;
    }
  }
  const hasComputeMeter = maxHrs > 0 || usedHrs > 0;

  const rawMax = plan?.limits.max_saved ?? plan?.limits.max_active ?? null;
  const maxMachines = rawMax !== null && Number.isFinite(rawMax) && rawMax > 0 && rawMax < 100_000 ? rawMax : null;
  const quotaParts: string[] = [];
  if (maxMachines !== null) quotaParts.push(`${machineCount} of ${maxMachines} machines`);
  else quotaParts.push(`${machineCount} machine${machineCount === 1 ? "" : "s"}`);
  quotaParts.push(`${snapshotCount} snapshot${snapshotCount === 1 ? "" : "s"}`);

  const runAction = async (action: "palette.pro.upgrade" | "billing.openPortal") => {
    setBusy(true);
    try {
      await store.runAction(action, {});
    } finally {
      setBusy(false);
    }
  };

  return (
    <section className="group" data-card="cloud-billing-usage">
      <div className="cloud-sec-head">
        <h3 className="group-title">{t("settingsPage.cloud.billing.title")}</h3>
      </div>
      <div className="rows">
        <div className="row">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title" data-cloud-plan-name="">
                {planName}
              </div>
              {planSub && <div className="row-help">{planSub}</div>}
            </div>
            <div className="row-control">
              {hasPlan ? (
                <Button
                  type="button"
                  size="sm"
                  variant="subtle"
                  disabled={busy}
                  data-cloud-billing-action="manage"
                  onClick={() => void runAction("billing.openPortal")}
                >
                  {t("settingsPage.cloud.billing.manage")}
                  <ExtArrowIcon />
                </Button>
              ) : (
                <Button
                  type="button"
                  size="sm"
                  variant="solid"
                  disabled={busy}
                  data-cloud-billing-action="see-plans"
                  onClick={() => void runAction("palette.pro.upgrade")}
                >
                  {t("settingsPage.cloud.billing.seePlans")}
                </Button>
              )}
            </div>
          </div>
        </div>
        {hasComputeMeter && (
          <div className="row cloud-meter-row" data-cloud-compute-pool="">
            <div className="cloud-meter-top">
              <span className="row-title">{t("settingsPage.cloud.billing.pool")}</span>
              <span className="cloud-meter-fig">
                {maxHrs > 0
                  ? t("settingsPage.cloud.billing.poolOf", formatInt(usedHrs), formatInt(maxHrs))
                  : t("settingsPage.cloud.billing.poolUsed", formatInt(usedHrs))}
              </span>
            </div>
            {maxHrs > 0 && (
              <div
                className="cloud-meter-track"
                role="progressbar"
                aria-label={t("settingsPage.cloud.billing.poolUsage")}
                aria-valuemin={0}
                aria-valuemax={100}
                aria-valuenow={Math.round(pct)}
              >
                <div className="cloud-meter-fill" style={{ width: `${pct}%` }} />
              </div>
            )}
            <div className="cloud-meter-sub">
              <span>{quotaParts.join(" · ")}</span>
            </div>
          </div>
        )}
      </div>
    </section>
  );
}

function CloudMachinesCard({
  machines,
  snapshots,
  archives,
  plan,
  hasPlan,
  onMutated,
}: {
  machines: CloudMachine[];
  snapshots: CloudSnapshot[];
  archives: CloudSnapshot[];
  plan: CloudPlan | null;
  hasPlan: boolean;
  onMutated: () => void;
}) {
  const store = useStore();
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<MachineFilter>("all");
  const [page, setPage] = useState(1);
  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);

  const counts = useMemo(() => {
    let running = 0;
    let paused = 0;
    let issues = 0;
    for (const m of machines) {
      const meta = machineStatusMeta(m);
      if (meta.active) running += 1;
      if (meta.paused) paused += 1;
      if (meta.issue) issues += 1;
    }
    return { all: machines.length, running, paused, issues };
  }, [machines]);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    return machines.filter((m) => {
      const meta = machineStatusMeta(m);
      if (filter === "running" && !meta.active) return false;
      if (filter === "paused" && !meta.paused) return false;
      if (filter === "issues" && !meta.issue) return false;
      if (q) {
        const hay = `${machineTitle(m)} ${meta.label} ${machineSizeLabel(m)}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });
  }, [machines, filter, query]);

  const filteredArchives = useMemo(() => {
    const q = query.trim().toLowerCase();
    return archives.filter((snap) => {
      if (!q) return true;
      const name = snap.archive_of?.name ?? snap.name ?? snap.id;
      return name.toLowerCase().includes(q);
    });
  }, [archives, query]);

  const totalPages = Math.max(1, Math.ceil(filtered.length / MACHINES_PER_PAGE));
  const safePage = Math.min(page, totalPages);
  const start = (safePage - 1) * MACHINES_PER_PAGE;
  const pageSlice = filtered.slice(start, start + MACHINES_PER_PAGE);

  const rawMax = plan?.limits.max_saved ?? plan?.limits.max_active ?? null;
  const maxMachines = rawMax !== null && Number.isFinite(rawMax) && rawMax > 0 && rawMax < 100_000 ? rawMax : null;
  const hasAnyItems = machines.length > 0 || archives.length > 0;

  const runMachineOp = async (id: string, work: () => Promise<unknown>) => {
    setBusyId(id);
    try {
      await work();
      onMutated();
    } catch {
      // Host confirmation declines or transient refusals leave the current state intact.
    } finally {
      setBusyId((current) => (current === id ? null : current));
    }
  };

  const togglePower = (machine: CloudMachine) => {
    const meta = machineStatusMeta(machine);
    const op = meta.active ? CloudOps.machinePause : CloudOps.machineStart;
    void runMachineOp(machine.id, () =>
      store.cloudCalls.call(op, { machine: machine.id, idempotency_key: newIdempotencyKey() }),
    );
  };

  const toggleKeepWarm = (machine: CloudMachine, on: boolean) => {
    void runMachineOp(machine.id, () =>
      store.cloudCalls.call(CloudOps.machineKeep, {
        machine: machine.id,
        keep: on,
        idempotency_key: newIdempotencyKey(),
      }),
    );
  };

  const setIdleHours = (machine: CloudMachine, hours: number) => {
    void runMachineOp(machine.id, () =>
      store.cloudCalls.call(CloudOps.machineIdlePolicySet, {
        machine: machine.id,
        idle_seconds: hours * 3600,
        idempotency_key: newIdempotencyKey(),
      }),
    );
  };

  const createSnapshot = (machine: CloudMachine) => {
    void runMachineOp(machine.id, () =>
      store.cloudCalls.call(CloudOps.snapshotCreate, {
        machine: machine.id,
        idempotency_key: newIdempotencyKey(),
      }),
    );
  };

  const openMachine = (machine: CloudMachine) => {
    void runMachineOp(machine.id, () =>
      store.cloudCalls.call(ACTION_RUN, {
        action: CloudOps.machineConnect,
        args: { machine: machine.id, name: machineTitle(machine), idempotency_key: newIdempotencyKey() },
      }),
    );
  };

  const deleteMachine = (machine: CloudMachine) => {
    void runMachineOp(machine.id, () =>
      store.cloudCalls.call(ACTION_RUN, {
        action: CloudOps.machineDelete,
        args: { machine: machine.id, name: machineTitle(machine), idempotency_key: newIdempotencyKey() },
      }),
    );
  };

  const restoreSnapshot = (snap: CloudSnapshot) => {
    void runMachineOp(snap.id, () =>
      store.cloudCalls.call(ACTION_RUN, {
        action: CloudOps.snapshotRestore,
        args: {
          snapshot: snap.id,
          name: snap.archive_of?.name ?? snap.name ?? snap.id,
          idempotency_key: newIdempotencyKey(),
        },
      }),
    );
  };

  const deleteSnapshot = (snap: CloudSnapshot) => {
    void runMachineOp(snap.id, () =>
      store.cloudCalls.call(ACTION_RUN, {
        action: CloudOps.snapshotDelete,
        args: { snapshot: snap.id, name: snap.name ?? snap.id, idempotency_key: newIdempotencyKey() },
      }),
    );
  };

  const filters: Array<[MachineFilter, string, number]> = [
    ["all", t("settingsPage.cloud.filter.all"), counts.all],
    ["running", t("settingsPage.cloud.status.running"), counts.running],
    ["paused", t("settingsPage.cloud.status.paused"), counts.paused],
    ["issues", t("settingsPage.cloud.filter.issues"), counts.issues],
    ...(archives.length > 0
      ? ([["archived", t("settingsPage.cloud.filter.archived"), archives.length]] as Array<
          [MachineFilter, string, number]
        >)
      : []),
  ];

  return (
    <section className="group" data-card="cloud-machines">
      <div className="cloud-sec-head">
        <h3 className="group-title">{t("settingsPage.cloud.machines.title")}</h3>
        <span className="cloud-sec-meta">
          {maxMachines !== null
            ? t("settingsPage.cloud.machines.countOf", machines.length, maxMachines)
            : t(
                machines.length === 1
                  ? "settingsPage.cloud.machines.countOne"
                  : "settingsPage.cloud.machines.countMany",
                machines.length,
              )}
        </span>
      </div>
      <div className="rows">
        {hasAnyItems && (
          <div className="cloud-toolbar-row">
            <div className="cloud-inline-search">
              <SearchIcon />
              <input
                type="search"
                placeholder={t("settingsPage.cloud.machines.search")}
                aria-label={t("settingsPage.cloud.machines.search")}
                value={query}
                onChange={(event) => {
                  setQuery(event.currentTarget.value);
                  setPage(1);
                }}
              />
            </div>
            <div className="cloud-text-filters" role="group" aria-label={t("settingsPage.cloud.machines.filterLabel")}>
              {filters.map(([key, label, count]) => (
                <button
                  key={key}
                  type="button"
                  className="cloud-tfilter"
                  aria-pressed={filter === key}
                  onClick={() => {
                    setFilter(key);
                    setPage(1);
                  }}
                >
                  <span>{label}</span>
                  <span className="cloud-tfilter-cnt">{count}</span>
                </button>
              ))}
            </div>
          </div>
        )}
        <div className="cloud-machines-body">
          {!hasAnyItems ? (
            <div className="row">
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">{t("settingsPage.cloud.machines.empty")}</div>
                  <div className="row-help">
                    {hasPlan
                      ? t("settingsPage.cloud.machines.emptyWithPlan")
                      : t("settingsPage.cloud.machines.emptyNoPlan")}
                  </div>
                </div>
              </div>
            </div>
          ) : filter === "archived" ? (
            filteredArchives.length === 0 ? (
              <NoMatchRow
                title={t("settingsPage.cloud.machines.noArchives")}
                onClear={() => {
                  setQuery("");
                  setFilter("all");
                  setPage(1);
                }}
              />
            ) : (
              filteredArchives.map((snap) => (
                <div className="row" key={snap.id} data-cloud-archive={snap.id}>
                  <div className="row-main">
                    <div className="row-label">
                      <div className="row-title cloud-m-title">{snap.archive_of?.name ?? snap.name ?? snap.id}</div>
                      <div className="row-help">
                        {[
                          t("settingsPage.cloud.filter.archived"),
                          `${(snap.size_mb / 1024).toFixed(1)} GB`,
                          snap.archive_of?.until ? formatUntil(snap.archive_of.until) : null,
                        ]
                          .filter(Boolean)
                          .join(" · ")}
                      </div>
                    </div>
                    <div className="row-control">
                      <Button
                        type="button"
                        size="sm"
                        variant="subtle"
                        disabled={busyId === snap.id}
                        onClick={() => restoreSnapshot(snap)}
                      >
                        {t("settingsPage.cloud.machines.restore")}
                      </Button>
                      <Button
                        type="button"
                        size="sm"
                        variant="ghost"
                        disabled={busyId === snap.id}
                        onClick={() => deleteSnapshot(snap)}
                      >
                        {t("settingsPage.cloud.machines.delete")}
                      </Button>
                    </div>
                  </div>
                </div>
              ))
            )
          ) : filtered.length === 0 ? (
            <NoMatchRow
              title={t("settingsPage.cloud.machines.noMatches")}
              onClear={() => {
                setQuery("");
                setFilter("all");
                setPage(1);
              }}
            />
          ) : (
            <>
              {pageSlice.map((machine) => {
                const meta = machineStatusMeta(machine);
                const open = expandedId === machine.id;
                const busy = busyId === machine.id;
                const rate = finiteNumber(machine.hourly_rate_usd);
                const rateText =
                  meta.active && rate !== null && rate > 0
                    ? t("settingsPage.cloud.machines.perHour", formatMoney(rate))
                    : null;
                const sizeText = machineSizeLabel(machine);
                const snapsForMachine = snapshots.filter((s) => s.machine === machine.id);
                return (
                  <div
                    key={machine.id}
                    className={open ? "cloud-m-item is-open" : "cloud-m-item"}
                    data-cloud-machine={machine.id}
                  >
                    <div
                      className="cloud-m-row"
                      role="button"
                      tabIndex={0}
                      aria-expanded={open}
                      onClick={() => setExpandedId(open ? null : machine.id)}
                      onKeyDown={(event) => {
                        if (event.key === "Enter" || event.key === " ") {
                          event.preventDefault();
                          setExpandedId(open ? null : machine.id);
                        }
                      }}
                    >
                      <div className="row-label">
                        <div className="row-title cloud-m-title">{machineTitle(machine)}</div>
                        <div className="row-help">{[meta.label, sizeText].filter(Boolean).join(" · ")}</div>
                      </div>
                      <div className="row-control">
                        {rateText && <span className="cloud-m-rate">{rateText}</span>}
                        <span onClick={(event) => event.stopPropagation()}>
                          <Button
                            type="button"
                            size="sm"
                            variant="subtle"
                            disabled={busy || machine.status === "deleting"}
                            onClick={() => togglePower(machine)}
                          >
                            {machine.status === "failed"
                              ? t("settingsPage.cloud.machines.retry")
                              : meta.active
                                ? t("settingsPage.cloud.machines.pause")
                                : t("settingsPage.cloud.machines.resume")}
                          </Button>
                        </span>
                        <ChevronIcon open={open} />
                      </div>
                    </div>
                    {open && (
                      <MachineDrawer
                        machine={machine}
                        snapshots={snapsForMachine}
                        busy={busy}
                        onToggleKeepWarm={(on) => toggleKeepWarm(machine, on)}
                        onSetIdleHours={(hours) => setIdleHours(machine, hours)}
                        onCreateSnapshot={() => createSnapshot(machine)}
                        onRestoreSnapshot={restoreSnapshot}
                        onOpen={() => openMachine(machine)}
                        onDelete={() => deleteMachine(machine)}
                      />
                    )}
                  </div>
                );
              })}
              {totalPages > 1 && (
                <div className="cloud-pager-bar">
                  <span>
                    {t("settingsPage.cloud.machines.showing", start + 1, start + pageSlice.length, filtered.length)}
                  </span>
                  <div className="cloud-pager-controls">
                    <Button
                      type="button"
                      size="sm"
                      variant="subtle"
                      disabled={safePage <= 1}
                      onClick={() => setPage((p) => Math.max(1, p - 1))}
                    >
                      {t("settingsPage.cloud.machines.previous")}
                    </Button>
                    <span className="cloud-pager-page">
                      {safePage} / {totalPages}
                    </span>
                    <Button
                      type="button"
                      size="sm"
                      variant="subtle"
                      disabled={safePage >= totalPages}
                      onClick={() => setPage((p) => Math.min(totalPages, p + 1))}
                    >
                      {t("settingsPage.cloud.machines.next")}
                    </Button>
                  </div>
                </div>
              )}
            </>
          )}
        </div>
      </div>
    </section>
  );
}

function NoMatchRow({ title, onClear }: { title: string; onClear: () => void }) {
  return (
    <div className="row">
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">{title}</div>
          <div className="row-help">{t("settingsPage.cloud.machines.tryDifferent")}</div>
        </div>
        <Button type="button" size="sm" variant="subtle" onClick={onClear}>
          {t("settingsPage.cloud.machines.clearFilter")}
        </Button>
      </div>
    </div>
  );
}

function MachineDrawer({
  machine,
  snapshots,
  busy,
  onToggleKeepWarm,
  onSetIdleHours,
  onCreateSnapshot,
  onRestoreSnapshot,
  onOpen,
  onDelete,
}: {
  machine: CloudMachine;
  snapshots: CloudSnapshot[];
  busy: boolean;
  onToggleKeepWarm: (on: boolean) => void;
  onSetIdleHours: (hours: number) => void;
  onCreateSnapshot: () => void;
  onRestoreSnapshot: (snap: CloudSnapshot) => void;
  onOpen: () => void;
  onDelete: () => void;
}) {
  const keepLabelId = useId();
  const idleLabelId = useId();
  const health = machine.disk_health;
  const bar = health?.bar;
  const totalGb =
    bar?.total_gb ??
    (health && health.total_mb > 0
      ? Number((health.total_mb / 1024).toFixed(1))
      : machine.size?.disk_mb
        ? Math.round(machine.size.disk_mb / 1024)
        : null);
  const usedGb = bar?.used_gb ?? (health && health.total_mb > 0 ? Number((health.used_mb / 1024).toFixed(1)) : null);
  const diskPct =
    totalGb && usedGb !== null && totalGb > 0 ? Math.max(0, Math.min(100, Math.round((usedGb / totalGb) * 100))) : 0;

  const idleSeconds = machine.idle_policy?.idle_seconds ?? 0;
  const currentHours = idleSeconds <= 0 ? 0 : Math.round(idleSeconds / 3600);
  const idleSelectValue = IDLE_HOURS_OPTIONS.includes(currentHours as (typeof IDLE_HOURS_OPTIONS)[number])
    ? String(currentHours)
    : "24";

  const errorText =
    machine.error?.message ?? (machine.paused_by === "spend_cap" ? t("settingsPage.cloud.drawer.spendCapNote") : null);

  const footerMeta = [machineUptime(machine), machine.origin?.label].filter(Boolean).join(" · ");

  return (
    <div className="cloud-m-drawer">
      {errorText && <div className="cloud-drawer-note">{errorText}</div>}

      {totalGb !== null && (
        <div className="cloud-disk-block">
          <div className="cloud-disk-head">
            <span className="cloud-kv-title">{t("settingsPage.cloud.drawer.disk")}</span>
            <span className="cloud-meter-fig">
              {usedGb !== null
                ? t(
                    "settingsPage.cloud.drawer.diskOf",
                    usedGb,
                    totalGb,
                    intl.NumberFormat(locale(), { style: "percent" }).format(diskPct / 100),
                  )
                : t("settingsPage.cloud.drawer.diskAllocated", totalGb)}
            </span>
          </div>
          <div
            className="cloud-meter-track"
            role="progressbar"
            aria-label={t("settingsPage.cloud.drawer.diskUsage")}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={diskPct}
          >
            <div className="cloud-meter-fill" style={{ width: `${diskPct}%` }} />
          </div>
          {bar && bar.segments.length > 0 && (
            <div className="cloud-disk-foot">
              <span>
                {bar.segments
                  .map((seg) => `${seg.kind.charAt(0).toUpperCase() + seg.kind.slice(1)} ${seg.gb.toFixed(1)} GB`)
                  .join(" · ")}
              </span>
            </div>
          )}
        </div>
      )}

      <div className="cloud-drawer-rows">
        <div className="cloud-drawer-row">
          <span className="cloud-kv-title" id={keepLabelId}>
            {t("settingsPage.cloud.drawer.keepWarm")}
          </span>
          <Switch checked={Boolean(machine.keep)} disabled={busy} labelId={keepLabelId} onToggle={onToggleKeepWarm} />
        </div>

        <div className="cloud-drawer-row">
          <span className="cloud-kv-title" id={idleLabelId}>
            {t("settingsPage.cloud.drawer.idlePause")}
          </span>
          <Select
            value={idleSelectValue}
            disabled={busy}
            labelId={idleLabelId}
            onChange={(next) => onSetIdleHours(Number(next))}
          >
            {IDLE_HOURS_OPTIONS.map((hours) => (
              <option key={hours} value={String(hours)}>
                {hours === 0 ? t("settingsPage.cloud.drawer.never") : t("settingsPage.cloud.drawer.hours", hours)}
              </option>
            ))}
          </Select>
        </div>

        <div className="cloud-drawer-row">
          <div className="cloud-kv-inline">
            <span className="cloud-kv-title">{t("settingsPage.cloud.drawer.snapshots")}</span>
            <span className="cloud-kv-count">{snapshots.length}</span>
          </div>
          <Button type="button" size="sm" variant="subtle" disabled={busy} onClick={onCreateSnapshot}>
            {t("settingsPage.cloud.drawer.newSnapshot")}
          </Button>
        </div>

        {snapshots.length > 0 && (
          <div className="cloud-snap-list">
            {snapshots.slice(0, 3).map((snap) => (
              <div className="cloud-snap-line" key={snap.id}>
                <span className="cloud-snap-meta">
                  {snap.name || snap.id} · {formatAge(snap.created_at)} · {(snap.size_mb / 1024).toFixed(1)} GB
                </span>
                <button
                  type="button"
                  className="cloud-link-btn"
                  disabled={busy}
                  onClick={() => onRestoreSnapshot(snap)}
                >
                  {t("settingsPage.cloud.machines.restore")}
                </button>
              </div>
            ))}
          </div>
        )}
      </div>

      <div className="cloud-drawer-footer">
        <span className="row-help">{footerMeta || machine.id}</span>
        <div className="row-control">
          <Button type="button" size="sm" variant="subtle" disabled={busy} onClick={onOpen}>
            {t("settingsPage.cloud.machines.open")}
          </Button>
          <Button type="button" size="sm" variant="ghost" danger disabled={busy} onClick={onDelete}>
            {t("settingsPage.cloud.machines.delete")}
          </Button>
        </div>
      </div>
    </div>
  );
}
