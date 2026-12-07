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

test("a plan with AI models included shows their month's use of its amount, last", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.includedModels)),
  });
  const element = card(page.container)!;
  const meters = [...element.querySelectorAll<HTMLElement>("[data-billing-meter]")].map(
    (row) => row.dataset.billingMeter,
  );
  expect(meters.at(-1)).toBe("ai_models");
  const models = element.querySelector<HTMLElement>('[data-billing-meter="ai_models"]')!;
  expect(models.textContent).toContain("AI models included");
  expect(models.dataset.billingState).toBe("near");
  expect(models.querySelector("[data-billing-figure]")!.textContent).toBe("1,200 credits of 1,500 credits");
  expect(models.querySelector("[data-billing-note]")!.textContent).toBe("300 credits left");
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

test("Inference & credits: quotas as a share used with the server's multiple and estimate, wallets, and packs to buy", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.inferenceCredits)),
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-inference]")!.textContent).toBe("Inference & Credits");
  // Model bars only (machine minutes stay the card's own meter), each a percentage, never dollars.
  const bars = [...element.querySelectorAll<HTMLElement>("[data-inference-bar]")];
  expect(bars.map((bar) => `${bar.dataset.inferenceBar}:${bar.dataset.inferenceWindow}`)).toEqual([
    "inference_zdr:month",
    "inference_zdr:5",
    "inference_retained:month",
  ]);
  expect(bars[0]!.querySelector("[data-inference-figure]")!.textContent).toBe("40% used");
  expect(bars[0]!.querySelector("[data-inference-note]")!.textContent).toContain("about 160 agent prompts a month");
  expect(bars[1]!.querySelector("[data-inference-figure]")!.textContent).toBe("100% used");
  expect(bars[1]!.querySelector("[data-inference-note]")!.textContent).toBe("Frees up as older usage ages out");
  expect(bars[2]!.querySelector("[data-inference-note]")!.textContent).toContain("about 800 agent prompts a month");
  expect(bars.map((bar) => bar.textContent).join(" ")).not.toContain("$");
  // The multiple is the answer's.
  const shared = element.querySelector<HTMLElement>("[data-inference-shared]")!;
  expect(shared.dataset.inferenceShared).toBe("off");
  expect(shared.textContent).toContain("5× more included usage, free");
  // One balance of credits (an older backend's two wallets are summed) and one set of packs.
  expect(element.querySelectorAll("[data-credits]").length).toBe(1);
  const models = element.querySelector<HTMLElement>("[data-credits]")!;
  expect(models.querySelector("[data-credits-balance]")!.textContent).toBe("640 credits");
  expect([...models.querySelectorAll<HTMLElement>("[data-credits-pack]")].map((b) => b.textContent)).toEqual([
    "Buy $10 · 1,000 credits",
    "Buy $25 · 2,500 credits",
    "Buy $100 · 10,000 credits",
  ]);
  expect(element.querySelector<HTMLElement>("[data-auto-top-up]")!.dataset.autoTopUp).toBe("off");
  // Nothing ran until a click; then exactly the pack clicked, for credits of no one kind.
  expect(page.provider.actionsRun).toEqual([]);
  await act(async () => models.querySelector<HTMLElement>('[data-credits-pack="pack_25"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun[0]).toEqual({
    action: "billing.openPortal",
    args: { credits: "any", pack: "pack_25", source: "settings" },
  });
  await act(async () => shared.querySelector<HTMLElement>('[data-billing-action="shared-data"]')!.click());
  expect(window.location.hash).toBe("#/settings/cloud");
  expect(page.provider.actionsRun.length).toBe(1);
  page.unmount();
});

test("a backend with no account usage, or with no packs, sells nothing", async () => {
  const none = await renderCard(<BillingCard />);
  expect(card(none.container)!.querySelector("[data-billing-inference]")).toBeNull();
  none.unmount();
  const fixture = structuredClone(mockBilling.inferenceCredits);
  fixture.account_usage!.packs = [];
  fixture.account_usage!.retained.available = false;
  const page = await renderCard(<BillingCard />, { setup: (provider) => void (provider.billing = fixture) });
  const element = card(page.container)!;
  expect(element.querySelector("[data-credits-pack]")).toBeNull();
  expect(element.querySelectorAll("[data-credits-unavailable]").length).toBe(1);
  expect(element.querySelector("[data-inference-shared]")).toBeNull();
  page.unmount();
});

