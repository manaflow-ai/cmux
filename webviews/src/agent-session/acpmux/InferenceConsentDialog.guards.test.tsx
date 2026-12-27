// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { InferenceConsentDialog } from "./InferenceConsentDialog";
import { consentView, type ConsentPort, type InferenceTiers } from "./inferenceConsent";
import { settleReact } from "../../../test/support/domTeardown";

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
  const next: Record<string, unknown> = {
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
});

const TIERS: InferenceTiers = {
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
  },
};

test("InferenceConsentDialog deduplicates same-tick agrees, recovers from sync port throws, and ignores late unmount resolution", async () => {
  const container = installDom();
  const view = consentView(TIERS);
  if (!view.show) throw new Error("expected consentView to show");

  let ticketCalls = 0;
  let agreedCalls = 0;
  let throwSync = true;
  let resolveTicket!: (ticket: string | undefined) => void;
  const port: ConsentPort = {
    ticket: () => {
      ticketCalls += 1;
      if (throwSync) {
        throwSync = false;
        throw new Error("sync ticket fail");
      }
      return new Promise((resolve) => {
        resolveTicket = resolve;
      });
    },
    set: async () => ({ inference: TIERS }),
  };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <InferenceConsentDialog
        view={view}
        port={port}
        onClose={() => undefined}
        onAgreed={() => {
          agreedCalls += 1;
        }}
      />,
    );
  });

  const agreeBtn = () => document.querySelector<HTMLButtonElement>("[data-testid='inference-consent-agree']")!;
  const notNowBtn = () => document.querySelector<HTMLButtonElement>("[data-testid='inference-consent-not-now']")!;

  // Sync throw must not trap pending=true: buttons unlock and alert renders.
  await act(async () => {
    agreeBtn().click();
    await Promise.resolve();
  });
  expect(ticketCalls).toBe(1);
  expect(agreeBtn().disabled).toBe(false);
  expect(notNowBtn().disabled).toBe(false);
  expect(document.querySelector("[role='alert']")).not.toBeNull();

  // Same-tick double click calls port.ticket only once.
  await act(async () => {
    const el = agreeBtn();
    el.click();
    el.click();
  });
  expect(ticketCalls).toBe(2);
  expect(agreeBtn().disabled).toBe(true);

  // Unmount before resolution: late agreement must not invoke onAgreed.
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  await act(async () => {
    resolveTicket("ticket-1");
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(agreedCalls).toBe(0);
});
