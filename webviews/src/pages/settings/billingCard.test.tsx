// Settings > Accounts > Billing, on for everyone: it reads `cmux.settings.billing.summary` once and
// draws the plan as the server reports it, each meter as the CLI worked it out (used of limit, what is
// left, the bar), the card on file, and Manage (only with a card on file) or Choose a Plan; a failed
// read draws one line with Retry, and Retry reads again.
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

test("a plan with no card on file shows its usage and no Manage button", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.planNoCard)),
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-plan-name]")!.textContent).toBe("Team");
  expect(element.querySelectorAll("[data-billing-meter]").length).toBe(4);
  expect(element.querySelector("[data-billing-action]")).toBeNull();
  expect(element.querySelector("[data-billing-payment]")!.textContent).toBe("None on file");
  page.unmount();
});

test("on, mid-period: the plan, every meter as the CLI sent it, and the card on file", async () => {
  const page = await renderCard(<BillingCard />);
  const element = card(page.container)!;
  expect(reads(page.provider.log)).toEqual(["cmux.settings.billing.summary"]);
  expect(element.dataset.billingPlan).toBe("next_pro");
  expect(element.querySelector("[data-billing-plan-name]")!.textContent).toBe("Pro");
  expect(element.textContent).toContain("This period ends");
  const meters = [...element.querySelectorAll<HTMLElement>("[data-billing-meter]")].map(
    (row) => row.dataset.billingMeter,
  );
  expect(meters).toEqual(["machine_hours", "machines_running", "memory", "saved_machines", "spend_past_plan"]);
  const hours = element.querySelector('[data-billing-meter="machine_hours"]')!;
  expect(hours.querySelector("[data-billing-figure]")!.textContent).toBe("42.5 hr of 100 hr");
  expect(hours.querySelector("[data-billing-note]")!.textContent).toBe("57.5 hr left");
  expect(hours.querySelector<HTMLElement>('[role="meter"] div')!.style.width).toBe("42.5%");
  // Memory has no limit on the plan: the figure alone, no bar.
  const memory = element.querySelector('[data-billing-meter="memory"]')!;
  expect(memory.querySelector('[role="meter"]')).toBeNull();
  expect(memory.querySelector("[data-billing-note]")!.textContent).toBe("No limit on this plan");
  expect(element.querySelector("[data-billing-payment]")!.textContent).toBe("Visa ending in 4242");
  expect(element.querySelector('[data-billing-action="manage"]')).not.toBeNull();
  page.unmount();
});

test("Manage Plan and Payment opens the billing portal; no plan offers Choose a Plan", async () => {
  const page = await renderCard(<BillingCard />);
  await act(async () => card(page.container)!.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  expect(
    page.provider.log.some(
      (call) =>
        call.op === "cmux.app.action.run" && (call.params as { action?: string }).action === "billing.openPortal",
    ),
  ).toBe(true);
  page.unmount();

  const free = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.noPlan)),
  });
  const element = card(free.container)!;
  expect(element.dataset.billingPlan).toBe("none");
  expect(element.textContent).toContain("No plan");
  expect(element.querySelectorAll("[data-billing-meter]").length).toBe(0);
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="choose"]')!.click());
  expect(
    free.provider.log.some(
      (call) =>
        call.op === "cmux.app.action.run" && (call.params as { action?: string }).action === "palette.pro.upgrade",
    ),
  ).toBe(true);
  free.unmount();
});

test("over a limit: the meter says so, and a missing read offers Retry", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.overLimit)),
  });
  const element = card(page.container)!;
  const hours = element.querySelector<HTMLElement>('[data-billing-meter="machine_hours"]')!;
  expect(hours.dataset.billingState).toBe("over");
  expect(hours.querySelector("[data-billing-note]")!.textContent).toBe("Limit reached");
  expect(element.querySelector("[data-billing-partial]")!.textContent).toContain("Some usage couldn't be read.");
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
  expect(card(page.container)!.querySelector("[data-billing-plan-name]")!.textContent).toBe("Pro");
  page.unmount();
});

test("a billing button that fails says why under the plan, not nothing", async () => {
  const page = await renderCard(<BillingCard />, {
    mock: { failing: { "cmux.app.action.run": "cmux.action.failed" } },
  });
  await act(async () => card(page.container)!.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(card(page.container)!.querySelector("[data-billing-action-error]")!.textContent!.length).toBeGreaterThan(0);
  page.unmount();
});
