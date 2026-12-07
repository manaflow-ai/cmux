// l10n-allow-file: test fixture prompts and host words, not shipped UI.
// A Cloud plan limit on the start card (cloudLimit.ts, CloudLimitActions.tsx, CloudStartView): each limit code draws
// the upgrade, credits, own login, Retry and This Mac it should, the upgrade goes through the pricing card's
// Subscribe and sends the start again once the plan is on, and the app actions run only on the person's click.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CloudStartView } from "./CloudStartView";
import {
  CloudLimitActions,
  resetCloudLimitSheetsForTest,
  type NativeLimit,
  type NativeLimitAnswer,
  type NativeLimitAsk,
} from "./CloudLimitActions";
import { cloudLimit } from "./cloudLimit";
import type { CloudLimitHandlers } from "./cloudLimitHandlers";
import { setCloudPlanForTest } from "./cloudMachines";
import type { CloudPlanView } from "./cloudPlans";
import { createCloudPlanSubscribe } from "./cloudPlanSubscribe";
import { cloudStartEnded, cloudStartWayOn, type CloudStartProgress } from "./cloudStartProgress";
import { settleReact } from "../../../test/support/domTeardown";
import { cloudPlanRecoveryLabels } from "./cloudPlanRecoveryLabels";
import { currentLanguage, translate } from "./i18n";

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

test("machines at once on Plus: the card offers Upgrade to Pro and nothing else; Retry stays the start card's own", async () => {
  setCloudPlanForTest(PLUS);
  const { actions, button, line } = await draw(
    refused("cloud_machine_limit", undefined, "All 8 machines are running."),
    {
      onRetry: () => undefined,
      onRunHere: () => undefined,
      onDismiss: () => undefined,
    },
  );
  expect(actions()).toEqual(["upgrade"]);
  expect(line()).toEqual(["options", "dismiss"]);
  expect(button("upgrade")?.getAttribute("data-plan")).toBe("next_pro");
  expect(button("upgrade")?.getAttribute("data-role")).toBe("default");
  expect(button("upgrade")?.textContent).toContain("cmux NEXT Pro");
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

test("the model allowance: Upgrade filled at the trailing edge, Buy usage credits before it, and nothing else", async () => {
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
        switch_to: "retained",
        retained_multiplier: 5,
      },
    },
    "NEXT Plus's included model usage for the month is used.",
  );
  const { actions, button, host } = await draw(start, { limitHandlers: handlers, onRunHere: () => undefined });
  // As drawn: the filled button last. No data-tier switch, no own account, no This Mac.
  expect(actions()).toEqual(["buy-credits", "upgrade"]);
  expect(button("upgrade")?.getAttribute("data-variant")).toBe("solid");
  expect(button("buy-credits")?.getAttribute("data-variant")).toBe("subtle");
  expect(button("buy-credits")?.textContent).toBe("Buy usage credits");
  expect(ran).toEqual([]);
  // What was hit, in the card's own words; the server's sentence is not shown.
  expect(host.querySelector(".acpmux-cloud-limit-sheet h2")?.textContent).toBe(
    "You've used up your included model usage for this month.",
  );
  expect(host.textContent).not.toContain("NEXT Plus's included model usage");
  expect(host.querySelector("[data-cloud-limit-hint]")?.textContent).toBe(
    "Upgrade your plan or buy usage credits to keep going.",
  );
  // A model quota reads as a share used, never as dollars.
  expect(host.querySelector("[data-cloud-limit='inference_zdr']")?.textContent).toContain("100%");
  expect(host.querySelector("[data-cloud-limit='inference_zdr']")?.textContent).not.toContain("$");
  expect(host.querySelector("meter")?.getAttribute("value")).toBe("1");
  await act(async () => button("buy-credits")!.click());
  expect(ran).toEqual(["buy-credits"]);
});

test("the free tier's quota has no way to pay: the chat's line says it, and no card opens", async () => {
  setCloudPlanForTest({ state: "active", id: "next_max", maxSize: "lg" });
  const { actions, line, host, card } = await draw(
    refused("cloud_inference_limit", { tier: "retained", limit_usd: 2 }, "The free usage is used."),
    { onDismiss: () => undefined },
  );
  expect(actions()).toEqual([]);
  expect(host.querySelector(".acpmux-cloud-limit-sheet")).toBeNull();
  expect(line()).toEqual(["dismiss"]);
  expect(card.querySelector("[data-cloud-limit-title]")).not.toBeNull();
});

