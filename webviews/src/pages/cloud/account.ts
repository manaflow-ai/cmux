// The account side of the Cloud page: teams (not served yet), the plan with its limits and usage
// (`cloud.plan.get`), plan checkout (`cloud.billing.checkout`, a money action) and the one-way move
// of cmux Cloud classic machines (`cloud.migration.status` and `.start`, contract 4; "Later" is kept
// per account in this browser). The plan is read
// on sign-in and after a confirmed change that may move its usage; the page never computes a limit.
// Whether the latest payment failed (`cmux.cloud.billing.status`) is read on sign-in and each time
// the page is shown again; the page shows its notice only when the host answers true.
import { writeStorageIfChanged } from "../../ui/runtimeCache";
import type { PageClient } from "../shared/pageClient";
import type { CloudState } from "./store";
import { poolOf } from "./pool";
import {
  type PlanRefusal,
  ACTION_RUN,
  AccountOps,
  CloudOps,
  isUnsupported,
  type ActionRunResult,
  type CloudPlan,
  type CloudTeam,
  type MigrationStarted,
  type MigrationStatus,
  type BillingStatus,
  CloudActions,
  type CloudUsage,
} from "./ops";

/** `cloud.billing.off` as the Cloud app server names it. */
const BILLING_OFF = "cmux.cloud.billing_off";

export interface AccountHost {
  get(): CloudState;
  set(patch: Partial<CloudState>): void;
  /** The store's session: a reply from an older one is dropped. */
  session(): number;
  fail(op: string, error: unknown): void;
  unsupported(op: string): void;
  canChange(): boolean;
  key(): string;
}

/** The classic migration banner shows: classic machines wait to move and "Later" was not chosen. */
export function migrationBanner(state: Pick<CloudState, "migration" | "migrationDismissed">): number | undefined {
  const migration = state.migration;
  if (state.migrationDismissed || migration?.state !== "available" || migration.classic_count <= 0) return undefined;
  return migration.classic_count;
}

/** The browser key of the accounts that chose "Later" on the migration banner. */
const MIGRATION_LATER_KEY = "cmux.cloud.migration.later";
/** How many accounts the key keeps (the oldest goes first). */
const MIGRATION_LATER_MAX = 20;

/** The account a "Later" is kept for: the team the host signed in to (`cloud.auth.status`). */
export function migrationAccount(state: Pick<CloudState, "auth">): string | undefined {
  return state.auth?.signedIn ? (state.auth.team ?? "") : undefined;
}

function safeStorage(): Storage | undefined {
  try {
    return typeof localStorage === "undefined" ? undefined : localStorage;
  } catch {
    return undefined;
  }
}

const laterCache = new WeakMap<object, { raw: string | null; list: readonly string[] }>();

function readLater(storage: Pick<Storage, "getItem"> | undefined): readonly string[] {
  if (!storage) return [];
  try {
    const raw = storage.getItem(MIGRATION_LATER_KEY);
    const cached = laterCache.get(storage);
    if (cached && cached.raw === raw) return cached.list;
    const parsed: unknown = raw ? JSON.parse(raw) : [];
    const list = Array.isArray(parsed) ? parsed.filter((item): item is string => typeof item === "string") : [];
    laterCache.set(storage, { raw, list });
    return list;
  } catch {
    return [];
  }
}

/** Whether `account` chose "Later" in this browser. Storage can be absent or refuse: then no. */
export function migrationLater(
  account: string,
  storage: Pick<Storage, "getItem"> | undefined = safeStorage(),
): boolean {
  return readLater(storage).includes(account);
}

/** Keeps `account`'s "Later", so the banner stays hidden on the next page open. */
export function keepMigrationLater(
  account: string,
  storage: Pick<Storage, "getItem" | "setItem"> | undefined = safeStorage(),
): void {
  if (!storage) return;
  const prev = readLater(storage);
  const list: string[] = [];
  for (let i = 0; i < prev.length; i += 1) {
    const item = prev[i]!;
    if (item !== account) list.push(item);
  }
  list.push(account);
  if (list.length > MIGRATION_LATER_MAX) list.splice(0, list.length - MIGRATION_LATER_MAX);
  try {
    const raw = JSON.stringify(list);
    writeStorageIfChanged(storage, MIGRATION_LATER_KEY, raw);
    laterCache.set(storage, { raw, list });
  } catch {
    // A private window or a full store: the banner shows again next time, nothing else changes.
  }
}

