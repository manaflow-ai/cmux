// The shared-data consent sheet: shown when the mode needs the person's agreement, never when they agreed; a
// team member whose admin has not allowed it cannot agree; agreeing sends exactly one ask, with the press's ticket;
// "Not now" (the default button) changes nothing.
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { InferenceConsentDialog } from "./InferenceConsentDialog";
import {
  agreeToSharedData,
  CLOUD_INFERENCE_OPTION,
  consentView,
  type ConsentPort,
  type InferenceTiers,
} from "./inferenceConsent";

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
    retained_multiplier: 5,
    estimated_prompts: { zdr: 80, retained: 400 },
    ...over,
  },
});

type Sent = { configId: string; value: string; ticket: string };
function fakePort(press = true) {
  const sent: Sent[] = [];
  const tickets: string[] = [];
  const port: ConsentPort = {
    ticket: async (configId, value) => {
      if (!press) return undefined;
      const t = `ticket:${configId}:${value}`;
      tickets.push(t);
      return t;
    },
    set: async (configId, value, to) => {
      sent.push({ configId, value, ticket: to.ticket });
      return { inference: tiers({ consented_at: 1, active: true }) };
    },
  };
  return { port, sent, tickets };
}

async function render(
  view: ReturnType<typeof consentView>,
  port: ConsentPort,
  on: { closed: number; agreed: InferenceTiers[]; paid?: number },
) {
  if (!view.show) throw new Error("nothing to show");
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
  root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () => {
    root!.render(
      <InferenceConsentDialog
        view={view}
        port={port}
        onClose={() => on.closed++}
        onAgreed={(t) => on.agreed.push(t!)}
        {...(on.paid !== undefined ? { onPayForZdr: () => on.paid!++ } : {})}
      />,
    );
  });
  await settleReact();
  const doc = dom.window.document;
  return { doc, button: (id: string) => doc.querySelector(`[data-testid="${id}"]`) as HTMLButtonElement };
}

test("shown when the picked model needs agreement, and never once the person agreed or where it is not offered", () => {
  expect(consentView(tiers())).toMatchObject({
    show: true,
    provider: "Particle",
    models: ["Particle-1"],
    multiplier: null,
    prompts: 400,
    team: "none",
    canAgree: true,
  });
  expect(consentView(tiers({ consented_at: 1, active: true }))).toEqual({ show: false, reason: "agreed" });
  expect(consentView(tiers({ available: false }))).toEqual({ show: false, reason: "unavailable" });
  expect(consentView({ state: "unavailable" })).toEqual({ show: false, reason: "unavailable" });
  expect(consentView(undefined)).toEqual({ show: false, reason: "unavailable" });
  // A model the backend names with its provider is listed bare: the sheet names the provider once.
  expect(
    consentView(tiers({ models: [{ id: "particle-ai/glm-5.3-flash", name: "GLM 5.3 Flash (Particle)" }] })),
  ).toMatchObject({ models: ["GLM 5.3 Flash"] });
  // Even when a backend reports a retained_multiplier, multiplier stays null.
  expect(consentView(tiers({ retained_multiplier: null }))).toMatchObject({ multiplier: null });
  expect(consentView(tiers({ retained_multiplier: 1.5 }))).toMatchObject({ multiplier: null });
  expect(consentView(tiers({ retained_multiplier: 5 }))).toMatchObject({ multiplier: null });
});

test("the ask is short: who may keep the data, where it is turned off, and never a multiplier; Not now has the focus", async () => {
  const on = { closed: 0, agreed: [] as InferenceTiers[] };
  const { port, sent } = fakePort();
  const { doc, button } = await render(consentView(tiers()), port, on);
  const text = doc.body.textContent ?? "";
  expect(text).toContain("Particle may retain and use your prompts and outputs.");
  expect(text).toContain("Use Particle in shared-data mode?");
  expect(text).not.toContain("more included usage");
  expect(text).not.toContain("5×");
  expect(text).toContain("You can turn this off in Settings");
  expect(doc.querySelector('[data-testid="inference-consent-points"]')).toBeNull();
  // It names the models shared-data mode covers.
  expect(doc.querySelector('[data-testid="inference-consent-models"]')?.textContent).toContain("Particle-1");
  expect(doc.querySelector('[role="alertdialog"]')).not.toBeNull();
  expect(doc.querySelector('[data-testid="inference-consent-team"]')).toBeNull();
  // The default is "Not now": pressing it changes nothing.
  expect(doc.activeElement).toBe(button("inference-consent-not-now"));
  await act(async () => button("inference-consent-not-now").click());
  expect(on).toEqual({ closed: 1, agreed: [] });
  expect(sent).toEqual([]);
});