test("a spend cap: Manage billing is its one button; an app that ran nothing says so", async () => {
  setCloudPlanForTest(PLUS);
  const { ran, handlers } = fakeHandlers("The app did not open billing.");
  const { actions, button, host } = await draw(
    refused("cloud_spend_cap", { cap_usd: 10, spent_usd: 10 }, "cloud.spend_cap.reached"),
    { limitHandlers: handlers, onRunHere: () => undefined, onRetry: () => undefined, onDismiss: () => undefined },
  );
  expect(actions()).toEqual(["manage-billing"]);
  expect(button("manage-billing")?.getAttribute("data-role")).toBe("default");
  await act(async () => button("manage-billing")!.click());
  await act(async () => undefined);
  expect(ran).toEqual(["manage-billing"]);
  expect(host.querySelector("[data-limit-error]")?.textContent).toContain("did not open billing");
});

test("in the app the limit is the app's own dialog: the page's words, and the button the person chose is run", async () => {
  setCloudPlanForTest(PLUS);
  const { ran, handlers } = fakeHandlers();
  const asks: NativeLimitAsk[] = [];
  let answer: NativeLimitAnswer["answer"] = "credits";
  const native: NativeLimit = async (ask) => {
    asks.push(ask);
    return { answer };
  };
  const limit = cloudLimit("cloud_inference_limit", {
    limit: {
      kind: "inference_zdr",
      plan: "next_plus",
      used: 0.5,
      limit: 0.5,
      window_hours: 5,
      credits: { balance: 0, can_buy: true },
    },
  })!;
  const host = installDom();
  root = createRoot(host);
  await act(async () => root!.render(<CloudLimitActions limit={limit} handlers={handlers} native={native} />));
  await settleReact();
  // Asked once, by itself, with the two paying buttons and Later; the page draws no card of its own.
  expect(asks).toEqual([
    {
      title: "You've used up your included model usage for now.",
      lines: ["Upgrade your plan or buy usage credits to keep going.", "5-hour limit. 100% used"],
      upgrade: "Upgrade to cmux NEXT Pro",
      credits: "Buy usage credits",
      later: "Later",
    },
  ]);
  expect(dom!.window.document.querySelector(".acpmux-cloud-limit-sheet")).toBeNull();
  expect(ran).toEqual(["buy-credits"]);
  // Later runs nothing; the chat's line asks the app again.
  answer = "later";
  await act(async () => host.querySelector<HTMLButtonElement>('[data-action="options"]')!.click());
  await settleReact();
  expect(asks.length).toBe(2);
  expect(ran).toEqual(["buy-credits"]);
});

test("an app that cannot ask (an older app, a pane not on screen): the page draws its own card", async () => {
  setCloudPlanForTest(PLUS);
  const limit = cloudLimit("cloud_hours_exhausted", {
    limit: { kind: "machine_minutes", plan: "next_plus", used: 60, limit: 60, credits: { balance: 0, can_buy: true } },
  })!;
  const host = installDom();
  root = createRoot(host);
  const native: NativeLimit = () => Promise.reject(new Error("unsupported"));
  await act(async () => root!.render(<CloudLimitActions limit={limit} native={native} />));
  await settleReact();
  const sheet = dom!.window.document.querySelector(".acpmux-cloud-limit-sheet");
  expect(sheet?.querySelector("h2")?.textContent).toBe("Your plan's machine minutes for this period are used.");
  expect(
    [...sheet!.querySelectorAll("[data-cloud-limit-actions] [data-action]")].map((b) => b.getAttribute("data-action")),
  ).toEqual(["buy-credits", "upgrade"]);
});