/**
 * Whether a newer plan read lifts `refusal`: the plan changed, the spending cap is no longer reached,
 * usage is under every machine limit again, or the plan's hours allow a start again. A member budget and a locked size stay until the next
 * action or Dismiss (the plan says nothing about them).
 */
export function planLifts(refusal: PlanRefusal, before: CloudPlan | undefined, after: CloudPlan): boolean {
  if (before && before.plan_id !== after.plan_id) return true;
  switch (refusal.kind) {
    case "spend_cap":
      return after.spend_cap?.state !== "at_cap";
    case "quota_exceeded":
      return after.usage.active < after.limits.max_active && after.usage.saved < after.limits.max_saved;
    case "pool_used":
    case "pool_week_used":
      // The plan's hours allow a start again: a new month, next week's release or a raised limit on Max.
      return poolOf(after)?.may_run === true;
    case "plan_required":
    case "size_locked":
    case "member_budget":
      return false;
  }
}

/** The user moved: classic machines may be upgraded one at a time (contract 4.4). */
export function canUpgradeClassic(migration: MigrationStatus | undefined): boolean {
  return migration?.state === "moved";
}

/** The host's billing answer says the latest payment failed: a JSON `true`, nothing else. */
export function pastDue(answer: BillingStatus | null | undefined): boolean {
  return answer?.payment_past_due === true;
}

export class AccountReader {
  constructor(
    private readonly client: PageClient | null,
    private readonly host: AccountHost,
  ) {}

  /** After the machine list: teams, the plan and the migration status, each on its own. */
  async load(session: number): Promise<void> {
    const client = this.client;
    if (!client) return;
    const [teams, plan, migration, billing, usage] = await Promise.allSettled([
      client.call<CloudTeam[]>(AccountOps.teamList, {}),
      client.call<CloudPlan>(CloudOps.planGet, {}),
      client.call<MigrationStatus>(CloudOps.migrationStatus, {}),
      client.call<BillingStatus | null>(CloudOps.billingStatus, {}),
      client.call<CloudUsage>(CloudOps.usageCurrent, {}),
    ]);
    if (session !== this.host.session()) return;
    for (const [op, result] of [
      [AccountOps.teamList, teams],
      [CloudOps.planGet, plan],
      [CloudOps.migrationStatus, migration],
      [CloudOps.usageCurrent, usage],
    ] as const)
      if (result.status === "rejected" && isUnsupported(result.reason)) this.host.unsupported(op);
    const account = migrationAccount(this.host.get());
    this.host.set({
      teams: teams.status === "fulfilled" ? teams.value : [],
      plan: plan.status === "fulfilled" ? plan.value : undefined,
      planFailed: plan.status === "rejected" && !isUnsupported(plan.reason),
      migration: migration.status === "fulfilled" ? migration.value : undefined,
      paymentPastDue: billing.status === "fulfilled" && pastDue(billing.value),
      usage: usage.status === "fulfilled" ? usage.value : undefined,
      usageFailed: usage.status === "rejected" && !isUnsupported(usage.reason),
      // "Later" is kept per account across page opens.
      migrationDismissed: account !== undefined && migrationLater(account),
    });
  }

  /** Reads the plan again (usage moved). A failure keeps the plan the page has. */
  async readPlan(session: number): Promise<boolean> {
    if (!this.client || this.host.get().unavailable.includes(CloudOps.planGet)) return false;
    try {
      const before = this.host.get().plan;
      const plan = await this.client.call<CloudPlan>(CloudOps.planGet, {});
      if (session !== this.host.session()) return false;
      // A plan refusal the new plan lifts (an upgrade, a cap reset, a machine gone) is no longer true.
      const refusal = this.host.get().refusal;
      const lifted = refusal !== undefined && planLifts(refusal, before, plan);
      if (lifted) {
        this.host.set({ plan, planFailed: false, refusal: undefined });
      } else {
        this.host.set({ plan, planFailed: false });
      }
      return true;
    } catch {
      // The plan shown stays; the next change or page open reads it again. Without one, the
      // storefront reads it again on its own (Storefront.tsx, useAutoRetry).
      if (session === this.host.session() && !this.host.get().plan) this.host.set({ planFailed: true });
      return false;
    }
  }

