import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";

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
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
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
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu, .acpmux-cols")) popup.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});


// Cursor and Kiro installed and signed out on a Nightly (2026-12-13): each rail read Checking…
// with a Refresh models row, and pressing it only closed the picker. Refresh asks again and keeps
// the picker open; a signed-out harness offers its own login at once.
type Entry = ModelPickerProps["catalog"][number];
const checking = (id: string, name: string): Entry => ({ id, name, models: [], checking: true }) as Entry;

async function mount(
  entries: Entry[],
  full: boolean,
  refresh: () => Promise<void> | void,
  extra: Partial<ModelPickerProps> = {},
) {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const logins: [string, string][] = [];
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={entries}
        harness={entries[0]!.id}
        label="Model"
        efforts={[]}
        recents={[]}
        quick={full ? undefined : {}}
        onLand={() => undefined}
        onEffort={() => undefined}
        onHarness={() => undefined}
        onLogIn={(harness, login) => void logins.push([harness, login])}
        catalogRefresh={{ status: "idle", refresh }}
        {...extra}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  return { logins };
}

const doc = () => dom.window.document;
const popup = () => doc().querySelector<HTMLElement>(".acpmux-cols, .acpmux-mp");
const isOpen = () => {
  const open = popup();
  // The column menu marks itself open (Base UI's data-open); the full picker is mounted only while open.
  return (
    !!open &&
    open.isConnected &&
    !open.hasAttribute("data-closed") &&
    (open.classList.contains("acpmux-mp") || open.hasAttribute("data-open"))
  );
};
const action = (label: string) =>
  [...(popup()?.querySelectorAll<HTMLElement>('button, [role="button"], [role="menuitem"]') ?? [])].find(
    (row) => (row.querySelector(".acpmux-cols-name, .acpmux-menu-label")?.textContent ?? row.textContent) === label,
  );

for (const [form, full] of [
  ["column", false],
  ["full", true],
] as const) {
  for (const [id, name] of [
    ["cursor", "Cursor"],
    ["kiro", "Kiro"],
  ] as const) {
    test(`the ${form} picker's Refresh models on a Checking ${name} asks again and stays open`, async () => {
      let asked = 0;
      let finish!: () => void;
      await mount([checking(id, name)], full, () => {
        asked++;
        return new Promise<void>((resolve) => (finish = resolve));
      });
      expect(isOpen()).toBe(true);
      const refresh = action("Refresh models");
      expect(refresh).toBeDefined();
      await act(async () => refresh!.click());
      await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
      expect(asked).toBe(1);
      expect(isOpen()).toBe(true);
      await act(async () => finish());
      await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
      expect(isOpen()).toBe(true);
    });
  }

  for (const [id, name, refusal, login] of [
    ["cursor", "Cursor", "Authentication required. Please run 'agent login'", "cursor-agent login"],
    [
      "kiro",
      "Kiro",
      "Authentication required. Not logged in. Set the KIRO_API_KEY environment variable or run `kiro-cli login` first. Then reconnect to start the Kiro agent.",
      "kiro-cli login",
    ],
  ] as const) {
    test(`the ${form} picker offers ${name}'s own login for its sign-in refusal, never Checking`, async () => {
      const entry = { id, name, models: [], unavailable: refusal, probeFailed: true, refusalConfirmed: true } as Entry;
      const picker = await mount([entry], full, () => undefined);
      expect(popup()?.textContent).not.toContain("Checking");
      const logIn = action("Log In");
      expect(logIn).toBeDefined();
      await act(async () => logIn!.click());
      expect(picker.logins).toEqual([[id, login]]);
    });
  }
}

// The person's Nightly, 2026-12-13: OpenRouter read Checking… in its tab and footer. The daemon
// answers "Connect OpenRouter in Models" (probe_retry.rs keeps it a person's step): the tab offers
// Connect at once and never Checking.
for (const [form, full] of [
  ["column", false],
  ["full", true],
] as const)
  test(`the ${form} picker offers Connect for OpenRouter's refusal, never Checking`, async () => {
    let added = 0;
    const entry = {
      id: "openrouter",
      name: "OpenRouter",
      models: [],
      unavailable: "Connect OpenRouter in Models",
      probeFailed: true,
      refusalConfirmed: true,
    } as Entry;
    await mount([entry], full, () => undefined, { onAddAgent: () => void added++ });
    expect(popup()?.textContent).not.toContain("Checking");
    const connect = action("Connect OpenRouter");
    expect(connect).toBeDefined();
    await act(async () => connect!.click());
    expect(added).toBe(1);
  });