test("the page's card opens by itself once; its corner close leaves the chat's line, and See options brings it back", async () => {
  setCloudPlanForTest(PLUS);
  const start = refused("cloud_inference_limit", {
    limit: { kind: "inference_zdr", plan: "next_plus", used: 8, limit: 8, window_hours: 5 },
  });
  const { host, card, actions } = await draw(start, { onDismiss: () => undefined });
  const sheet = () => host.querySelector(".acpmux-cloud-limit-sheet");
  // The shared-data ask's own sheet: its title is the card's headline.
  expect(sheet()?.classList.contains("acpmux-inference-consent")).toBe(true);
  expect(sheet()?.querySelector("h2")?.textContent).toBe("You've used up your included model usage for now.");
  expect(actions()).toEqual(["upgrade"]);
  // No Dismiss among the buttons: the close is the card's corner.
  expect(sheet()?.querySelectorAll(".acpmux-inference-consent-actions button").length).toBe(1);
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

/// What ui/Button draws on a button of its own look; a bare Button carries none of it (ui/Button.tsx `bare`).
const BUTTON_LOOK = ["data-variant", "data-size", "data-icon", "data-danger"];

test("the row's buttons keep the card's own look, and its busy and disabled states, on ui/Button", async () => {
  setCloudPlanForTest(PLUS);
  // Neither the app action nor the plan's Subscribe has answered yet: the row waits on them.
  const ran: string[] = [];
  const handlers: CloudLimitHandlers = {
    run: (action) => {
      ran.push(action);
      return new Promise(() => undefined);
    },
  };
  const subscribed: string[] = [];
  const planStore = createCloudPlanSubscribe({
    call: (method) => {
      subscribed.push(method);
      return new Promise(() => undefined);
    },
    watchKey: () => () => undefined,
    isKey: () => true,
    readPlan: () => Promise.resolve(PLUS),
  });
  const pressed: string[] = [];
  const start = refused(
    "cloud_inference_limit",
    {
      tier: "zdr",
      limit: {
        kind: "inference_zdr",
        plan: "next_plus",
        used: 4.55,
        limit: 4.55,
        credits: { kind: "inference", balance: 0, can_buy: true },
      },
    },
    "NEXT Plus's included model usage for the month is used.",
  );
  const { actions, button, host } = await draw(start, {
    limitHandlers: handlers,
    planStore,
    onRetry: () => pressed.push("retry"),
    onRunHere: () => pressed.push("run-here"),
    onDismiss: () => pressed.push("dismiss"),
  });
  expect(actions()).toEqual(["upgrade", "buy-credits", "own-login", "retry", "run-here", "dismiss"]);
  for (const row of host.querySelectorAll<HTMLButtonElement>("[data-cloud-limit-actions] [data-action]")) {
    const action = row.getAttribute("data-action");
    expect(row.tagName, action!).toBe("BUTTON");
    expect(row.type, action!).toBe("button");
    // The card's class alone (cloudStart.css), never ui/Button's classes or data attributes.
    expect(row.className, action!).toBe(
      action === "retry" ? "acpmux-cloud-ask__button acpmux-cloud-start__retry" : "acpmux-cloud-ask__button",
    );
    for (const look of BUTTON_LOOK) expect(row.hasAttribute(look), `${action} ${look}`).toBe(false);
    expect(row.disabled, action!).toBe(false);
  }
  expect(button("upgrade")?.getAttribute("data-role")).toBe("default");
  expect(button("buy-credits")?.textContent).toBe(translate("cloudLimit.buyCredits"));
  expect(button("own-login")?.textContent).toBe(translate("cloudLimit.ownLogin"));
  expect(button("retry")?.textContent).toBe(translate("retry.action"));
  expect(button("run-here")?.textContent).toBe(cloudPlanRecoveryLabels(currentLanguage()).runHere);
  expect(button("dismiss")?.textContent).toBe(translate("harness.notNow"));
  // Retry, This Mac and Not now answer their press.
  await act(async () => button("retry")!.click());
  await act(async () => button("run-here")!.click());
  await act(async () => button("dismiss")!.click());
  expect(pressed).toEqual(["retry", "run-here", "dismiss"]);
  // An app action on its way: it is busy, and the app actions are disabled until it answers.
  await act(async () => button("buy-credits")!.click());
  expect(ran).toEqual(["buy-credits"]);
  expect(button("buy-credits")?.getAttribute("aria-busy")).toBe("true");
  expect(button("buy-credits")?.disabled).toBe(true);
  expect(button("own-login")?.getAttribute("aria-busy")).toBe("false");
  expect(button("own-login")?.disabled).toBe(true);
  await act(async () => button("own-login")!.click());
  expect(ran).toEqual(["buy-credits"]);
  // The plan's Subscribe on its way: Upgrade is busy and disabled, and a second press asks nothing.
  expect(button("upgrade")?.getAttribute("aria-busy")).toBe("false");
  await act(async () => button("upgrade")!.click());
  expect(subscribed).toEqual(["cloud.plan.subscribe"]);
  expect(button("upgrade")?.getAttribute("aria-busy")).toBe("true");
  expect(button("upgrade")?.disabled).toBe(true);
  await act(async () => button("upgrade")!.click());
  expect(subscribed).toEqual(["cloud.plan.subscribe"]);
});

test("a start that waits for the agreement: Review keeps the card's own look on ui/Button and opens the sheet", async () => {
  let reviewed = 0;
  const { host } = await draw(refused("cloud_inference_consent_needed", { reason: "consent" }, "Agree first."), {
    onReviewConsent: () => reviewed++,
  });
  const review = host.querySelector<HTMLButtonElement>('[data-cloud-consent] [data-action="review-consent"]')!;
  expect(review.tagName).toBe("BUTTON");
  expect(review.type).toBe("button");
  expect(review.className).toBe("acpmux-cloud-ask__button");
  expect(review.getAttribute("data-role")).toBe("default");
  for (const look of BUTTON_LOOK) expect(review.hasAttribute(look), look).toBe(false);
  expect(review.disabled).toBe(false);
  expect(review.textContent).toBe(translate("cloudIncluded.review"));
  await act(async () => review.click());
  expect(reviewed).toBe(1);
});
