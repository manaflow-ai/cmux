// l10n-allow-file: test fixture prompts and host words, not shipped UI.
// A Cloud plan limit on the start card (cloudLimit.ts, CloudLimitActions.tsx, CloudStartView): each limit code draws
// the upgrade, credits, own login, Retry and This Mac it should, the upgrade goes through the pricing card's
// Subscribe and sends the start again once the plan is on, and the app actions run only on the person's click.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CloudStartView } from "./CloudStartView";
import { resetCloudLimitSheetsForTest } from "./CloudLimitActions";
import type { CloudLimitHandlers } from "./cloudLimitHandlers";
import { setCloudPlanForTest } from "./cloudMachines";
import type { CloudPlanView } from "./cloudPlans";
import { createCloudPlanSubscribe } from "./cloudPlanSubscribe";
import { cloudStartEnded, cloudStartWayOn, type CloudStartProgress } from "./cloudStartProgress";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  // The limit's sheet is a dialog: it needs a visual page (animation frames, computed styles).
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const w = dom.window as unknown as Record<string, unknown>;
  const next = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  resetCloudLimitSheetsForTest();
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  setCloudPlanForTest();
});

const begun: CloudStartProgress = { key: "k", task: "fix the build", state: "starting", folder: "paint" };
const PLUS: CloudPlanView = { state: "active", id: "next_plus", maxSize: "md" };
const PRO: CloudPlanView = { state: "active", id: "next_pro", maxSize: "lg" };

function refused(code: string, details?: Record<string, unknown>, message?: string): CloudStartProgress {
  return cloudStartEnded(begun, "k", {
    ok: false,
    code,
    ...(message ? { message } : {}),
    ...(details ? { details } : {}),
  })!;
}

function fakeHandlers(refuse?: string) {
  const ran: string[] = [];
  const handlers: CloudLimitHandlers = {
    run: (action) => {
      ran.push(action);
      return refuse ? Promise.reject(new Error(refuse)) : Promise.resolve({});
    },
  };
  return { ran, handlers };
}

async function draw(start: CloudStartProgress, props: Partial<Parameters<typeof CloudStartView>[0]> = {}) {
  const host = installDom();
  root = createRoot(host);
  await act(async () => root!.render(<CloudStartView start={start} {...props} />));
  // The sheet is drawn over the page (a portal), not inside the card: read from the document.
  const doc = dom!.window.document;
  const actions = () =>
    [...doc.querySelectorAll("[data-cloud-limit-actions] [data-action]")].map((b) => b.getAttribute("data-action"));
  const button = (action: string) =>
    doc.querySelector<HTMLButtonElement>(`[data-cloud-limit-actions] [data-action="${action}"]`);
  /** The chat's own line under the sheet: "See options" and, where the card can be closed, Dismiss. */
  const line = () =>
    [...host.querySelectorAll("[data-cloud-limit-line] [data-action]")].map((b) => b.getAttribute("data-action"));
  return { host: doc.body, card: host, actions, button, line };
}

test("each limit code ends the start with its limit, and offers no second way on", () => {
  for (const code of [
    "cloud_machine_limit",
    "cloud_saved_limit",
    "cloud_hours_exhausted",
    "cloud_inference_limit",
    "cloud_spend_cap",
  ]) {
    const start = refused(
      code,
      undefined,
      code === "cloud_spend_cap" ? "cloud.spend_cap.reached" : "The plan's limit is reached.",
    );
    expect(start.limit, code).toBeDefined();
    expect(start.retryable, code).toBeUndefined();
    expect(cloudStartWayOn(start), code).toEqual([]);
  }
  // A refusal that is no limit is unchanged.
  expect(refused("cloud_start_failed").limit).toBeUndefined();
});

test("machines at once on Plus: Upgrade to Pro leads, then Retry, This Mac and Not now, with no credits", async () => {
  setCloudPlanForTest(PLUS);
  const { actions, button, host, line } = await draw(
    refused("cloud_machine_limit", undefined, "All 8 machines are running."),
    {
      onRetry: () => undefined,
      onRunHere: () => undefined,
      onDismiss: () => undefined,
    },
  );
  expect(actions()).toEqual(["upgrade", "retry", "run-here"]);
  expect(line()).toEqual(["options", "dismiss"]);
  expect(button("upgrade")?.getAttribute("data-plan")).toBe("next_pro");
  expect(button("upgrade")?.getAttribute("data-role")).toBe("default");
  expect(button("upgrade")?.textContent).toContain("cmux NEXT Pro");
  // One Retry: the card's generic Retry row does not also draw.
  expect(host.querySelectorAll(".acpmux-cloud-start__retry").length).toBe(1);
});

