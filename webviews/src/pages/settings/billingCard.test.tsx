// Settings > Accounts > Billing, on for everyone: it reads `cmux.settings.billing.summary` and draws the plan as
// the server reports it, one button that opens the billing page on cmux.com, and two usage rows a person reads at
// a glance (Model usage, Cloud machine time), with the rest under Details. Nothing is bought on the card. A failed
// read draws one line with Retry, and Retry reads again.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { mockBilling } from "./mockBilling";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard, renderPage } = await import("./testing");
const { BillingCard } = await import("./components/BillingCard");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="billing"]');
const reads = (log: Array<{ op: string }>) =>
  log.filter((call) => call.op === "cmux.settings.billing.summary").map((call) => call.op);

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const openDetails = async (element: HTMLElement) => {
  await act(async () => element.querySelector<HTMLElement>("[data-billing-details] button")!.click());
  await settle();
};
const text = (element: Element | null, selector: string) => element?.querySelector(selector)?.textContent;

test("a plan: its name and when the period ends, Cloud machine time as the one meter, one button", async () => {
  const page = await renderCard(<BillingCard />);
  const element = card(page.container)!;
  expect(reads(page.provider.log)).toEqual(["cmux.settings.billing.summary"]);
  expect(element.dataset.billingPlan).toBe("next_pro");
  expect(text(element, "[data-billing-plan-name]")).toBe("cmux NEXT Pro");
  expect(element.textContent).toContain("This period ends");
  // One meter on the card: machine time. The others are under Details.
  const meters = () =>
    [...element.querySelectorAll<HTMLElement>("[data-billing-meter]")].map((row) => row.dataset.billingMeter);
  expect(meters()).toEqual(["machine_hours"]);
  const hours = element.querySelector('[data-billing-meter="machine_hours"]')!;
  expect(hours.textContent).toStartWith("Cloud machine time");
  expect(text(hours, "[data-usage-figure]")).toBe("312.5 hr of 937.5 hr");
  expect(text(hours, "[data-usage-note]")).toBe("625 hr left");
  expect(text(element, "[data-billing-payment]")).toBe("Visa ending in 4242");
  // The card's one button opens the billing page; nothing starts a checkout from here.
  const buttons = [...element.querySelectorAll<HTMLElement>("button")].map((button) => button.textContent);
  expect(buttons).toEqual(["Manage subscription", "Details"]);
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  await settle();
  expect(page.provider.actionsRun).toEqual([{ action: "billing.openPortal", args: {} }]);
  await openDetails(element);
  expect(meters()).toEqual(["machine_hours", "machines_running", "memory", "saved_machines"]);
  page.unmount();
});

test("a plan with no card on file shows its usage and Manage subscription", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.planNoCard)),
  });
  const element = card(page.container)!;
  expect(text(element, "[data-billing-plan-name]")).toBe("cmux Team");
  expect(text(element, '[data-billing-action="manage"]')).toBe("Manage subscription");
  expect(text(element, "[data-billing-payment]")).toBe("None on file");
  await openDetails(element);
  const memory = element.querySelector('[data-billing-meter="memory"]')!;
  expect(memory.querySelector('[role="meter"]')).toBeNull();
  expect(text(memory, "[data-usage-note]")).toBe("No limit on this plan");
  page.unmount();
});

test("no plan: no usage, and Choose Plan opens the billing page", async () => {
  const free = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.noPlan)),
  });
  const element = card(free.container)!;
  expect(element.dataset.billingPlan).toBe("none");
  expect(element.textContent).toContain("No plan");
  expect(element.querySelectorAll("[data-billing-meter]").length).toBe(0);
  expect(element.querySelector("[data-billing-details]")).toBeNull();
  const choose = [...element.querySelectorAll<HTMLElement>("button")];
  expect(choose.map((button) => button.textContent)).toEqual(["Choose Plan"]);
  await act(async () => choose[0]!.click());
  await settle();
  expect(free.provider.actionsRun).toEqual([{ action: "billing.openPortal", args: {} }]);
  free.unmount();
});

test("NEXT Max over a limit: Limit reached on machine time, spend past the plan under Details, partial-read Retry", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.overLimit)),
  });
  const element = card(page.container)!;
  const hours = element.querySelector<HTMLElement>('[data-billing-meter="machine_hours"]')!;
  expect(hours.dataset.billingState).toBe("over");
  expect(text(hours, "[data-usage-note]")).toBe("Limit reached");
  expect(text(element, "[data-billing-partial]")).toContain("Some usage couldn't be read.");
  await openDetails(element);
  const spend = element.querySelector<HTMLElement>('[data-billing-meter="spend_past_plan"]')!;
  expect(spend.dataset.billingState).toBe("near");
  expect(text(spend, "[data-usage-figure]")).toBe("$82.40 of $100.00");
  page.unmount();
});

