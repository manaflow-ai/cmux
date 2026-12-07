// l10n-allow-file: test fixture prompts and host words, not shipped UI.
// Where the shared-data consent sheet opens from, and what the limit card's own buttons do (CloudLimitActions.tsx,
// InferenceConsentHost.tsx, cloudV2Inference.ts): a start that waits for the agreement opens the sheet (its Review
// button on a press, when the page could not read the facts by itself); the limit card's shared-data switch opens
// the sheet and never Settings; its zero-data-retention switch revokes at once; Buy credits opens the checkout page
// the backend names or says purchases are not available; after any of them Retry leads.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { cloudLimitAppHandlers } from "./cloudLimitHandlers";
import { setCloudPlanForTest } from "./cloudMachines";
import { CloudStartView } from "./CloudStartView";
import { resetCloudLimitSheetsForTest } from "./CloudLimitActions";
import { cloudStartEnded, type CloudStartProgress } from "./cloudStartProgress";
import { CloudInferenceStore, cloudInference, type InferenceBridge } from "./cloudV2Inference";
import { InferenceConsentHost } from "./InferenceConsentHost";
import type { InferenceTiers } from "./inferenceConsent";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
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
  cloudInference.resetForTests();
  resetCloudLimitSheetsForTest();
});

const shared = (active = false): InferenceTiers => ({
  state: "included",
  tier: active ? "retained" : "zdr",
  retention: {
    available: true,
    providers: ["Particle"],
    models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
    consented_at: active ? 1 : null,
    team_required: false,
    team_enabled: false,
    can_manage_team: false,
    active,
    quota: [],
    retained_multiplier: 5,
  },
});
const answer = (inference: unknown) => ({ _meta: { "cmux.cloud": { inference } } });

function fakeBridge(reply: (value: string) => unknown = (value) => answer(shared(value === "agree"))) {
  const asked: { value: string; pressed?: string }[] = [];
  const bridge: InferenceBridge = {
    ask: async (value, pressed) => {
      asked.push({ value, ...(pressed ? { pressed } : {}) });
      const said = reply(value);
      if (said instanceof Error) throw said;
      return said;
    },
    ticket: async (value) => `t:${value}`,
  };
  return { bridge, asked };
}

const begun: CloudStartProgress = { key: "k", task: "fix the build", state: "starting", folder: "paint" };
const refused = (code: string, details?: Record<string, unknown>) =>
  cloudStartEnded(begun, "k", { ok: false, code, message: "Refused.", ...(details ? { details } : {}) })!;

async function draw(
  start: CloudStartProgress,
  store: CloudInferenceStore,
  props: Partial<Parameters<typeof CloudStartView>[0]> = {},
) {
  const host = installDom();
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <>
        <CloudStartView start={start} {...props} />
        <InferenceConsentHost store={store} />
      </>,
    ),
  );
  const doc = dom!.window.document;
  const settle = async () => {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    await settleReact();
  };
  return {
    doc,
    settle,
    actions: () =>
      [...doc.querySelectorAll("[data-cloud-limit-actions] [data-action]")].map((b) => b.getAttribute("data-action")),
    button: (action: string) => doc.querySelector<HTMLButtonElement>(`[data-action="${action}"]`),
    /** The chat's line under the sheet: "See options" puts the sheet in front again. */
    reopen: async () => {
      await act(async () =>
        doc.querySelector<HTMLButtonElement>('[data-cloud-limit-line] [data-action="options"]')!.click(),
      );
    },
    sheet: (id: string) => doc.querySelector<HTMLButtonElement>(`[data-testid="${id}"]`),
  };
}

const zdrUsed = { kind: "inference_zdr", plan: "next_max", unit: "usd", used: 8, limit: 8 };

