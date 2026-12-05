// Settings > Accounts > Billing, on for everyone: it reads `cmux.settings.billing.summary`, draws
// the plan as the server reports it, each meter as the CLI worked it out (used of limit, what is
// left, the bar), the card on file, and quick actions to choose/upgrade a plan or open the billing
// portal. A failed read draws one line with Retry, and Retry reads again.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { mockBilling } from "./mockBilling";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { BillingCard } = await import("./components/BillingCard");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="billing"]');
const reads = (log: Array<{ op: string }>) =>
  log.filter((call) => call.op === "cmux.settings.billing.summary").map((call) => call.op);

test("a plan with no card on file shows its usage and Manage Billing", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.planNoCard)),
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-plan-name]")!.textContent).toBe("cmux Team");
  expect(element.querySelectorAll("[data-billing-meter]").length).toBe(4);
  const memory = element.querySelector('[data-billing-meter="memory"]')!;
  expect(memory.querySelector('[role="meter"]')).toBeNull();
  expect(memory.querySelector("[data-billing-note]")!.textContent).toBe("No limit on this plan");
  expect(element.querySelector('[data-billing-action="manage"]')!.textContent).toBe("Manage Billing");
  expect(element.querySelector('[data-billing-action="upgrade"]')).toBeNull();
  expect(element.querySelector("[data-billing-payment]")!.textContent).toBe("None on file");
  page.unmount();
});

test("on, mid-period NEXT Pro: accurate meters, Upgrade and Manage Billing actions, and card on file", async () => {
  const page = await renderCard(<BillingCard />);
  const element = card(page.container)!;
  expect(reads(page.provider.log)).toEqual(["cmux.settings.billing.summary"]);
  expect(element.dataset.billingPlan).toBe("next_pro");
  expect(element.querySelector("[data-billing-plan-name]")!.textContent).toBe("cmux NEXT Pro");
  expect(element.textContent).toContain("This period ends");
  const meters = [...element.querySelectorAll<HTMLElement>("[data-billing-meter]")].map(
    (row) => row.dataset.billingMeter,
  );
  expect(meters).toEqual(["machine_hours", "machines_running", "memory", "saved_machines"]);
  const hours = element.querySelector('[data-billing-meter="machine_hours"]')!;
  expect(hours.querySelector("[data-billing-figure]")!.textContent).toBe("312.5 hr of 937.5 hr");
  expect(hours.querySelector("[data-billing-note]")!.textContent).toBe("625 hr left");
  expect(element.querySelector("[data-billing-payment]")!.textContent).toBe("Visa ending in 4242");

  // Upgrade starts checkout for the next tier (`next_max`).
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="upgrade"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun[0]).toEqual({
    action: "palette.pro.upgrade",
    args: { plan: "next_max", source: "settings" },
  });

  // Manage Billing opens the billing portal.
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun[1]).toEqual({
    action: "billing.openPortal",
    args: {},
  });
  page.unmount();
});

test("no plan: no meters and Choose Plan starts NEXT Plus checkout", async () => {
  const free = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.noPlan)),
  });
  const element = card(free.container)!;
  expect(element.dataset.billingPlan).toBe("none");
  expect(element.textContent).toContain("No plan");
  expect(element.querySelectorAll("[data-billing-meter]").length).toBe(0);
  expect(element.querySelector('[data-billing-action="manage"]')).toBeNull();
  const choose = element.querySelector<HTMLElement>('[data-billing-action="choose-plan"]')!;
  expect(choose.textContent).toBe("Choose Plan");
  await act(async () => choose.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(free.provider.actionsRun).toEqual([
    { action: "palette.pro.upgrade", args: { plan: "next_plus", source: "settings" } },
  ]);
  free.unmount();
});

