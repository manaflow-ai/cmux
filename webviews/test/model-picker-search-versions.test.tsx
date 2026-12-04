// Lawrence 2026-12-03, searching the model picker for "fable" (Claude Code listed Fable 5.1, Fable
// 5.2, Fable 5; OpenCode Claude Fable 5, 5.1, 5.2): "make search heuristic put bigger numbers first
// since usually we want models with bigger numbers". Search kept the catalog's order (and Claude
// Code's own menu named 5.1 first). Every section now lists a line's higher versions first, number by
// number (5.10 above 5.9), newer snapshot dates first, a stronger match (the whole name, a word's
// start) still above a bigger number. The real ModelPicker and its harness columns, in JSDOM.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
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
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu")) popup.remove();
});

afterAll(async () => {
  // A checkbox indicator's last update lands a task after the final test: let it run on this window.
  await settle();
  await teardownDom(saved, { window: dom.window, scope });
});

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));

// Lawrence's catalogs (acpmux's model catalog and OpenCode's model list on his Mac): Claude Code's
// menu names Fable 5.1 (its `top`), the catalog lists 5.2, 5.1, 5; OpenCode lists each through
// OpenRouter, oldest first.
const claude = {
  id: "claude",
  name: "Claude Code",
  pickable: true,
  top: ["claude-opus-5-5", "claude-fable-5-1"],
  models: [
    { id: "claude-opus-5-5", name: "Opus 5.5", family: "Opus" },
    { id: "claude-fable-5-2", name: "Fable 5.2", family: "Fable" },
    { id: "claude-fable-5-1", name: "Fable 5.1", family: "Fable" },
    { id: "claude-fable-5", name: "Fable 5", family: "Fable" },
  ],
};
const opencode = {
  id: "opencode",
  name: "OpenCode",
  pickable: true,
  models: [
    { id: "openrouter/anthropic/claude-fable-5", name: "OpenRouter/Claude Fable 5" },
    { id: "openrouter/anthropic/claude-fable-5.1", name: "OpenRouter/Claude Fable 5.1" },
    { id: "openrouter/anthropic/claude-fable-5.2", name: "OpenRouter/Claude Fable 5.2" },
  ],
};
// A router's long tail: multi-digit versions, dated snapshots of one version, a name with no
// version, and a name that holds the word only inside another ("Superfable").
const pi = {
  id: "pi",
  name: "Pi",
  pickable: true,
  top: ["fable-5-9", "fable-5-10"],
  models: [
    { id: "superfable-9", name: "Superfable 9" },
    { id: "fable-latest", name: "Fable Latest" },
    { id: "fable-5-9", name: "Fable 5.9" },
    { id: "fable-5", name: "Fable 5" },
    { id: "fable-5-10", name: "Fable 5.10" },
    { id: "sonnet-4", name: "Sonnet 4" },
    { id: "sonnet-4-20250514", name: "Sonnet 4 2025-05-14" },
    { id: "sonnet-4-5", name: "Sonnet 4.5" },
    { id: "sonnet-4-20250929", name: "Sonnet 4 2025-09-29" },
    // "mini" is also the start of the effort "minimal": the whole name typed still leads.
    { id: "gpt-5.1-mini", name: "GPT-5.1 mini" },
    { id: "gpt-5-mini", name: "GPT-5 mini" },
  ],
};

async function openPicker() {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={[claude, opencode, pi]}
        harness="claude"
        model="claude-opus-5-5"
        label="Opus 5.5"
        efforts={[]}
        recents={[]}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={() => {}}
        onEffort={() => {}}
        quick={{}}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
}

const doc = () => dom.window.document;

async function search(text: string) {
  const input = doc().querySelector<HTMLInputElement>(".acpmux-cols input")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, text);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await settle();
}

/// Each search section's heading and its rows' names, top to bottom.
function sections(): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  let current = "";
  for (const node of doc().querySelectorAll<HTMLElement>('.acpmux-cols-group, .acpmux-cols [role="option"]')) {
    if (node.classList.contains("acpmux-cols-group")) {
      current = node.querySelector(".acpmux-cols-group-name")?.textContent?.trim() ?? node.textContent!.trim();
      out[current] = [];
    } else out[current]?.push(node.querySelector(".acpmux-cols-name")?.textContent?.trim() ?? node.textContent!.trim());
  }
  return out;
}

const options = () =>
  [...doc().querySelectorAll<HTMLElement>('.acpmux-cols [role="option"]')].map((row) => row.textContent?.trim());

describe("model search lists bigger versions first", () => {
  test('"fable": every section newest first, sections in rail order', async () => {
    await openPicker();
    await search("fable");
    const found = sections();
    expect(Object.keys(found)).toEqual(["Claude Code", "OpenCode", "Pi"]);
    expect(found["Claude Code"]).toEqual(["Fable 5.2", "Fable 5.1", "Fable 5"]);
    expect(found["OpenCode"]).toEqual(["Claude Fable 5.2", "Claude Fable 5.1", "Claude Fable 5"]);
    // 5.10 above 5.9 above 5; the line's unnumbered name after its numbered ones; a name holding
    // "fable" only inside a word after every name a word of which starts with it, whatever its number.
    expect(found["Pi"]).toEqual(["Fable 5.10", "Fable 5.9", "Fable 5", "Fable Latest", "Superfable 9"]);
  });

  test("a version's dated snapshots: newest date first, after a higher version", async () => {
    await openPicker();
    await search("sonnet");
    expect(sections()["Pi"]).toEqual(["Sonnet 4.5", "Sonnet 4 2025-09-29", "Sonnet 4 2025-05-14", "Sonnet 4"]);
  });

  test("the whole name typed stays above a bigger number", async () => {
    await openPicker();
    await search("fable 5");
    const found = sections();
    expect(found["Claude Code"]).toEqual(["Fable 5", "Fable 5.2", "Fable 5.1"]);
    expect(found["Pi"]).toEqual(["Fable 5", "Fable 5.10", "Fable 5.9"]);
  });

  test("a whole name typed leads though its last word starts an effort", async () => {
    await openPicker();
    await search("gpt-5 mini");
    expect(sections()["Pi"]).toEqual(["GPT-5 mini", "GPT-5.1 mini"]);
  });

  // Lawrence, later on Dec 3: his Claude Code tab still showed Fable 5.1, which Claude Code's own menu
  // names, where he wants 5.2. Nothing typed, each tab lists a line's bigger version first, in the
  // place the harness's menu gave the line.
  test("with nothing typed, each tab lists a line's bigger version first, lines in the harness's order", async () => {
    await openPicker();
    const showTab = async (name: string) => {
      const tab = doc().querySelector<HTMLElement>(`.acpmux-cols-tab[role="tab"][aria-label="${name}"]`)!;
      await act(async () => tab.click());
      await settle();
    };
    await showTab("Claude Code");
    expect(options()).toEqual(["Opus 5.5", "Fable 5.2", "Fable 5.1", "Fable 5"]);
    await showTab("Pi");
    const names = options();
    expect(names.slice(0, 2)).toEqual(["Fable 5.10", "Fable 5.9"]);
    // Sonnet's versions below it, newest first, dated snapshots newest first.
    const sonnet = names.filter((name) => name?.startsWith("Sonnet"));
    expect(sonnet).toEqual(["Sonnet 4.5", "Sonnet 4 2025-09-29", "Sonnet 4 2025-05-14", "Sonnet 4"]);
  });
});