  /**
   * Reads whether the latest payment failed again (the page is shown again: the person may have
   * paid meanwhile). A failed read hides the notice; nothing is read while signed out.
   */
  async readBilling(session: number): Promise<void> {
    if (!this.client || !this.host.get().auth?.signedIn) return;
    let paymentPastDue = false;
    try {
      paymentPastDue = pastDue(await this.client.call<BillingStatus | null>(CloudOps.billingStatus, {}));
    } catch {
      // No host op, a signed-out account or cmux.com unreachable: no notice.
    }
    if (session !== this.host.session()) return;
    if (paymentPastDue !== !!this.host.get().paymentPastDue) this.host.set({ paymentPastDue });
  }

  /**
   * Reads this month's usage again (the page is shown again, or Retry). A failure keeps the usage the page
   * has; without one, the panel shows the failure and Retry. Nothing is read while signed out or not served.
   */
  async readUsage(session: number): Promise<void> {
    if (!this.client || !this.host.get().auth?.signedIn) return;
    if (this.host.get().unavailable.includes(CloudOps.usageCurrent)) return;
    try {
      const usage = await this.client.call<CloudUsage>(CloudOps.usageCurrent, {});
      if (session === this.host.session()) this.host.set({ usage, usageFailed: false });
    } catch (error) {
      if (session !== this.host.session()) return;
      if (isUnsupported(error)) this.host.unsupported(CloudOps.usageCurrent);
      else if (!this.host.get().usage) this.host.set({ usageFailed: true });
    }
  }

  /** Manage Billing beside the payment notice: the app opens the billing page in the browser. */
  async manageBilling(): Promise<void> {
    if (!this.client) return;
    try {
      await this.client.call<ActionRunResult | null>(ACTION_RUN, { action: CloudActions.manageBilling });
    } catch (error) {
      this.host.fail(CloudActions.manageBilling, error);
    }
  }

  /** "See plans" (a plan) or Add payment method (none): the host confirms, then opens the checkout URL in
   * the browser (D-MONEY). Payments not open yet (`cloud.billing.off`) hides the button instead of failing. */
  async checkout(plan?: string): Promise<void> {
    if (!this.client || !this.host.canChange()) return;
    const key = this.host.key();
    try {
      await this.client.call<ActionRunResult | null>(ACTION_RUN, {
        action: CloudOps.billingCheckout,
        args: plan ? { plan, idempotency_key: key } : { idempotency_key: key },
      });
    } catch (error) {
      if ((error as { code?: unknown } | null)?.code === BILLING_OFF) this.host.set({ paymentOff: true });
      else this.host.fail(CloudOps.billingCheckout, error);
    }
  }

  /** "Move them": one way, per user, after the host's confirmation. The banner hides on its answer. */
  async startMigration(): Promise<void> {
    if (!this.client || !this.host.canChange()) return;
    const session = this.host.session();
    try {
      const result = await this.client.call<(ActionRunResult & Partial<MigrationStarted>) | null>(ACTION_RUN, {
        action: CloudOps.migrationStart,
        args: { idempotency_key: this.host.key() },
      });
      if (result?.confirmed === false || session !== this.host.session()) return;
      const current = this.host.get().migration;
      if (current && result?.state) this.host.set({ migration: { ...current, state: result.state } });
    } catch (error) {
      if (session === this.host.session()) this.host.fail(CloudOps.migrationStart, error);
    }
  }

  /** "Later": the banner stays hidden for this account, on this page and the next ones. */
  dismissMigration(): void {
    const account = migrationAccount(this.host.get());
    if (account !== undefined) keepMigrationLater(account);
    if (!this.host.get().migrationDismissed) this.host.set({ migrationDismissed: true });
  }
}
