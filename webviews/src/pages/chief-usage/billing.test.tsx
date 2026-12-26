import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import type { Strings } from "../shared/i18n";
import { pageError, type PageClient } from "../shared/pageClient";
import { mockBilling } from "../settings/mockBilling";
import { BillingStore, type BillingSummary, UsageBillingOps } from "./billing";
import { MockUsageBillingProvider } from "./mockProvider";
import { ChiefUsageStore } from "./store";
import { UsageBillingPage } from "./UsageBillingPage";

// Usage & Billing's plan read (BillingStore) and what the page says for each answer. Review of #77030: credits
// showed as dollars, a failed or partial read showed as zero or kept the last account's plan, every app switch
// started a read, and a reload dropped a button's busy or failed state.

const settle = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve();
};

const strings: Strings = {
  language: "en",
  t: (key) => key,
  format: (key, ...args) => `${key}(${args.join(",")})`,
};

/** A client whose summary reads the test answers one at a time, in any order. */
class ScriptedClient implements PageClient {
  readonly pending: { resolve: (value: unknown) => void; reject: (error: unknown) => void }[] = [];
  actions: unknown[] = [];
  actionResult: "ok" | "fail" | "hold" = "ok";
  private held: (() => void) | undefined;

  async call<R>(op: string, params: unknown): Promise<R> {
    if (op === UsageBillingOps.actionRun) {
      this.actions.push(params);
      if (this.actionResult === "fail") throw pageError("cmux.action.failed", "no");
      if (this.actionResult === "hold") await new Promise<void>((resolve) => (this.held = resolve));
      return {} as R;
    }
    return new Promise<R>((resolve, reject) => this.pending.push({ resolve: resolve as (v: unknown) => void, reject }));
  }

  release() {
    this.held?.();
  }

  async subscribe(): Promise<() => void> {
    return () => {};
  }

  handle(): () => void {
    return () => {};
  }
}

/** A retry clock the test runs by hand: no real waits. */
const manualClock = () => {
  const due: (() => void)[] = [];
  const schedule = (run: () => void) => {
    due.push(run);
    return 0 as unknown as ReturnType<typeof setTimeout>;
  };
  return { schedule, due, runAll: () => due.splice(0).forEach((run) => run()) };
};

const withMissing = (summary: BillingSummary, missing: string[]): BillingSummary => ({ ...summary, missing });

test("a signed-out reply drops the last account's plan and does not retry", async () => {
  const clock = manualClock();
  const client = new ScriptedClient();
  const store = new BillingStore(client, undefined, clock.schedule);
  void store.load();
  client.pending[0]!.resolve(mockBilling.midUsage);
  await settle();
  expect(store.getSnapshot().summary?.plan_id).toBe(mockBilling.midUsage.plan_id);

  void store.load();
  client.pending[1]!.reject(pageError("not_signed_in", "Sign in to cmux first."));
  await settle();
  expect(store.getSnapshot().summary).toBeUndefined();
  expect(store.getSnapshot().failed).toEqual({ signedOut: true });
  expect(clock.due.length).toBe(0);
  expect(client.pending.length).toBe(2);
});

test("any other failure keeps the plan, marks it failed and reads again by itself", async () => {
  const clock = manualClock();
  const client = new ScriptedClient();
  const store = new BillingStore(client, undefined, clock.schedule);
  void store.load();
  client.pending[0]!.resolve(mockBilling.midUsage);
  await settle();
  void store.load();
  client.pending[1]!.reject(pageError("cmux.billing.unavailable", "offline"));
  await settle();
  expect(store.getSnapshot().summary?.plan_id).toBe(mockBilling.midUsage.plan_id);
  expect(store.getSnapshot().failed).toEqual({ signedOut: false });
  expect(clock.due.length).toBe(1);
  clock.runAll();
  expect(client.pending.length).toBe(3);
  client.pending[2]!.resolve(mockBilling.midUsage);
  await settle();
  expect(store.getSnapshot().failed).toBeUndefined();
});

test("an older reply that lands after a newer one is ignored", async () => {
  const client = new ScriptedClient();
  const store = new BillingStore(client);
  void store.load();
  void store.load();
  client.pending[1]!.resolve(mockBilling.overLimit);
  await settle();
  client.pending[0]!.resolve(mockBilling.noPlan);
  await settle();
  expect(store.getSnapshot().summary?.plan_id).toBe(mockBilling.overLimit.plan_id);
});