test("a plan with AI models included shows their month's use of its amount under Details", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.includedModels)),
  });
  const element = card(page.container)!;
  await openDetails(element);
  const models = element.querySelector<HTMLElement>('[data-billing-meter="ai_models"]')!;
  expect(models.textContent).toContain("AI models included");
  expect(models.dataset.billingState).toBe("near");
  expect(text(models, "[data-usage-figure]")).toBe("1,200 credits of 1,500 credits");
  expect(text(models, "[data-usage-note]")).toBe("300 credits left");
  page.unmount();
});

test("a failed billing action shows an inline error", async () => {
  const page = await renderCard(<BillingCard />, {
    mock: { failing: { "cmux.app.action.run": "cmux.page.unavailable" } },
  });
  const element = card(page.container)!;
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  await settle();
  expect(text(element, "[data-billing-action-error]")).toContain("Couldn’t open billing.");
  page.unmount();
});

test("a failed read draws one line with Try Again, which reads again", async () => {
  const page = await renderCard(<BillingCard />, { setup: (provider) => void (provider.billing = null) });
  const element = card(page.container)!;
  expect(text(element, "[data-billing-failed]")).toContain("Couldn't load your plan and usage.");
  page.provider.billing = structuredClone(mockBilling.midUsage);
  await act(async () => element.querySelector<HTMLElement>("[data-billing-failed] button")!.click());
  await settle();
  expect(reads(page.provider.log).length).toBe(2);
  expect(text(card(page.container), "[data-billing-plan-name]")).toBe("cmux NEXT Pro");
  page.unmount();
});

test("signed out: one plain line asks to sign in, with no buttons", async () => {
  const page = await renderCard(<BillingCard />, {
    mock: { failing: { "cmux.settings.billing.summary": "cloud.signed_out" } },
  });
  const element = card(page.container)!;
  expect(text(element, "[data-billing-signed-out]")).toBe("Sign in to cmux to see your plan and usage.");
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

test("Model usage is one bar: the window closest to its limit, with its data tier and the credits bought on top", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.inferenceCredits)),
  });
  const element = card(page.container)!;
  const bars = () => [...element.querySelectorAll<HTMLElement>("[data-inference-bar]")];
  const names = () => bars().map((bar) => `${bar.dataset.inferenceBar}:${bar.dataset.inferenceWindow}`);
  // Zero data retention is on, so its windows are the ones counted: the five hours are full, the month is not.
  expect(names()).toEqual(["inference_zdr:5"]);
  const row = bars()[0]!;
  expect(row.textContent).toStartWith("Model usage");
  expect(text(row, "[data-usage-tag]")).toBe("ZDR · last 5 hours");
  expect(text(row, "[data-usage-figure]")).toBe("100% used");
  expect(text(row, "[data-usage-note]")).toBe("Frees up as older usage ages out");
  // Credits bought on top (an older backend's two wallets are summed): a short value, nothing to press.
  expect(text(row, "[data-credits-balance]")).toBe("640 extra credits");
  // A share, never dollars, and none of the words a person does not use.
  expect(row.textContent).not.toContain("$");
  expect(element.textContent).not.toMatch(/inference|zero data retention/i);
  // Nothing is sold or switched on the card.
  expect([...element.querySelectorAll("button")].map((button) => button.textContent)).toEqual([
    "Manage subscription",
    "Details",
  ]);
  // Details has every window of that tier.
  await openDetails(element);
  expect(names()).toEqual(["inference_zdr:5", "inference_zdr:month", "inference_zdr:5"]);
  expect(page.provider.actionsRun).toEqual([]);
  page.unmount();

  // In shared-data mode the row counts that tier, and says so.
  const shared = await renderCard(<BillingCard />, {
    setup: (provider) => {
      const billing = structuredClone(mockBilling.inferenceCredits);
      billing.account_usage!.retained.active = true;
      provider.billing = billing;
    },
  });
  const sharedRow = card(shared.container)!.querySelector<HTMLElement>("[data-inference-bar]")!;
  expect(sharedRow.dataset.inferenceBar).toBe("inference_retained");
  expect(text(sharedRow, "[data-usage-tag]")).toBe("Non-ZDR · this month");
  shared.unmount();
});

