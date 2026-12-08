// Where the shared-data consent is asked (InferenceConsentHost.tsx): in the app's own dialog when the page runs
// in the app, with the sheet's words; Agree sets the option with the ticket the app minted on the person's click,
// and nothing else; "Not now" sends nothing. Outside the app, on an app that does not know the request, and for a
// member who cannot agree, the page draws its own sheet.
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CloudInferenceStore, type InferenceBridge } from "./cloudV2Inference";
import { InferenceConsentHost } from "./InferenceConsentHost";
import type { InferenceTiers } from "./inferenceConsent";
import type { NativeConsent, NativeConsentAsk } from "./nativeConsent";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "KeyboardEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const tiers = (over: Partial<NonNullable<InferenceTiers["retention"]>> = {}): InferenceTiers => ({
  state: "included",
  tier: "zdr",
  retention: {
    available: true,
    providers: ["Particle"],
    models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
    consented_at: null,
    team_required: false,
    team_enabled: false,
    can_manage_team: false,
    active: false,
    quota: [],
    retained_multiplier: 3,
    ...over,
  },
});
const answer = (inference: InferenceTiers) => ({ _meta: { "cmux.cloud": { inference } } });

function fakeBridge(status: InferenceTiers, fail = false) {
  const asked: { value: string; pressed?: string }[] = [];
  const bridge: InferenceBridge = {
    ask: async (value, pressed) => {
      asked.push({ value, ...(pressed ? { pressed } : {}) });
      if (value === "status") return answer(status);
      if (fail) throw new Error("refused");
      return answer(tiers({ consented_at: 1, active: true }));
    },
    ticket: async (value) => `page:${value}`,
  };
  return { bridge, asked };
}

async function draw(status: InferenceTiers, native: NativeConsent | null, fail = false) {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) if (!saved.has(key)) saved.set(key, scope[key]);
  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(scope, {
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
  });
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge(status, fail);
  store.connect(bridge);
  root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () => root!.render(<InferenceConsentHost store={store} native={native} />));
  const doc = dom.window.document;
  const settle = async () => {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    await settleReact();
  };
  const outcome = { agreed: 0, closed: 0 };
  const open = async () => {
    await act(async () => {
      await store.askConsent({ onAgreed: () => outcome.agreed++, onClosed: () => outcome.closed++ });
    });
    await settle();
  };
  return {
    store,
    asked,
    outcome,
    open,
    settle,
    sheet: (id: string) => doc.querySelector<HTMLButtonElement>(`[data-testid="${id}"]`),
    sets: () => asked.filter((a) => a.value !== "status"),
  };
}

function fakeApp(reply: unknown) {
  const asks: NativeConsentAsk[] = [];
  const native: NativeConsent = async (ask) => {
    asks.push(ask);
    if (reply instanceof Error) throw reply;
    return reply as Awaited<ReturnType<NativeConsent>>;
  };
  return { native, asks };
}

test("in the app the ask is the app's dialog, with the sheet's words, and the page draws no sheet", async () => {
  const app = fakeApp(new Promise(() => {}));
  const page = await draw(tiers(), app.native);
  await page.open();
  expect(app.asks).toHaveLength(1);
  expect(app.asks[0]!.title).toBe("Use Particle in shared-data mode?");
  expect(app.asks[0]!.title).not.toMatch(/more included usage|×/);
  expect(app.asks[0]!.lines.length).toBeGreaterThanOrEqual(2);
  expect(app.asks[0]!.lines.join(" ")).toContain("Particle-1");
  expect(app.asks[0]!.value).toBe("agree");
  expect(app.asks[0]!.agree.length).toBeGreaterThan(0);
  expect(app.asks[0]!.decline.length).toBeGreaterThan(0);
  expect(page.sheet("inference-consent-agree")).toBeNull();
  expect(page.sets()).toEqual([]);
});

test("Agree in the app's dialog sets the option once, with the app's ticket and no other", async () => {
  const app = fakeApp({ answer: "agree", ticket: "app-ticket" });
  const page = await draw(tiers(), app.native);
  await page.open();
  expect(page.sets()).toEqual([{ value: "agree", pressed: "app-ticket" }]);
  expect(page.outcome).toEqual({ agreed: 1, closed: 0 });
  expect(page.store.consent()).toBeUndefined();
});