test("an action is busy while it runs, says when it failed, and a reload keeps both", async () => {
  const client = new ScriptedClient();
  const store = new BillingStore(client);
  void store.load();
  client.pending[0]!.resolve(mockBilling.midUsage);
  await settle();

  client.actionResult = "hold";
  const running = store.run("billing.openPortal");
  await settle();
  expect(store.getSnapshot().busy).toBe(true);
  void store.load();
  client.pending[1]!.resolve(mockBilling.midUsage);
  await settle();
  expect(store.getSnapshot().busy).toBe(true);
  client.release();
  await running;
  expect(store.getSnapshot().busy).toBe(false);

  client.actionResult = "fail";
  await store.run("billing.openPortal");
  expect(store.getSnapshot().actionFailed).toBe(true);
  void store.load();
  client.pending[2]!.resolve(mockBilling.midUsage);
  await settle();
  expect(store.getSnapshot().actionFailed).toBe(true);
});

test("coming back reads again only after the page was away, and at most once in 30 s", async () => {
  const client = new ScriptedClient();
  let now = 1_000_000;
  const store = new BillingStore(client, () => now);
  void store.load();
  expect(client.pending.length).toBe(1);

  store.reloadIfAway();
  expect(client.pending.length).toBe(1);
  store.leave();
  now += 10_000;
  store.reloadIfAway();
  expect(client.pending.length).toBe(1);
  store.leave();
  now += 30_000;
  store.reloadIfAway();
  store.reloadIfAway();
  expect(client.pending.length).toBe(2);
});

async function page(state: ConstructorParameters<typeof MockUsageBillingProvider>[0], summary?: BillingSummary) {
  const provider = new MockUsageBillingProvider(state, "none");
  const client: PageClient = summary
    ? {
        call: async <R,>(op: string, params: unknown) =>
          op === UsageBillingOps.summary ? (summary as R) : provider.call<R>(op, params),
        subscribe: provider.subscribe.bind(provider),
        handle: provider.handle.bind(provider),
      }
    : provider;
  const billing = new BillingStore(client);
  const chief = new ChiefUsageStore(client, { window: "30d" });
  await billing.load();
  await settle();
  return renderToStaticMarkup(<UsageBillingPage billing={billing} chief={chief} strings={strings} />);
}

test("signed out: the page asks to sign in and shows no plan", async () => {
  const html = await page("signedOut");
  expect(html).toContain("data-usage-signed-out");
  expect(html).not.toContain("data-usage-plan-name");
});

test("no plan: Choose Plan, and no subtitle under it", async () => {
  const html = await page("noPlan");
  expect(html).toContain('data-usage-action="choose-plan"');
  expect(html).not.toContain("usage.plan.noneHelp");
});

test("a partial read says the part failed with Retry instead of showing zero", async () => {
  const html = await page("midUsage", withMissing(mockBilling.midUsage, ["machines"]));
  expect(html).toContain('data-usage-failed="cloud"');
  expect(html).not.toContain("usage.cloud.none");
});

test("top-up credits are credits, not dollars", async () => {
  const html = await page("inferenceCredits");
  expect(html).toContain("data-usage-credits");
  expect(html).toContain("usage.unit.credits(");
});

test("Usage & Billing excludes legacy machine wallets from model credits", async () => {
  const fixture = structuredClone(mockBilling.inferenceCredits);
  const machine = { kind: "machine_minutes" as const, balance: 400 };
  fixture.account_usage!.credits = [machine, { kind: "inference", balance: 640 }];
  expect(await page("inferenceCredits", fixture)).toContain("usage.unit.credits(640)");
  fixture.account_usage!.credits = [machine];
  expect(await page("inferenceCredits", fixture)).not.toContain("data-usage-credits");
});

test("a test-mode plan says so, and meters without a limit have no line under them", async () => {
  const html = await page("midUsage", { ...mockBilling.midUsage, test_mode: true });
  expect(html).toContain("data-usage-test-mode");
  expect(html).not.toContain("usage.meter.noLimit");
});
