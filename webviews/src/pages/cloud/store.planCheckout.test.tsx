import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import type { Strings } from "../shared/i18n";
import { importWithDom } from "../../../test/support/importWithDom";
const { MockCloudProvider } = await importWithDom(() => import("./mockProvider"));
const { ACTION_RUN, CloudOps, PLANS_URL } = await importWithDom(() => import("./ops"));
const { CloudStore } = await importWithDom(() => import("./store"));
const { PlanNotice } = await importWithDom(() => import("./Notices"));

// Leo, 2026-11-30: "why didnt we do the stripe like how we do the current classic pricing?" "See plans" runs the
// plan's checkout (`cloud.billing.checkout {plan}`), which the platform answers with cmux.com's classic checkout.

const settle = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve();
};
const strings: Strings = {
  language: "en",
  t: (key) => (key === "plan.seePlans" ? "See plans" : key),
  format: (key) => key,
};
const refusal = { kind: "plan_required" as const, plan: "next_plus" };

test("See plans with a plan runs the plan checkout through the host", async () => {
  const provider = new MockCloudProvider();
  const store = new CloudStore(provider);
  const unsubscribe = store.subscribe(() => undefined);
  await settle();
  await store.checkoutPlan("next_pro");
  const checkout = provider.calls.find(
    (call) => call.op === ACTION_RUN && (call.params as { action?: string }).action === CloudOps.billingCheckout,
  );
  expect((checkout?.params as { args?: Record<string, unknown> } | undefined)?.args).toMatchObject({
    plan: "next_pro",
  });
  unsubscribe();
});

test("payments not open turn See plans back into the plans page link", async () => {
  const provider = new MockCloudProvider();
  provider.billingOff = true;
  const store = new CloudStore(provider);
  const unsubscribe = store.subscribe(() => undefined);
  await settle();
  await store.checkoutPlan("next_plus");
  await settle();
  expect(store.getSnapshot().paymentOff).toBe(true);
  unsubscribe();
});

test("the plan notice is a checkout button with a checkout, else the plans link", () => {
  const button = renderToStaticMarkup(<PlanNotice refusal={refusal} strings={strings} onCheckout={() => undefined} />);
  expect(button).toContain("See plans");
  expect(button).not.toContain(PLANS_URL);
  const link = renderToStaticMarkup(<PlanNotice refusal={refusal} strings={strings} />);
  expect(link).toContain(PLANS_URL);
  const off = renderToStaticMarkup(
    <PlanNotice refusal={refusal} strings={strings} onCheckout={() => undefined} paymentOff />,
  );
  expect(off).toContain(PLANS_URL);
});