test("a team admin's agreement in the app's dialog is the one team ask", async () => {
  const app = fakeApp({ answer: "agree", ticket: "app-ticket" });
  const page = await draw(tiers({ team_required: true, can_manage_team: true }), app.native);
  await page.open();
  expect(app.asks[0]!.value).toBe("agree:team");
  expect(page.sets()).toEqual([{ value: "agree:team", pressed: "app-ticket" }]);
});

test("Not now, and an agreement with no ticket, send nothing", async () => {
  for (const reply of [{ answer: "decline" }, { answer: "agree" }, { answer: "agree", ticket: "" }, undefined]) {
    const app = fakeApp(reply);
    const page = await draw(tiers(), app.native);
    await page.open();
    expect(page.sets()).toEqual([]);
    expect(page.outcome).toEqual({ agreed: 0, closed: 1 });
    expect(page.sheet("inference-consent-agree")).toBeNull();
    act(() => root?.unmount());
    root = undefined;
  }
});

test("an app that does not know the request: the page's own sheet, whose Agree takes the page's ticket", async () => {
  const app = fakeApp(new Error("unsupported"));
  const page = await draw(tiers(), app.native);
  await page.open();
  expect(app.asks).toHaveLength(1);
  const agree = page.sheet("inference-consent-agree");
  expect(agree).not.toBeNull();
  await act(async () => agree!.click());
  await page.settle();
  expect(page.sets()).toEqual([{ value: "agree", pressed: "page:agree" }]);
  expect(page.outcome).toEqual({ agreed: 1, closed: 0 });
});

test("outside the app the page draws its own sheet and asks no app", async () => {
  const page = await draw(tiers(), null);
  await page.open();
  expect(page.sheet("inference-consent-not-now")).not.toBeNull();
  // The default (no `native` given) outside the app is the sheet too: this page has no app to ask.
  const app = fakeApp({ answer: "agree", ticket: "never" });
  expect(app.asks).toEqual([]);
});

test("a member who cannot agree reads the page's sheet: the app is not asked", async () => {
  const app = fakeApp({ answer: "agree", ticket: "app-ticket" });
  const page = await draw(tiers({ team_required: true, can_manage_team: false }), app.native);
  await page.open();
  expect(app.asks).toEqual([]);
  expect(page.sheet("inference-consent-agree")?.disabled).toBe(true);
  expect(page.sets()).toEqual([]);
});

test("an agreement the bridge refuses opens the page's sheet saying it failed", async () => {
  const app = fakeApp({ answer: "agree", ticket: "app-ticket" });
  const page = await draw(tiers(), app.native, true);
  await page.open();
  expect(page.sets()).toEqual([{ value: "agree", pressed: "app-ticket" }]);
  expect(page.outcome).toEqual({ agreed: 0, closed: 0 });
  expect(page.sheet("inference-consent-agree")).not.toBeNull();
  expect(dom!.window.document.querySelector('[role="alert"]')).not.toBeNull();
});

test("when the 5-prompt ZDR trial is exhausted, the page draws its two-choice sheet so Pay for ZDR is available", async () => {
  const app = fakeApp({ answer: "agree", ticket: "app-ticket" });
  const exhausted: InferenceTiers = {
    ...tiers({ free: true, retained_multiplier: null }),
    included: { plan: "free", zdr_trial: { limit: 5, used: 5, remaining: 0 } },
    zdr_trial: { limit: 5, used: 5, remaining: 0 },
  };
  let paid = 0;
  const page = await draw(exhausted, app.native);
  await act(async () =>
    root!.render(<InferenceConsentHost store={page.store} native={app.native} onPayForZdr={() => paid++} />),
  );
  await page.open();
  // Does not fall back to the 2-button native dialog: both choices are shown in the page's sheet.
  expect(app.asks).toEqual([]);
  expect(page.sheet("inference-consent-agree")?.textContent).toBe("Use Free · Non-ZDR");
  expect(page.sheet("inference-consent-pay-zdr")?.textContent).toBe("Pay for ZDR");
  await act(async () => page.sheet("inference-consent-pay-zdr")!.click());
  await page.settle();
  expect(paid).toBe(1);
  expect(page.store.consent()).toBeUndefined();
});