test("a backend with no account usage draws no Model usage row, and no balance is no value", async () => {
  const none = await renderCard(<BillingCard />);
  expect(card(none.container)!.querySelector("[data-inference-bar]")).toBeNull();
  none.unmount();
  const fixture = structuredClone(mockBilling.twoBalances);
  fixture.account_usage!.credits = { balance: 0, can_buy: true, expires_at: null };
  fixture.account_usage!.machine_credits!.minutes = 0;
  const page = await renderCard(<BillingCard />, { setup: (provider) => void (provider.billing = fixture) });
  const element = card(page.container)!;
  expect(element.querySelector("[data-inference-bar]")).not.toBeNull();
  expect(element.querySelector("[data-credits-balance]")).toBeNull();
  expect(element.querySelector("[data-machine-credits-balance]")).toBeNull();
  page.unmount();
});

test("model usage credits and Cloud machine minutes are two balances, each on its own row", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.twoBalances)),
  });
  const element = card(page.container)!;
  // What the plan costs, beside when its period ends.
  expect(text(element, "[data-billing-plan-terms]")).toStartWith("$50 a month · This period ends");
  expect(text(element.querySelector("[data-inference-bar]"), "[data-credits-balance]")).toBe("640 extra credits");
  expect(text(element.querySelector('[data-billing-meter="machine_hours"]'), "[data-machine-credits-balance]")).toBe(
    "4,800 extra min",
  );
  page.unmount();

  // A backend with one balance has no machine minutes of their own.
  const one = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.teamAdmin)),
  });
  expect(card(one.container)!.querySelector("[data-machine-credits-balance]")).toBeNull();
  expect(text(card(one.container), "[data-credits-balance]")).toBe("640 extra credits");
  one.unmount();
});

test("a team admin on the per-seat plan: under Details, the seats, the pooled machine time, each member's usage", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.teamAdmin)),
  });
  const element = card(page.container)!;
  // The admin's own usage is the card's row: no member's bar is drawn there.
  expect(element.querySelectorAll("[data-inference-bar]").length).toBe(1);
  await openDetails(element);
  expect(text(element, "[data-seats-figure]")).toBe("4 of 5 seats used");
  expect(text(element, "[data-pooled-figure]")).toBe("1,200 of 6,000 min");
  expect([...element.querySelectorAll<HTMLElement>("[data-billing-member]")].map((row) => row.textContent)).toEqual([
    "AdaZDR 75%",
    "LinZDR 25%",
  ]);
  // Seats are changed on the billing page: the card has no button for them.
  expect(element.querySelector('[data-billing-action="add-seat"]')).toBeNull();
  page.unmount();
});

test("a team member sees the seats and their own usage only", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.teamMember)),
  });
  const element = card(page.container)!;
  await openDetails(element);
  expect(text(element, "[data-seats-figure]")).toBe("4 of 5 seats used");
  expect(element.querySelector("[data-billing-members]")).toBeNull();
  page.unmount();
});

test("a plan that is not per seat draws no team rows", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.inferenceCredits)),
  });
  const element = card(page.container)!;
  await openDetails(element);
  expect(element.querySelector("[data-billing-seats]")).toBeNull();
  expect(element.querySelector("[data-billing-pooled]")).toBeNull();
  page.unmount();
});

test("Settings > Accounts mounts the Billing card", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  expect(card(page.container)).not.toBeNull();
  page.unmount();
});

test("Billing card loads Settings' paneStrings table and renders no raw cloudIncluded keys", async () => {
  const { readFileSync } = await import("node:fs");
  expect(readFileSync(new URL("./components/BillingCard.tsx", import.meta.url), "utf8")).toContain(
    'import "../paneStrings"',
  );
  expect(readFileSync(new URL("./components/BillingInference.tsx", import.meta.url), "utf8")).toContain(
    'import "../paneStrings"',
  );
  const subset = JSON.parse(readFileSync(new URL("./generated/pane-strings.json", import.meta.url), "utf8"));
  const before = globalThis.__cmuxPaneStrings;
  globalThis.__cmuxPaneStrings = subset;
  try {
    const page = await renderCard(<BillingCard />, {
      setup: (provider) => void (provider.billing = structuredClone(mockBilling.twoBalances)),
    });
    const element = card(page.container)!;
    await openDetails(element);
    expect(element.textContent).toContain("Manage subscription");
    expect(element.textContent).toContain("Model usage");
    expect(element.textContent).toContain("Cloud machine time");
    expect(element.textContent).toContain("Details");
    expect(element.textContent).not.toContain("cloudIncluded.");
    page.unmount();
  } finally {
    globalThis.__cmuxPaneStrings = before;
  }
});