test("a start that waits for the agreement: Review opens the sheet, Agree records it on that press", async () => {
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge();
  store.connect(bridge);
  const said: string[] = [];
  store.setStartHandlers({ onAgreed: () => said.push("agreed"), onClosed: () => said.push("closed") });
  const { button, sheet, settle } = await draw(
    refused("cloud_inference_consent_needed", { reason: "consent" }),
    store,
    { onReviewConsent: () => store.reviewForStart() },
  );
  // No Set up Cloud card: the consent is the way on.
  expect(dom!.window.document.querySelector("[data-setup]")).toBeNull();
  expect(sheet("inference-consent-agree")).toBeNull();
  await act(async () => button("review-consent")!.click());
  await settle();
  expect(asked).toEqual([{ value: "status" }]);
  expect(sheet("inference-consent-agree")).not.toBeNull();
  await act(async () => sheet("inference-consent-agree")!.click());
  await settle();
  expect(asked[1]).toEqual({ value: "agree", pressed: "t:agree" });
  expect(said).toEqual(["agreed"]);
  expect(sheet("inference-consent-agree")).toBeNull();
});

test("Not now on that sheet records nothing and tells the start, which falls back to Set up Cloud", async () => {
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge();
  store.connect(bridge);
  const said: string[] = [];
  store.setStartHandlers({ onAgreed: () => said.push("agreed"), onClosed: () => said.push("closed") });
  const { sheet, settle } = await draw(refused("cloud_inference_consent_needed"), store);
  await act(async () => void store.reviewForStart());
  await settle();
  await act(async () => sheet("inference-consent-not-now")!.click());
  await settle();
  expect(said).toEqual(["closed"]);
  expect(asked.map((ask) => ask.value)).toEqual(["status"]);
});

test("a mode this account is not offered asks nothing and tells the start so", async () => {
  const store = new CloudInferenceStore();
  store.connect(fakeBridge(() => answer({ state: "unavailable", reason: "not_configured" })).bridge);
  const said: string[] = [];
  store.setStartHandlers({ onUnavailable: () => said.push("unavailable") });
  expect(await store.reviewForStart()).toBe("unavailable");
  expect(said).toEqual(["unavailable"]);
  expect(store.consent()).toBeUndefined();
});

test("the limit card's shared-data switch opens the sheet, never Settings; agreed, Retry leads", async () => {
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge();
  store.connect(bridge);
  const opened: string[] = [];
  const handlers = cloudLimitAppHandlers(
    store,
    (url) => opened.push(url),
    (action) => opened.push(`settings:${action}`),
  );
  let retried = 0;
  const limit = { ...zdrUsed, switch_to: "retained", retained_multiplier: 5 };
  const { actions, button, sheet, settle, doc } = await draw(refused("cloud_inference_limit", { limit }), store, {
    limitHandlers: handlers,
    onRetry: () => retried++,
  });
  expect(actions()).toEqual(["switch-retained", "own-login", "retry"]);
  await act(async () => button("switch-retained")!.click());
  await settle();
  expect(opened).toEqual([]);
  expect(sheet("inference-consent-agree")).not.toBeNull();
  await act(async () => sheet("inference-consent-agree")!.click());
  await settle();
  expect(asked.map((ask) => ask.value)).toEqual(["status", "agree"]);
  expect(actions()[0]).toBe("retry");
  expect(button("retry")?.getAttribute("data-role")).toBe("default");
  expect(doc.querySelector("[data-limit-changed]")).not.toBeNull();
  await act(async () => button("retry")!.click());
  expect(retried).toBe(1);
});

test("Not now on the limit card's sheet leaves the card as it was", async () => {
  const store = new CloudInferenceStore();
  store.connect(fakeBridge().bridge);
  const limit = { ...zdrUsed, switch_to: "retained" };
  const { actions, button, sheet, settle, doc } = await draw(refused("cloud_inference_limit", { limit }), store, {
    limitHandlers: cloudLimitAppHandlers(
      store,
      () => undefined,
      () => undefined,
    ),
    onRetry: () => undefined,
  });
  await act(async () => button("switch-retained")!.click());
  await settle();
  await act(async () => sheet("inference-consent-not-now")!.click());
  await settle();
  expect(actions()[0]).toBe("switch-retained");
  expect(doc.querySelector("[data-limit-changed]")).toBeNull();
  expect(button("switch-retained")?.disabled).toBe(false);
});

