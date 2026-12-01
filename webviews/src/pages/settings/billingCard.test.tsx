// Settings > Accounts > Billing (labs.billingUsage). Off by default, the card draws nothing and reads
// nothing; on, it reads `cmux.settings.billing.summary` once and draws the plan, each meter as the CLI
// worked it out (used of limit, what is left, the bar), the card on file, and Manage or Choose a Plan;
// a failed read draws one line with Retry, and Retry reads again.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { act } from "react";
import { mockBilling } from "./mockBilling";
import { rowsByKey, schema, type SchemaRow } from "./schema";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { BillingCard, BILLING_LAB } = await import("./components/BillingCard");

/** The Labs row when the checked-in export (settings-schema.json, regenerated on a Mac) does not
 * have it yet, shaped like the other Labs toggles; a no-op once the export lists it. */
beforeAll(() => {
  if (rowsByKey.has(BILLING_LAB)) return;
  const like = schema.rows.find(
    (row) => row.section === "advanced" && row.kind === "toggle" && row.key.startsWith("labs."),
  );
  if (!like) throw new Error("no Labs toggle to copy");
  const row: SchemaRow = {
    ...structuredClone(like),
    key: BILLING_LAB,
    path: ["labs", "billingUsage"],
    default: false,
    title: { key: "settings.labs.billingUsage", text: "Billing and Usage" },
    help: {
      key: "settings.labs.billingUsage.help",
      text: "Show your plan and this period's usage in Settings > Accounts.",
    },
  };
  schema.rows.push(row);
  (rowsByKey as Map<string, SchemaRow>).set(row.key, row);
});

const on = { mock: { values: { [BILLING_LAB]: true } } };
const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="billing"]');
const reads = (log: Array<{ op: string }>) =>
  log.filter((call) => call.op === "cmux.settings.billing.summary").map((call) => call.op);

test("off by default the card draws nothing and reads nothing", async () => {
  const page = await renderCard(<BillingCard />);
  expect(card(page.container)).toBeNull();
  expect(reads(page.provider.log)).toEqual([]);
  page.unmount();
});

test("on, mid-period: the plan, every meter as the CLI sent it, and the card on file", async () => {
  const page = await renderCard(<BillingCard />, on);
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
  const page = await renderCard(<BillingCard />, on);
  await act(async () => card(page.container)!.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  expect(
    page.provider.log.some(
      (call) =>
        call.op === "cmux.app.action.run" && (call.params as { action?: string }).action === "billing.openPortal",
    ),
  ).toBe(true);
  page.unmount();

  const free = await renderCard(<BillingCard />, {
    ...on,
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
    ...on,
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
  const page = await renderCard(<BillingCard />, { ...on, setup: (provider) => void (provider.billing = null) });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-failed]")!.textContent).toContain("Couldn't load your plan and usage.");
  page.provider.billing = structuredClone(mockBilling.midUsage);
  await act(async () => element.querySelector<HTMLElement>("[data-billing-failed] button")!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(reads(page.provider.log).length).toBe(2);
  expect(card(page.container)!.querySelector("[data-billing-plan-name]")!.textContent).toBe("Pro");
  page.unmount();
});
