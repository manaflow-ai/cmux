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

test("Buy usage credits opens the checkout the backend names; where none is sold it opens billing, never nothing", async () => {
  const limit = { ...zdrUsed, credits: { kind: "inference", balance: 0, can_buy: true } };
  const sells = new CloudInferenceStore();
  const sold = fakeBridge(() => ({ _meta: { "cmux.cloud": { checkout: { url: "https://pay.example/c/1" } } } }));
  sells.connect(sold.bridge);
  const opened: string[] = [];
  const handlersOf = (store: CloudInferenceStore) =>
    cloudLimitAppHandlers(
      store,
      (url) => opened.push(url),
      () => opened.push("settings"),
    );
  const first = await draw(refused("cloud_inference_limit", { limit }), sells, { limitHandlers: handlersOf(sells) });
  // The shared-data switch and the person's own account are not on the limit's card: the ways to pay are.
  expect(first.actions()).toEqual(["buy-credits"]);
  await act(async () => first.button("buy-credits")!.click());
  await first.settle();
  expect(sold.asked).toEqual([{ value: "checkout:inference" }]);
  // Credits the backend names no kind for are bought the same way, with no kind asked.
  await sells.checkout();
  expect(sold.asked[1]).toEqual({ value: "checkout" });
  expect(opened).toEqual(["https://pay.example/c/1"]);
  expect(first.doc.querySelector("[data-limit-changed]")).not.toBeNull();
  await act(async () => root!.unmount());
  root = undefined;
  dom?.window.close();
  resetCloudLimitSheetsForTest();

  // The backend says it sells credits and then names no page: the billing page, with the packs and the plan.
  const none = new CloudInferenceStore();
  none.connect(fakeBridge(() => new Error("cloud_inference takes status, agree, revoke")).bridge);
  const second = await draw(refused("cloud_inference_limit", { limit }), none, { limitHandlers: handlersOf(none) });
  await act(async () => second.button("buy-credits")!.click());
  await second.settle();
  expect(opened).toEqual(["https://pay.example/c/1", "settings"]);
  expect(second.doc.querySelector("[data-limit-error]")).toBeNull();
  expect(second.doc.querySelector("[data-limit-changed]")).toBeNull();
});

test("credits that cannot be bought here: the button opens billing without asking for a checkout", async () => {
  const store = new CloudInferenceStore();
  const asked = fakeBridge();
  store.connect(asked.bridge);
  const opened: string[] = [];
  const limit = { ...zdrUsed, credits: { kind: "inference", balance: 0, can_buy: false } };
  const { actions, button, settle, doc } = await draw(refused("cloud_inference_limit", { limit }), store, {
    limitHandlers: cloudLimitAppHandlers(
      store,
      (url) => opened.push(url),
      () => opened.push("settings"),
    ),
  });
  expect(actions()).toEqual(["buy-credits"]);
  await act(async () => button("buy-credits")!.click());
  await settle();
  expect(opened).toEqual(["settings"]);
  expect(asked.asked.filter((ask) => ask.value.startsWith("checkout"))).toEqual([]);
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

test("after the 5-prompt ZDR trial ends, the inline start refusal shows both Use Free · Non-ZDR and Pay for ZDR", async () => {
  const store = new CloudInferenceStore();
  const exhaustedStatus: InferenceTiers = {
    ...shared(false),
    included: { plan: "free", zdr_trial: { limit: 5, used: 5, remaining: 0 } },
    zdr_trial: { limit: 5, used: 5, remaining: 0 },
  };
  const { bridge } = fakeBridge((value) => answer(value === "agree" ? shared(true) : exhaustedStatus));
  store.connect(bridge);
  let paid = 0;
  const { button, sheet, settle } = await draw(
    refused("cloud_inference_consent_needed", {
      reason: "consent",
      zdr_trial_used: 5,
      zdr_trial_limit: 5,
      zdr_trial_exhausted: true,
    }),
    store,
    {
      onReviewConsent: () => store.askConsent({ zdrTrialExhausted: true }),
      onPayForZdr: () => paid++,
    },
  );
  expect(button("review-consent")?.textContent).toBe("Use Free · Non-ZDR");
  expect(button("pay-for-zdr")?.textContent).toBe("Pay for ZDR");
  await act(async () => button("pay-for-zdr")!.click());
  expect(paid).toBe(1);
  await act(async () => button("review-consent")!.click());
  await settle();
  expect(sheet("inference-consent-agree")?.textContent).toBe("Use Free · Non-ZDR");
  expect(sheet("inference-consent-pay-zdr")?.textContent).toBe("Pay for ZDR");
});