test("free for everyone signed in: the title says free, and the lead says cmux keeps the data to train models", async () => {
  // cmux issue https://github.com/manaflow-ai/cmux/issues/74496: the backend says shared-data mode is free (`free`)
  // and has no multiple; the person agrees knowing cmux keeps prompts and outputs for training.
  const view = consentView(tiers({ free: true, retained_multiplier: null }));
  expect(view).toMatchObject({ show: true, free: true, multiplier: null });
  const on = { closed: 0, agreed: [] as InferenceTiers[] };
  const { port } = fakePort();
  const { doc } = await render(view, port, on);
  const text = doc.body.textContent ?? "";
  expect(text).toContain("Use Particle free with shared data?");
  expect(text).toContain("Particle and cmux may keep and use your prompts and outputs to improve and train models.");
  expect(text).toContain("Free while signed in, within fair-use limits.");
  expect(text).not.toContain("more included usage");
  expect(consentView(tiers())).toMatchObject({ free: false });
});

test("Agree and use sends exactly one ask, with the ticket of that press", async () => {
  const on = { closed: 0, agreed: [] as InferenceTiers[] };
  const { port, sent, tickets } = fakePort();
  const { button } = await render(consentView(tiers()), port, on);
  await act(async () => button("inference-consent-agree").click());
  await settleReact();
  expect(tickets).toEqual([`ticket:${CLOUD_INFERENCE_OPTION}:agree`]);
  expect(sent).toEqual([
    { configId: CLOUD_INFERENCE_OPTION, value: "agree", ticket: `ticket:${CLOUD_INFERENCE_OPTION}:agree` },
  ]);
  expect(on.agreed).toHaveLength(1);
  expect(on.agreed[0]!.retention!.active).toBe(true);
  expect(on.closed).toBe(0);
});

test("with no press to reserve nothing is sent, and the sheet says it did not go through", async () => {
  const on = { closed: 0, agreed: [] as InferenceTiers[] };
  const { port, sent } = fakePort(false);
  const { doc, button } = await render(consentView(tiers()), port, on);
  await act(async () => button("inference-consent-agree").click());
  await settleReact();
  expect(sent).toEqual([]);
  expect(on.agreed).toEqual([]);
  expect(doc.querySelector('[role="alert"]')?.textContent).toContain("Nothing was changed");
});

test("a shared team: a member cannot agree until an admin allows it; an admin's one press allows it and agrees", async () => {
  const member = consentView(tiers({ team_required: true, team_enabled: false, can_manage_team: false }));
  expect(member).toMatchObject({ show: true, team: "ask_admin", canAgree: false });
  const on = { closed: 0, agreed: [] as InferenceTiers[] };
  const asMember = fakePort();
  const { doc, button } = await render(member, asMember.port, on);
  expect(button("inference-consent-agree").disabled).toBe(true);
  expect(doc.querySelector('[data-testid="inference-consent-team"]')?.textContent).toContain(
    "A team admin can turn it on",
  );
  await act(async () => button("inference-consent-agree").click());
  expect(asMember.sent).toEqual([]);
  // Called outright with a view that cannot agree: still nothing.
  if (member.show) expect(await agreeToSharedData(asMember.port, member)).toEqual({ ok: false, reason: "failed" });

  const admin = consentView(tiers({ team_required: true, team_enabled: false, can_manage_team: true }));
  expect(admin).toMatchObject({ team: "admin_enables", canAgree: true });
  const asAdmin = fakePort();
  if (admin.show) expect((await agreeToSharedData(asAdmin.port, admin)).ok).toBe(true);
  // One press gives one ticket: the team's switch and the admin's own agreement go in one ask.
  expect(asAdmin.sent.map((s) => s.value)).toEqual(["agree:team"]);
  expect(asAdmin.sent.every((s) => s.ticket === `ticket:${CLOUD_INFERENCE_OPTION}:${s.value}`)).toBe(true);
  // An allowed team asks a member like anyone.
  expect(consentView(tiers({ team_required: true, team_enabled: true }))).toMatchObject({
    team: "none",
    canAgree: true,
  });
});

