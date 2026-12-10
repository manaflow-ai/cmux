// l10n-allow-file: test fixtures.
// Leo's rule: a pick either takes effect or says why it didn't. Leo Int 2026-12-08: after a refused Codex
// start, Gemini 4 Neon under the Antigravity tab (the Gemini CLI route, which acpmux could not run) sent
// nothing and said nothing. Every pick the picker cannot take now reports its reason (and shows it as a toast).
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const model = (id: string, name: string) => ({ id, name, efforts: [] as string[] });

test("a pick of a harness acpmux cannot run says why and switches nothing", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const refused: string[] = [];
  const switched: string[] = [];
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <ModelPicker
        catalog={[
          {
            id: "codex",
            name: "Codex",
            pickable: true,
            models: [model("gpt-6-2-sol", "GPT-6.2 Sol"), model("gpt-6-2-astra", "GPT-6.2 Astra")],
          },
          {
            id: "gemini",
            name: "Gemini CLI",
            pickable: true,
            unavailable: "gemini exited before it answered",
            models: [model("gemini-4-neon", "Gemini 4 Neon")],
          },
        ]}
        harness="codex"
        model="gpt-6-2-sol"
        label="GPT-6.2 Sol"
        efforts={[]}
        recents={[]}
        quick={{}}
        onLand={() => undefined}
        onEffort={() => undefined}
        onHarness={(harness) => switched.push(harness)}
        onCombo={(pick) => switched.push(pick.harness)}
        onPickRefused={(reason) => refused.push(reason)}
      />,
    );
  });
  const chip = host.querySelector<HTMLElement>("[data-menu]")!;
  await act(async () => chip.click());
  const doc = dom.window.document;
  const tab = [...doc.querySelectorAll<HTMLElement>(".acpmux-cols-tab[role=tab]")].find(
    // The Gemini CLI route sits under the Antigravity tab, as in Leo Int.
    (node) => node.getAttribute("aria-label") === "Antigravity",
  );
  expect(tab).toBeDefined();
  await act(async () => tab!.click());
  const row = [...doc.querySelectorAll<HTMLElement>("[role=listbox] [role=option]")].find(
    (node) => node.querySelector(".acpmux-cols-name")?.textContent === "Gemini 4 Neon",
  );
  expect(row).toBeDefined();
  await act(async () => row!.click());
  expect(switched).toEqual([]);
  expect(refused).toEqual(["gemini exited before it answered"]);
  expect(row!.getAttribute("aria-selected")).toBe("false");
});

// Leo Int 2026-12-08: agy installed and signed in, but its cached model probe said "Authentication required", so the
// Antigravity tab listed Gemini CLI's rows (Gemini 2.5 Pro, …) and a pick never started agy. The tab is agy's: it
// lists agy's models, and a pick starts agy (a stale probe is no refusal); Gemini CLI stays its own route.
test("the Antigravity tab lists agy's models and starts agy while agy's model probe failed", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const refused: string[] = [];
  const switched: string[] = [];
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <ModelPicker
        catalog={[
          {
            id: "codex",
            name: "Codex",
            pickable: true,
            models: [model("gpt-6-2-sol", "GPT-6.2 Sol"), model("gpt-6-2-astra", "GPT-6.2 Astra")],
          },
          {
            id: "gemini",
            name: "Gemini CLI",
            pickable: true,
            models: [model("gemini-4-neon", "Gemini 4 Neon"), model("gemini-2.5-pro", "Gemini 2.5 Pro")],
          },
          {
            id: "antigravity",
            name: "Antigravity",
            pickable: true,
            unavailable: "Authentication required (code -32000)",
            probeFailed: true,
            models: [
              model("gemini-4-neon", "Gemini 4 Neon"),
              model("gemini-pro-orchestrator", "Orchestrator (Carbon)"),
            ],
          },
        ]}
        harness="codex"
        model="gpt-6-2-sol"
        label="GPT-6.2 Sol"
        efforts={[]}
        recents={[]}
        quick={{}}
        onLand={() => undefined}
        onEffort={() => undefined}
        onHarness={(harness) => switched.push(harness)}
        onCombo={(pick) => switched.push(pick.harness)}
        onPickRefused={(reason) => refused.push(reason)}
      />,
    );
  });
  const chip = host.querySelector<HTMLElement>("[data-menu]")!;
  await act(async () => chip.click());
  const doc = dom.window.document;
  const tab = [...doc.querySelectorAll<HTMLElement>(".acpmux-cols-tab[role=tab]")].find(
    (node) => node.getAttribute("aria-label") === "Antigravity",
  );
  expect(tab).toBeDefined();
  await act(async () => tab!.click());
  const rows = () => [...doc.querySelectorAll<HTMLElement>("[role=listbox] [role=option]")];
  const names = rows().map((node) => node.querySelector(".acpmux-cols-name")?.textContent);
  expect(names).toContain("Orchestrator (Carbon)");
  expect(names).not.toContain("Gemini 2.5 Pro");
  const neon = rows().find((node) => node.querySelector(".acpmux-cols-name")?.textContent === "Gemini 4 Neon");
  expect(neon).toBeDefined();
  await act(async () => neon!.click());
  expect(refused).toEqual([]);
  expect(switched).toEqual(["antigravity"]);
});
