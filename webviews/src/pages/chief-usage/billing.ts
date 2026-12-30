// Usage & Billing's plan and Cloud half: the account's plan, this period's meters and the included
// models' use, read through `cmux.settings.billing.summary` (the bundled `cmux --json billing usage`,
// cmux-tui cli/billing_usage.rs, which works out every meter; the app's SettingsBillingUsage relays it,
// as it does for Settings > Accounts > Billing). The page draws the numbers; it computes none.
// It reads on start, on Refresh and when the person comes back to the page after it was hidden or in the
// background (checkout or the billing portal in the browser), at most once every 30 s (reloadIfAway). A failed
// read (not a signed-out one) reads again by itself with jittered backoff while the page is shown; the page says
// so only once the failure lasts (useLasting). Signed out drops the last account's plan.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { isPageError, type PageClient } from "../shared/pageClient";
import type { AccountUsage, BillingMeter, BillingSummary } from "../settings/ops";

export type { AccountUsage, BillingMeter, BillingSummary };

export const UsageBillingOps = {
  /** `{}` → `BillingSummary`. */
  summary: "cmux.settings.billing.summary",
  /** `{action, args}`: a registry action the page may run (PageDescriptor.chiefUsage's `actions`). */
  actionRun: "cmux.app.action.run",
} as const;

/** The catalog actions the page's buttons run. */
export type UsageBillingAction =
  | "palette.pro.upgrade"
  | "billing.openPortal"
  | "palette.openCloudPane"
  | "accounts.show";

/** The meters about the AI models a plan includes; the rest are Cloud machines. */
export const MODEL_METERS: ReadonlySet<BillingMeter["id"]> = new Set(["ai_models"]);

export interface BillingSnapshot {
  summary?: BillingSummary;
  loading: boolean;
  /** The read failed; `signedOut` when no one is signed in to cmux. */
  failed?: { signedOut: boolean };
  /** A button's action did not run. */
  actionFailed?: boolean;
  /** A button's action is on its way. */
  busy?: boolean;
  /** The page has no host to ask. */
  unavailable?: boolean;
}

/** The read's refusal codes that mean no one is signed in to cmux (the app's Cloud ops and the cmux API). */
const SIGNED_OUT = /signed_out|not_signed_in|unauthenticated/;
const EMPTY_PARAMS: Record<string, unknown> = {};
const NOOP = () => {};
const defaultNow = (): number => Date.now();
const defaultSchedule = (run: () => void, ms: number): ReturnType<typeof setTimeout> => setTimeout(run, ms);

export class BillingStore {
  private snapshot: BillingSnapshot = { loading: true };
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private request = 0;
  private attempt = 0;
  private retryCleanup: (() => void) | undefined;
  private lastLoad = Number.NEGATIVE_INFINITY;
  private away = false;

  constructor(
    private readonly client: PageClient | null,
    private readonly now: () => number = defaultNow,
    /** When the retry after a failure runs (tests pass their own clock). */
    private readonly schedule: (run: () => void, ms: number) => ReturnType<typeof setTimeout> = defaultSchedule,
  ) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  getSnapshot = () => this.snapshot;

  /** Reads the plan and meters; the last answer stays on screen while the next loads. */
  async load(): Promise<void> {
    if (!this.client) return this.set({ loading: false, unavailable: true });
    const id = ++this.request;
    this.lastLoad = this.now();
    this.clearRetry();
    this.set({ ...this.snapshot, loading: true });
    try {
      const summary = await this.client.call<BillingSummary>(UsageBillingOps.summary, EMPTY_PARAMS);
      if (id !== this.request) return;
      this.attempt = 0;
      // A reload keeps a button's action state: an action under way stays busy, a failed one stays said.
      const { busy, actionFailed } = this.snapshot;
      const next: BillingSnapshot = { summary, loading: false };
      if (busy) next.busy = busy;
      if (actionFailed) next.actionFailed = actionFailed;
      this.set(next);
    } catch (error) {
      if (id !== this.request) return;
      const code = isPageError(error) ? `${error.code} ${error.message}` : "";
      const signedOut = SIGNED_OUT.test(code);
      // Signed out: the last account's plan is no one's now. Any other failure keeps it, marked failed.
      const next: BillingSnapshot = { ...this.snapshot, loading: false, failed: { signedOut } };
      if (signedOut) delete next.summary;
      this.set(next);
      // Signing in is the person's to do; anything else reads again on its own while the page is shown.
      if (!signedOut) this.retryLater();
    }
  }

  /** The page went to the background or was hidden (the person left for the browser or another app). */
  leave() {
    this.away = true;
  }

  /** The page is back in front: reads again if it was away and the last read is over 30 s old. */
  reloadIfAway(minIntervalMs = 30_000) {
    if (!this.away) return;
    this.away = false;
    if (this.now() - this.lastLoad >= minIntervalMs) void this.load();
  }

  /** Stops any pending failure retry and detaches its visibility listener. */
  stop() {
    this.request += 1;
    this.clearRetry();
  }

  private clearRetry() {
    this.retryCleanup?.();
    this.retryCleanup = undefined;
  }

  /** The next read after a failure: 1 s, 2 s, 4 s … up to a minute, each jittered by half. */
  private retryLater() {
    this.clearRetry();
    const delay = Math.min(60_000, 1_000 * 2 ** this.attempt++) * (0.5 + Math.random() * 0.5);
    const start = this.now();
    const dueAt = start + delay;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe: () => void = NOOP;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      if (this.retryCleanup === cleanup) this.retryCleanup = undefined;
      if (typeof document === "undefined" || !isPageHidden(document)) void this.load();
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        fire();
        return;
      }
      // timeout: backoff retry after billing read failure; hibernates while hidden.
      timer = this.schedule(() => {
        timer = undefined;
        fire();
      }, left);
    };
    const cleanup = () => {
      done = true;
      clear();
      unsubscribe();
    };
    this.retryCleanup = cleanup;
    if (typeof document === "undefined" || !isPageHidden(document)) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(this.now());
      });
    }
  }

  /** Runs one of the page's actions (upgrade, the billing portal, Cloud, Accounts). */
  async run(action: UsageBillingAction, args: Record<string, unknown> = EMPTY_PARAMS): Promise<void> {
    if (!this.client) return;
    this.set({ ...this.snapshot, busy: true, actionFailed: false });
    try {
      await this.client.call(UsageBillingOps.actionRun, { action, args });
      this.set({ ...this.snapshot, busy: false });
    } catch {
      this.set({ ...this.snapshot, busy: false, actionFailed: true });
    }
  }

  private set(snapshot: BillingSnapshot) {
    this.snapshot = snapshot;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const listeners = this.listenersSnapshot;
    for (let i = 0; i < listeners.length; i += 1) listeners[i]!();
  }
}

/** The account's top-up credits: one balance, or the sum of an older backend's wallets; null without any. */
export function creditBalance(usage: AccountUsage | null | undefined): number | null {
  if (!usage) return null;
  const credits = usage.credits;
  let balance = 0;
  if (Array.isArray(credits)) {
    for (let i = 0; i < credits.length; i += 1) balance += credits[i]!.balance;
  } else {
    balance = credits.balance;
  }
  return balance > 0 ? balance : null;
}