test("Upgrade runs the plan's Subscribe once, and the start goes again when the plan read back is that plan", async () => {
  setCloudPlanForTest(PLUS);
  const calls: { method: string; params: Record<string, unknown> }[] = [];
  let back: (() => void) | undefined;
  let plan: CloudPlanView = PLUS;
  let retried = 0;
  const planStore = createCloudPlanSubscribe({
    call: (method, params) => {
      calls.push({ method, params });
      return Promise.resolve({ opened: true });
    },
    watchKey: (run) => {
      back = run;
      return () => (back = undefined);
    },
    isKey: () => true,
    readPlan: () => Promise.resolve(plan),
    onReady: () => (retried += 1),
  });
  const { button } = await draw(refused("cloud_hours_exhausted", undefined, "The plan's machine minutes are used."), {
    planStore,
  });
  await act(async () => button("upgrade")!.click());
  expect(calls).toEqual([{ method: "cloud.plan.subscribe", params: { plan: "next_pro" } }]);
  // Back from the browser still on Plus: nothing goes.
  await act(async () => back?.());
  expect(retried).toBe(0);
  plan = PRO;
  await act(async () => back?.());
  expect(retried).toBe(1);
});

test("the model allowance with credits for sale: Upgrade, Buy credits, Use my own login; each app action runs on its click only", async () => {
  setCloudPlanForTest(PLUS);
  const { ran, handlers } = fakeHandlers();
  const start = refused(
    "cloud_inference_limit",
    {
      tier: "zdr",
      limit: {
        kind: "inference_zdr",
        plan: "next_plus",
        used: 4.55,
        limit: 4.55,
        resets_at: 1798761600000,
        credits: { kind: "inference", balance: 0, can_buy: true },
      },
    },
    "NEXT Plus's included model usage for the month is used.",
  );
  const { actions, button, host } = await draw(start, { limitHandlers: handlers, onRunHere: () => undefined });
  expect(actions()).toEqual(["upgrade", "buy-credits", "own-login", "run-here"]);
  expect(ran).toEqual([]);
  // A model quota reads as a share used, never as dollars.
  expect(host.querySelector("[data-cloud-limit='inference_zdr']")?.textContent).toContain("100%");
  expect(host.querySelector("[data-cloud-limit='inference_zdr']")?.textContent).not.toContain("$");
  expect(host.querySelector("meter")?.getAttribute("value")).toBe("1");
  await act(async () => button("buy-credits")!.click());
  await act(async () => button("own-login")!.click());
  expect(ran).toEqual(["buy-credits", "own-login"]);
});

test("without the server's word that credits can be bought, no Buy credits", async () => {
  setCloudPlanForTest(PLUS);
  const { actions } = await draw(refused("cloud_inference_limit", { tier: "zdr", included_usd: 4.55 }, "Used."));
  expect(actions()).toEqual(["upgrade", "own-login"]);
});

test("the free tier's quota offers the person's own login, never credits", async () => {
  setCloudPlanForTest({ state: "active", id: "next_max", maxSize: "2xl" });
  const { actions, host } = await draw(
    refused(
      "cloud_inference_limit",
      { tier: "retained", window_hours: 5, limit_usd: 12, resets_at: 1798761600000 },
      "Used for now.",
    ),
    {
      onRunHere: () => undefined,
    },
  );
  expect(actions()).toEqual(["own-login", "run-here"]);
  expect(host.querySelector("[data-cloud-limit='inference_retained']")).not.toBeNull();
});

test("a spend cap: Manage billing leads; an app that ran nothing says so under the buttons", async () => {
  setCloudPlanForTest(PLUS);
  const { ran, handlers } = fakeHandlers("The app did not open billing.");
  const { actions, button, host } = await draw(
    refused("cloud_spend_cap", { cap_usd: 10, spent_usd: 10 }, "cloud.spend_cap.reached"),
    {
      limitHandlers: handlers,
      onRunHere: () => undefined,
      onRetry: () => undefined,
      onDismiss: () => undefined,
    },
  );
  expect(actions()).toEqual(["manage-billing", "retry", "run-here"]);
  expect(button("manage-billing")?.getAttribute("data-role")).toBe("default");
  await act(async () => button("manage-billing")!.click());
  await act(async () => undefined);
  expect(ran).toEqual(["manage-billing"]);
  expect(host.querySelector("[data-limit-error]")?.textContent).toContain("did not open billing");
});