test("the shared-data quota used: the zero-data-retention switch turns shared-data off at once", async () => {
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge(() => answer(shared(false)));
  store.connect(bridge);
  const limit = { kind: "inference_retained", plan: "next_max", unit: "usd", used: 40, limit: 40, switch_to: "zdr" };
  const { actions, button, settle, sheet } = await draw(
    refused("cloud_inference_limit", { limit, tier: "retained" }),
    store,
    {
      limitHandlers: cloudLimitAppHandlers(
        store,
        () => undefined,
        () => undefined,
      ),
      onRetry: () => undefined,
    },
  );
  expect(actions()[0]).toBe("switch-zdr");
  await act(async () => button("switch-zdr")!.click());
  await settle();
  expect(asked).toEqual([{ value: "revoke", pressed: "t:revoke" }]);
  expect(sheet("inference-consent-agree")).toBeNull();
  expect(actions()[0]).toBe("retry");
});

test("Buy credits opens the checkout the backend names; with none it says so instead of doing nothing", async () => {
  const limit = { ...zdrUsed, credits: { kind: "inference", balance: 0, can_buy: true } };
  const sells = new CloudInferenceStore();
  const sold = fakeBridge(() => ({ _meta: { "cmux.cloud": { checkout: { url: "https://pay.example/c/1" } } } }));
  sells.connect(sold.bridge);
  const opened: string[] = [];
  const first = await draw(refused("cloud_inference_limit", { limit }), sells, {
    limitHandlers: cloudLimitAppHandlers(
      sells,
      (url) => opened.push(url),
      () => opened.push("settings"),
    ),
    onRetry: () => undefined,
  });
  await act(async () => first.button("buy-credits")!.click());
  await first.settle();
  expect(sold.asked).toEqual([{ value: "checkout:inference" }]);
  // Credits the backend names no kind for are bought the same way, with no kind asked.
  await sells.checkout();
  expect(sold.asked[1]).toEqual({ value: "checkout" });
  expect(opened).toEqual(["https://pay.example/c/1"]);
  expect(first.actions()[0]).toBe("retry");
  await act(async () => root!.unmount());
  root = undefined;
  dom?.window.close();

  const none = new CloudInferenceStore();
  none.connect(fakeBridge(() => new Error("cloud_inference takes status, agree, revoke")).bridge);
  const second = await draw(refused("cloud_inference_limit", { limit }), none, {
    limitHandlers: cloudLimitAppHandlers(
      none,
      (url) => opened.push(url),
      () => opened.push("settings"),
    ),
    onRetry: () => undefined,
  });
  await act(async () => second.button("buy-credits")!.click());
  await second.settle();
  expect(opened).toEqual(["https://pay.example/c/1"]);
  expect(second.doc.querySelector("[data-limit-error]")?.textContent).toBe("Purchases are not available here.");
  expect(second.actions()[0]).not.toBe("retry");
});

test("credits that cannot be bought here: no Buy button, and no line about purchases or an empty balance", async () => {
  const store = new CloudInferenceStore();
  const limit = { ...zdrUsed, credits: { kind: "inference", balance: 0, can_buy: false } };
  const { actions, doc } = await draw(refused("cloud_inference_limit", { limit }), store, {
    onRetry: () => undefined,
  });
  expect(actions()).not.toContain("buy-credits");
  expect(doc.querySelector("[data-limit-no-purchase]")).toBeNull();
  expect(doc.body.textContent).not.toContain("credits left");
});

test("the team plan as the way on: Move to cmux NEXT Team, or Add a seat for a team already on it; both open billing", async () => {
  const store = new CloudInferenceStore();
  const opened: string[] = [];
  const handlers = cloudLimitAppHandlers(
    store,
    () => undefined,
    (action) => opened.push(action),
  );
  const move = await draw(
    refused("cloud_machine_limit", { limit: { kind: "machines", plan: "next_max", upgrade_to: "next_team" } }),
    store,
    { limitHandlers: handlers },
  );
  expect(move.button("team-plan")?.textContent).toBe("Move to cmux NEXT Team");
  await act(async () => move.button("team-plan")!.click());
  await move.settle();
  expect(opened).toEqual(["team-plan"]);
  await act(async () => root!.unmount());
  root = undefined;
  dom?.window.close();
  const seat = await draw(
    refused("cloud_inference_limit", { limit: { kind: "inference_zdr", plan: "next_team", upgrade_to: "next_team" } }),
    store,
    { limitHandlers: handlers },
  );
  expect(seat.button("team-plan")?.textContent).toBe("Add a seat");
});