test("a team admin on the per-seat plan: seats with Add seat and Remove, the pooled machine time, each member's usage", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.teamAdmin)),
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-seats-figure]")!.textContent).toBe("4 of 5 seats used");
  expect(element.querySelector("[data-pooled-figure]")!.textContent).toBe("1,200 of 6,000 min");
  expect([...element.querySelectorAll<HTMLElement>("[data-billing-member]")].map((row) => row.textContent)).toEqual([
    "AdaModel usage, zero data retention 75%",
    "LinModel usage, zero data retention 25%",
  ]);
  // The admin's own meters are their own: no member's bar is drawn among them.
  expect(element.querySelectorAll("[data-inference-bar]").length).toBe(3);
  // One team wallet, and what this person may draw of it.
  expect(element.querySelector("[data-credits-balance]")!.textContent).toBe("640 credits");
  expect(element.querySelector("[data-credits-draw]")!.textContent).toBe(
    "You have used 120 of the 500 credits your team lets you draw.",
  );
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="add-seat"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="remove-seat"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun).toEqual([
    { action: "billing.openPortal", args: { seats: "add", source: "settings" } },
    { action: "billing.openPortal", args: { seats: "remove", source: "settings" } },
  ]);
  page.unmount();
});

test("a team member sees the seats and their own meters only, and why sharing is off", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.teamMember)),
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-seats-figure]")!.textContent).toBe("4 of 5 seats used");
  expect(element.querySelector('[data-billing-action="add-seat"]')).toBeNull();
  expect(element.querySelector('[data-billing-action="remove-seat"]')).toBeNull();
  expect(element.querySelector("[data-billing-members]")).toBeNull();
  expect(element.querySelectorAll("[data-inference-bar]").length).toBe(3);
  const shared = element.querySelector<HTMLElement>("[data-inference-shared]")!;
  expect(shared.dataset.inferenceShared).toBe("off");
  // The team's admin has not allowed sharing: said, with no button of the member's own.
  expect(shared.querySelector('[data-billing-action="shared-data"]')).toBeNull();
  expect(shared.textContent).toMatch(/admin/i);
  page.unmount();
});

test("a plan that is not per seat draws no team rows", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.inferenceCredits)),
  });
  const element = card(page.container)!;
  expect(element.querySelector("[data-billing-seats]")).toBeNull();
  expect(element.querySelector("[data-billing-pooled]")).toBeNull();
  page.unmount();
});

test("Upgrade names the next plan, and leads only when something is running low", async () => {
  // Nothing used: one quiet button, named for the plan it leads to.
  const fresh = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.zeroUsage)),
  });
  const quiet = card(fresh.container)!.querySelector<HTMLElement>('[data-billing-action="upgrade"]')!;
  // The plans are listed side by side, so the button sits in its plan's cell and names it to a screen reader.
  expect(quiet.textContent).toBe("Upgrade");
  expect(quiet.getAttribute("aria-label")).toBe("Upgrade to cmux NEXT Pro");
  expect(quiet.closest<HTMLElement>("[data-billing-plan-option]")!.dataset.billingPlanOption).toBe("next_pro");
  expect(quiet.hasAttribute("data-billing-nudge")).toBe(false);
  fresh.unmount();

  // Four fifths of the machine hours used: the upgrade leads.
  const low = await renderCard(<BillingCard />, {
    setup: (provider) => {
      const billing = structuredClone(mockBilling.zeroUsage);
      billing.meters[0] = { ...billing.meters[0]!, used: 300, left: 75, fraction: 0.8, state: "near" };
      provider.billing = billing;
    },
  });
  expect(
    card(low.container)!.querySelector('[data-billing-action="upgrade"]')!.hasAttribute("data-billing-nudge"),
  ).toBe(true);
  low.unmount();

  // A model quota four fifths used does the same, with every machine meter fine.
  const models = await renderCard(<BillingCard />, {
    setup: (provider) => {
      const billing = structuredClone(mockBilling.inferenceCredits);
      for (const bar of billing.account_usage!.bars) bar.used = 0;
      billing.account_usage!.bars[0]!.used = billing.account_usage!.bars[0]!.limit * 0.85;
      for (const meter of billing.meters) if (meter.limit !== null) Object.assign(meter, { used: 0, state: "ok" });
      provider.billing = billing;
    },
  });
  const upgrade = card(models.container)!.querySelector('[data-billing-action="upgrade"]');
  if (upgrade) expect(upgrade.hasAttribute("data-billing-nudge")).toBe(true);
  expect(upgrade).not.toBeNull();
  models.unmount();
});

test("a summary that names no upgrade takes the one the account's usage names", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => {
      const billing = structuredClone(mockBilling.inferenceCredits);
      billing.upgrade_plan = null;
      billing.account_usage!.plan.upgrade_to = "next_pro";
      provider.billing = billing;
    },
  });
  const upgrade = card(page.container)!.querySelector<HTMLElement>('[data-billing-action="upgrade"]')!;
  expect(upgrade.getAttribute("aria-label")).toBe("Upgrade to cmux NEXT Pro");
  await act(async () => upgrade.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun.at(-1)).toEqual({
    action: "palette.pro.upgrade",
    args: { plan: "next_pro", source: "settings" },
  });
  page.unmount();
});