test("NEXT Max over a limit: shows spend past plan, Limit reached, and partial-read Retry", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.overLimit)),
  });
  const element = card(page.container)!;
  const hours = element.querySelector<HTMLElement>('[data-billing-meter="machine_hours"]')!;
  expect(hours.dataset.billingState).toBe("over");
  expect(hours.querySelector("[data-billing-note]")!.textContent).toBe("Limit reached");
  const spend = element.querySelector<HTMLElement>('[data-billing-meter="spend_past_plan"]')!;
  expect(spend.dataset.billingState).toBe("near");
  expect(spend.querySelector("[data-billing-figure]")!.textContent).toBe("$82.40 of $100.00");
  expect(element.querySelector('[data-billing-action="upgrade"]')).toBeNull();
  expect(element.querySelector('[data-billing-action="manage"]')).not.toBeNull();
  expect(element.querySelector("[data-billing-partial]")!.textContent).toContain("Some usage couldn't be read.");
  page.unmount();
});

test("a failed billing action shows an inline error", async () => {
  const page = await renderCard(<BillingCard />, {
    mock: { failing: { "cmux.app.action.run": "cmux.page.unavailable" } },
  });
  const element = card(page.container)!;
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(element.querySelector("[data-billing-action-error]")!.textContent).toContain("Couldn’t open billing.");
  page.unmount();
});

test("a failed read draws one line with Try Again, which reads again", async () => {
  const page = await renderCard(<BillingCard />, { setup: (provider) => void (provider.billing = null) });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-failed]")!.textContent).toContain("Couldn't load your plan and usage.");
  page.provider.billing = structuredClone(mockBilling.midUsage);
  await act(async () => element.querySelector<HTMLElement>("[data-billing-failed] button")!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(reads(page.provider.log).length).toBe(2);
  expect(card(page.container)!.querySelector("[data-billing-plan-name]")!.textContent).toBe("cmux NEXT Pro");
  page.unmount();
});

test("signed out: one plain line asks to sign in, with no buttons", async () => {
  const page = await renderCard(<BillingCard />, {
    mock: { failing: { "cmux.settings.billing.summary": "cloud.signed_out" } },
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-signed-out]")!.textContent).toBe(
    "Sign in to cmux to see your plan and usage.",
  );
  expect(element.querySelector("button")).toBeNull();
  page.unmount();
});

test("How usage counts, this period and machine hours by day draw the CLI's numbers", async () => {
  const page = await renderCard(<BillingCard />);
  const element = card(page.container)!;
  const rates = element.querySelector("[data-billing-rates]")!;
  expect(rates.textContent).toContain("How usage counts");
  expect(rates.querySelector('[data-billing-line="time-left"]')!.textContent).toBe(
    "Machine time leftAbout 625 hr on 4 CPU / 16 GB",
  );
  expect(rates.querySelector('[data-billing-line="disk"]')!.textContent).toContain("per GB-month, running or paused");
  // No overage rate on this plan: no "Past the plan" line.
  expect(rates.querySelector('[data-billing-line="overage"]')).toBeNull();
  const period = element.querySelector('[data-billing-period="2026-12"]')!;
  expect(period.querySelector('[data-billing-line="vcpu"]')!.textContent).toBe(
    "Awake vCPU time1,250 vCPU-hours (312.5 hr standard)",
  );
  const byDay = element.querySelector("[data-billing-by-day]")!;
  expect(byDay.querySelectorAll("[data-billing-day]").length).toBe(30);
  expect(byDay.textContent).toContain("Busiest day:");
  expect(byDay.querySelector("[data-billing-by-day-partial]")).toBeNull();
  page.unmount();
});

test("a quiet month says no machine was awake; hidden machines say the days may read low", async () => {
  const quiet = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.quietMonth)),
  });
  const quietDays = card(quiet.container)!.querySelector("[data-billing-by-day]")!;
  expect(quietDays.querySelectorAll("[data-billing-day]").length).toBe(0);
  expect(quietDays.textContent).toContain("No machine was awake in this time.");
  quiet.unmount();

  const hidden = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.hiddenMachines)),
  });
  expect(card(hidden.container)!.querySelector("[data-billing-by-day-partial]")).not.toBeNull();
  hidden.unmount();
});