test("the free tier's quota with zero data retention open: that switch leads, and no credits are sold for it", async () => {
  setCloudPlanForTest(PLUS);
  const { ran, handlers } = fakeHandlers();
  const start = refused(
    "cloud_inference_limit",
    {
      limit: {
        kind: "inference_retained",
        plan: "next_plus",
        unit: "usd",
        used: 1.5,
        limit: 1.5,
        window_hours: 5,
        switch_to: "zdr",
        credits: { kind: "inference", balance: 0, can_buy: true },
      },
    },
    "Used for now.",
  );
  const { actions, button } = await draw(start, { limitHandlers: handlers });
  expect(actions()).toEqual(["switch-zdr", "upgrade", "own-login"]);
  expect(button("switch-zdr")?.getAttribute("data-role")).toBe("default");
  await act(async () => button("switch-zdr")!.click());
  expect(ran).toEqual(["switch-zdr"]);
});

test("zero data retention's quota with shared-data mode open: Upgrade leads, the free switch names the server's multiple, and the card says what was hit in its own words", async () => {
  setCloudPlanForTest(PLUS);
  const { ran, handlers } = fakeHandlers();
  const limit = {
    kind: "inference_zdr",
    scope: "person",
    plan: "next_plus",
    unit: "usd",
    used: 8,
    limit: 8,
    switch_to: "retained",
    retained_multiplier: 5,
    credits: { kind: "inference", balance: 0, can_buy: true },
  };
  const { actions, button } = await draw(refused("cloud_inference_limit", { limit }, "Used."), {
    limitHandlers: handlers,
  });
  expect(actions()).toEqual(["upgrade", "buy-credits", "switch-retained", "own-login"]);
  expect(button("upgrade")?.getAttribute("data-role")).toBe("default");
  expect(button("switch-retained")?.textContent).toContain("5");
  // The card's own headline for the month (no window), never the server's sentence; and what the own-account button is for.
  expect(document.querySelector("[data-cloud-limit-title]")?.textContent).toBe(
    "You've used up your included model usage for this month.",
  );
  expect(document.body.textContent).not.toContain("Used.");
  expect(document.querySelector("[data-cloud-limit-hint]")?.textContent).toBe(
    "Upgrade for more, or use your own Claude or Codex account to keep going.",
  );
  expect(button("own-login")?.textContent).toBe("Use my own Claude or Codex account");
  expect(document.querySelector("[data-limit-no-purchase]")).toBeNull();
  await act(async () => button("switch-retained")!.click());
  expect(ran).toEqual(["switch-retained"]);
});

test("no multiple from the server: the switch names none", async () => {
  setCloudPlanForTest(PLUS);
  const limit = { kind: "inference_zdr", plan: "next_plus", unit: "usd", switch_to: "retained" };
  const { button } = await draw(refused("cloud_inference_limit", { limit }, "Used."));
  expect(button("switch-retained")?.textContent).not.toMatch(/\d/);
});

test("the limit is a sheet over the chat: it opens by itself once, Dismiss leaves the chat's line, and See options brings it back", async () => {
  setCloudPlanForTest(PLUS);
  const start = refused("cloud_inference_limit", {
    limit: { kind: "inference_zdr", plan: "next_plus", used: 8, limit: 8, window_hours: 5 },
  });
  const { host, card, actions } = await draw(start, { onDismiss: () => undefined });
  const sheet = () => host.querySelector(".acpmux-cloud-limit-sheet");
  // The shared-data ask's own sheet: its title is the card's headline.
  expect(sheet()?.classList.contains("acpmux-inference-consent")).toBe(true);
  expect(sheet()?.querySelector("h2")?.textContent).toBe("You've used up your included model usage for now.");
  expect(actions()[0]).toBe("upgrade");
  // The chat's line says the same under it.
  expect(card.querySelector("[data-cloud-limit-title]")?.textContent).toBe(
    "You've used up your included model usage for now.",
  );
  await act(async () =>
    host.querySelector<HTMLButtonElement>('.acpmux-cloud-limit-sheet [data-action="close"]')!.click(),
  );
  await settleReact();
  expect(actions()).toEqual([]);
  expect(card.querySelector("[data-cloud-limit-title]")).not.toBeNull();
  // Coming back to the chat draws the card again: the sheet the person closed stays closed.
  await act(async () => root!.render(<CloudStartView key="again" start={start} onDismiss={() => undefined} />));
  expect(actions()).toEqual([]);
  await act(async () =>
    card.querySelector<HTMLButtonElement>('[data-cloud-limit-line] [data-action="options"]')!.click(),
  );
  expect(actions()[0]).toBe("upgrade");
});