test("the plans side by side: the one the person is on is marked, only the ones above it are offered", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.twoBalances)),
  });
  const element = card(page.container)!;
  // What the plan costs, beside when its period ends.
  expect(element.querySelector("[data-billing-plan-terms]")!.textContent).toStartWith("$50 a month · This period ends");
  const cells = [...element.querySelectorAll<HTMLElement>("[data-billing-plan-option]")];
  expect(cells.map((cell) => cell.dataset.billingPlanOption)).toEqual(["next_plus", "next_pro", "next_max"]);
  expect(cells.map((cell) => cell.hasAttribute("data-current"))).toEqual([false, true, false]);
  expect(cells[1]!.querySelector("[data-billing-current]")!.textContent).toBe("Current plan");
  // No way down from here (that is the billing page's), one way up.
  expect(cells.map((cell) => cell.querySelectorAll("button").length)).toEqual([0, 0, 1]);
  await act(async () => cells[2]!.querySelector<HTMLElement>("button")!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun.at(-1)).toEqual({
    action: "palette.pro.upgrade",
    args: { plan: "next_max", source: "settings" },
  });
  // Payment method, invoices and cancelling are one button: the billing page.
  await act(async () => element.querySelector<HTMLElement>('[data-billing-action="manage"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun.at(-1)).toEqual({ action: "billing.openPortal", args: {} });
  page.unmount();

  // With no plan every plan can be chosen, each from its own cell.
  const free = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.noPlan)),
  });
  const choices = [...card(free.container)!.querySelectorAll<HTMLElement>('[data-billing-action="choose-plan"]')];
  expect(choices.length).toBe(3);
  await act(async () => choices[2]!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(free.provider.actionsRun.at(-1)).toEqual({
    action: "palette.pro.upgrade",
    args: { plan: "next_max", source: "settings" },
  });
  free.unmount();
});

test("model usage credits and Cloud machine minutes are two balances, each bought with its own packs", async () => {
  const page = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.twoBalances)),
  });
  const element = card(page.container)!;
  const credits = element.querySelector<HTMLElement>("[data-credits]")!;
  expect(credits.textContent).toContain("Model usage credits");
  expect(credits.querySelector("[data-credits-balance]")!.textContent).toBe("640 credits");
  expect([...credits.querySelectorAll<HTMLElement>("button")].map((button) => button.textContent)).toEqual([
    "Buy $10 · 1,050 credits",
    "Buy $25 · 2,625 credits",
    "Buy $100 · 10,500 credits",
  ]);
  const minutes = element.querySelector<HTMLElement>("[data-machine-credits]")!;
  expect(minutes.textContent).toContain("Cloud machine minutes");
  expect(minutes.querySelector("[data-machine-credits-balance]")!.textContent).toBe("4,800 min");
  const packs = [...minutes.querySelectorAll<HTMLElement>('[data-billing-action="buy-minutes"]')];
  expect(packs.map((button) => button.textContent)).toEqual([
    "Buy $10 · 12,600 min",
    "Buy $25 · 31,500 min",
    "Buy $100 · 126,000 min",
  ]);
  // Each button names its own pack: the pack's id says which balance it tops up.
  await act(async () => packs[1]!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun.at(-1)).toEqual({
    action: "billing.openPortal",
    args: { credits: "any", pack: "pack_minutes_25", source: "settings" },
  });
  await act(async () => credits.querySelector<HTMLElement>('[data-credits-pack="pack_10"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.actionsRun.at(-1)).toEqual({
    action: "billing.openPortal",
    args: { credits: "any", pack: "pack_10", source: "settings" },
  });
  page.unmount();

  // A backend with one balance draws that one row, and no machine minutes of their own.
  const one = await renderCard(<BillingCard />, {
    setup: (provider) => void (provider.billing = structuredClone(mockBilling.teamAdmin)),
  });
  expect(card(one.container)!.querySelector("[data-machine-credits]")).toBeNull();
  expect(card(one.container)!.querySelector("[data-credits]")!.textContent).toContain("Credits");
  one.unmount();

  // Minutes that cannot be bought here say so, with no button.
  const closed = await renderCard(<BillingCard />, {
    setup: (provider) => {
      const billing = structuredClone(mockBilling.twoBalances);
      billing.account_usage!.machine_credits!.can_buy = false;
      provider.billing = billing;
    },
  });
  const shut = card(closed.container)!.querySelector<HTMLElement>("[data-machine-credits]")!;
  expect(shut.querySelectorAll("button").length).toBe(0);
  expect(shut.querySelector("[data-machine-credits-unavailable]")).not.toBeNull();
  closed.unmount();
});