test("the sheet stands in the middle of the window, both ways", async () => {
  // The shared dialog hangs a share of the height from the top; this sheet centres itself (Austin 2026-12-06)
  // with margins, so the sheet role's open and close, which move it with `scale` alone, leave its place be.
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("./inferenceConsent.css", import.meta.url), "utf8");
  const rule = css.slice(css.indexOf("\n.acpmux-inference-consent {"));
  const own = rule.slice(0, rule.indexOf("}"));
  for (const line of ["inset: 0;", "margin: auto;", "height: fit-content;"]) expect(own).toContain(line);
  expect(own).not.toMatch(/transform|translate/);
});

test("after 5-prompt ZDR trial ends, the sheet presents both Use Free · Non-ZDR and Pay for ZDR", async () => {
  const exhausted: InferenceTiers = {
    ...tiers({ free: true, retained_multiplier: null }),
    included: { plan: "free", zdr_trial: { limit: 5, used: 5, remaining: 0 } },
    zdr_trial: { limit: 5, used: 5, remaining: 0 },
  };
  const view = consentView(exhausted);
  expect(view).toMatchObject({
    show: true,
    free: true,
    zdrTrial: { limit: 5, used: 5, remaining: 0 },
    zdrTrialExhausted: true,
    canAgree: true,
  });
  const on = { closed: 0, agreed: [] as InferenceTiers[], paid: 0 };
  const { port, sent } = fakePort();
  const { doc, button } = await render(view, port, on);
  const text = doc.body.textContent ?? "";
  expect(text).toContain("Free ZDR trial ended");
  expect(text).toContain("All 5 free ZDR prompts used.");
  expect(button("inference-consent-agree").textContent).toBe("Use Free · Non-ZDR");
  expect(button("inference-consent-pay-zdr").textContent).toBe("Pay for ZDR");
  expect(button("inference-consent-not-now").textContent).toContain("Not now");

  // Pay for ZDR opens billing without recording shared-data consent.
  await act(async () => button("inference-consent-pay-zdr").click());
  expect(on.paid).toBe(1);
  expect(sent).toEqual([]);

  // Use Free · Non-ZDR records consent with the press's ticket.
  await act(async () => button("inference-consent-agree").click());
  await settleReact();
  expect(sent).toEqual([
    { configId: CLOUD_INFERENCE_OPTION, value: "agree", ticket: `ticket:${CLOUD_INFERENCE_OPTION}:agree` },
  ]);
  expect(on.agreed).toHaveLength(1);
});

test("disabled solid buttons in the consent sheet are visually dimmed and non-interactive", async () => {
  const blocked: InferenceTiers = {
    ...tiers({ free: true, team_required: true, team_enabled: false, can_manage_team: false }),
    included: { plan: "free", zdr_trial: { limit: 5, used: 5, remaining: 0 } },
    zdr_trial: { limit: 5, used: 5, remaining: 0 },
  };
  const view = consentView(blocked);
  const on = { closed: 0, agreed: [] as InferenceTiers[], paid: 0 };
  const { port } = fakePort();
  const { button } = await render(view, port, on);
  // Team member cannot opt into shared-data, but can still pay for ZDR.
  expect(button("inference-consent-agree").disabled).toBe(true);
  expect(button("inference-consent-pay-zdr").disabled).toBe(false);
  const { readFileSync } = await import("node:fs");
  const css = readFileSync(new URL("./inferenceConsent.css", import.meta.url), "utf8");
  expect(css).toContain("opacity: 0.42;");
  expect(css).toContain("cursor: not-allowed;");
  expect(css).toContain('.acpmux-inference-consent .ui-btn[data-variant="solid"]:is([data-disabled], :disabled)');
});
