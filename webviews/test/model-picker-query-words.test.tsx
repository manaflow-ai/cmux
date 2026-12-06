// User report 2026-12-06, on a dev build: "stuff like 'neon xhigh' and 'opus ultracode' fail to match the
// proper ones. we need test cases for complex things users will search for", and "make sure we can
// update the model catalog remotely too". The real model menu (ModelPicker's compact columns menu, in
// JSDOM) over a realistic catalog: the cmux catalog bundled with the page joined with the harness list a
// dev build's acpmux reported (fixtures/model-search-catalog.json: 17 harnesses, routers with hundreds of
// models, one model served by many harnesses), as the composer builds it (buildPickerCatalog, then
// composerPickerEntries). Each query is typed into the menu's search field; the highlighted first row is
// the expected harness and model, and Return lands that harness, model, level and Fast through the
// picker's callbacks.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import fixture from "./fixtures/model-search-catalog.json";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { ModelCatalog } from "../src/agent-session/acpmux/modelCatalogData";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "HTMLInputElement",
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
    HTMLInputElement: dom.window.HTMLInputElement,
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
  await settle();
  await teardownDom(saved, { window: dom.window, scope });
});

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const doc = () => dom.window.document;

/** acpmux's harness list as a dev build reported it (personal and internal routes removed). */
const acpmux = (fixture as unknown as { catalog: AcpmuxSnapshot["catalog"] }).catalog;

/** The picker's harness entries as the composer makes them from `catalog` (ComposerPickers). */
async function pickerEntries(catalog?: ModelCatalog) {
  const { BUNDLED_MODEL_CATALOG, buildPickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
  const picker = buildPickerCatalog({ catalog: catalog ?? BUNDLED_MODEL_CATALOG, acpmux });
  const snapshot = { catalog: acpmux, rows: [] } as unknown as AcpmuxSnapshot;
  return { picker, entries: composerPickerEntries(snapshot, picker, true) };
}

type Landed =
  | { kind: "combo"; harness: string; model: string; effort?: string; fast?: boolean }
  | { kind: "land"; model: string }
  | { kind: "harness"; harness: string }
  | { kind: "setup"; harness: string; model: string }
  | { kind: "effort"; effort: string };

type ChatState = {
  harness: string;
  model: string;
  /** The session's level list and level (the composer's Reasoning). */
  effort?: { levels: string[]; current: string };
  /** A started chat whose next message forks to another harness's held pick (forkHold.ts). */
  fork?: { targets: string[]; held: { harness: string; model: string; effort?: string; name: string } };
};

/** Renders the composer's model chip on a Claude Code chat running Opus 5.5 (or `chat`) and opens its menu. */
async function openPicker(catalog?: ModelCatalog, chat?: ChatState) {
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const { createRoot } = await import("react-dom/client");
  const { picker, entries } = await pickerEntries(catalog);
  const landed: Landed[] = [];
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={entries}
        {...(picker.searchWords ? { searchWords: picker.searchWords } : {})}
        harness={chat?.harness ?? "claude"}
        model={chat?.model ?? "claude-opus-5-5"}
        label="Model"
        efforts={[]}
        {...(chat?.effort ? { effort: chat.effort.current } : {})}
        {...(chat?.fork
          ? {
              harnessFixed: true,
              fork: { targets: new Set(chat.fork.targets), hold: () => {}, held: chat.fork.held },
            }
          : {})}
        recents={[]}
        signedOut={{}}
        onLand={(model) => landed.push({ kind: "land", model })}
        onCombo={(combo) => landed.push({ kind: "combo", ...combo })}
        onHarness={(harness) => landed.push({ kind: "harness", harness })}
        onEffort={() => {}}
        onSetUpPick={(pick) => landed.push({ kind: "setup", harness: pick.harness, model: pick.model })}
        quick={
          chat?.effort
            ? {
                effort: {
                  levels: chat.effort.levels.map((id) => ({ id, name: id })),
                  current: chat.effort.current,
                  onPick: (value: string) => landed.push({ kind: "effort", effort: value }),
                },
              }
            : {}
        }
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
  expect(doc().querySelector(".acpmux-cols"), "the compact menu opened").not.toBeNull();
  return landed;
}

async function type(text: string) {
  const input = doc().querySelector<HTMLInputElement>(".acpmux-cols input")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, text);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await settle();
}

async function pressReturn() {
  const input = doc().querySelector<HTMLInputElement>(".acpmux-cols input")!;
  await act(async () => {
    input.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  await settle();
}

/** The highlighted row: its harness (the row's family), model id and name, with the heading it is under. */
function highlighted() {
  const row = doc().querySelector<HTMLElement>(".acpmux-cols [data-flip][data-hl]");
  if (!row) return undefined;
  const [family, id] = row.getAttribute("data-flip")!.split("\u0000");
  let heading: Element | null = row.previousElementSibling;
  while (heading && !heading.classList.contains("acpmux-cols-group")) heading = heading.previousElementSibling;
  return {
    family: family!,
    id: id!,
    name: row.querySelector(".acpmux-cols-name")?.textContent ?? "",
    hint: row.getAttribute("aria-description") ?? "",
    group: heading?.textContent ?? "",
  };
}

/** The first rows the search lists, as "group: name" lines, for failure messages. */
function listed(count = 6): string[] {
  const out: string[] = [];
  let group = "";
  for (const element of doc().querySelectorAll(".acpmux-cols .acpmux-cols-group, .acpmux-cols [data-flip][role]")) {
    if (element.classList.contains("acpmux-cols-group")) group = element.textContent ?? "";
    else out.push(`${group}: ${element.querySelector(".acpmux-cols-name")?.textContent ?? ""}`);
    if (out.length >= count) break;
  }
  return out;
}

type Case = {
  query: string;
  /** The acpmux harness the pick lands on. */
  harness: RegExp;
  /** The model id the pick lands. */
  model: RegExp;
  /** The level the pick lands; `null`: none. */
  effort: string | null;
  fast?: true;
  why: string;
};

const CASES: Case[] = [
  // Reported 2026-12-06.
  {
    query: "neon xhigh",
    harness: /^antigravity$/,
    model: /^gemini-4-neon$/,
    effort: "xhigh",
    why: "the harness whose catalog lists Extra High for Gemini 4 Neon, before routers that list no levels",
  },
  { query: "xhigh neon", harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: "xhigh", why: "word order" },
  {
    query: "opus ultracode",
    harness: /^claude$/,
    model: /^claude-opus-5-5$/,
    effort: "ultracode",
    why: "Ultracode is Claude Code's mode on a model that runs Extra High",
  },
  { query: "ultracode opus", harness: /^claude$/, model: /^claude-opus-5-5$/, effort: "ultracode", why: "word order" },
  // Model, version and level in many spellings.
  { query: "opus 5.5 max", harness: /^claude$/, model: /^claude-opus-5-5$/, effort: "max", why: "version and level" },
  { query: "opus extra high", harness: /^claude$/, model: /^claude-opus-5-5$/, effort: "xhigh", why: "two-word level" },
  { query: "opus55 x-high", harness: /^claude$/, model: /^claude-opus-5-5$/, effort: "xhigh", why: "run together" },
  { query: "sonnet hi", harness: /^claude$/, model: /^claude-sonnet-5-5$/, effort: "high", why: "short level" },
  {
    query: "opus extra hi",
    harness: /^claude$/,
    model: /^claude-opus-5-5$/,
    effort: "xhigh",
    why: "a two-word level still being typed",
  },
  { query: "neon xh", harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: "xhigh", why: "short level" },
  {
    query: "opus 5.5 max fast",
    harness: /^claude$/,
    model: /^claude-opus-5-5$/,
    effort: "max",
    fast: true,
    why: "level and Fast",
  },
  {
    query: "sonnet 5.5 fast",
    harness: /^claude$/,
    model: /^claude-sonnet-5-5$/,
    effort: "medium",
    why: "Claude Code's own Sonnet 5.5 leads; the catalog lists no Fast for it, so none lands; the chat's level carries (its default, Medium)",
  },
  {
    query: "gpt 6.2 sol medium fast",
    harness: /^codex/,
    model: /^gpt-6\.2-sol$/,
    effort: "medium",
    fast: true,
    why: "Codex's model with level and Fast, before routers that serve it",
  },
  { query: "codex high", harness: /^codex/, model: /^gpt-/, effort: "high", why: "a harness word and a level" },
  // A harness or brand word picks the harness.
  { query: "gemini neon", harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: null, why: "brand and name" },
  { query: "4 neon", harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: null, why: "version and name" },
  { query: "antigravity neon", harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: null, why: "harness word" },
  {
    query: "copilot neon",
    harness: /^github-copilot$/,
    model: /gemini-4-neon$/,
    effort: null,
    why: "harness word picks that harness",
  },
  // Not "claude opus": the chat already runs Claude Code's Opus 5.5, so Return on it changes nothing.
  {
    query: "claude sonnet",
    harness: /^claude$/,
    model: /^claude-sonnet-5-5$/,
    effort: "medium",
    why: "harness and model; the chat's level carries",
  },
  // Pi serves Opus 5.5 under several ids (direct and through other routes): any of them.
  { query: "pi opus 5.5", harness: /^pi$/, model: /claude-opus-5[.-]5$/, effort: null, why: "router named by its harness" },
  // A level the model does not list: listed at its nearest level rather than an empty list.
  {
    query: "opus 4.5 max",
    harness: /^claude$/,
    model: /^claude-opus-4-5/,
    effort: "high",
    why: "Opus 4.5 lists no Max: Claude Code's Opus 4.5 at its nearest level",
  },
];

describe("model menu search over a realistic catalog", () => {
  for (const want of CASES) {
    test(`${JSON.stringify(want.query)}: ${want.why}`, async () => {
      const landed = await openPicker();
      await type(want.query);
      const first = highlighted();
      const context = `${want.query} -> highlighted ${JSON.stringify(first)}; listed ${JSON.stringify(listed())}`;
      expect(first, context).toBeDefined();
      await pressReturn();
      const pick = landed.at(-1);
      const got =
        pick?.kind === "combo"
          ? { harness: pick.harness, model: pick.model, effort: pick.effort ?? null, fast: pick.fast === true }
          : pick?.kind === "land"
            ? // `onLand` lands a model of the chat's own harness only (ModelPicker pickQuick): Claude Code.
              { harness: "claude", model: pick.model, effort: null, fast: false }
            : { harness: "", model: "", effort: null, fast: false, other: pick };
      const summary = `${context}; Return landed ${JSON.stringify(landed)}`;
      expect(got.harness, summary).toMatch(want.harness);
      expect(got.model, summary).toMatch(want.model);
      expect(got.effort, summary).toBe(want.effort);
      expect(got.fast, summary).toBe(want.fast === true);
    });
  }
});

/** The Reasoning column's checked level (`.acpmux-cols-tune` radios), with every level and its state for failure messages. */
function checkedLevel() {
  const radios = [...doc().querySelectorAll<HTMLElement>(".acpmux-cols-tune [role=radio]")];
  const label = (radio: HTMLElement) => (radio.getAttribute("aria-label") ?? radio.textContent ?? "").trim();
  return {
    checked: radios.filter((radio) => radio.getAttribute("aria-checked") === "true").map(label),
    all: radios.map((radio) => `${label(radio)}=${radio.getAttribute("aria-checked")}`),
  };
}

// Reported 2026-12-06 on a dev build: with "neon xhigh" typed, the first row was right, but the Reasoning
// column kept Medium checked and Return left the chat at Medium. The chat already ran (or held) Gemini 4
// Neon at Medium, so the held or running level hid the level the query named.
describe("a typed level over a model the chat already runs or holds", () => {
  const NEON_LEVELS = ["low", "medium", "high", "xhigh"];
  const states: [string, ChatState][] = [
    [
      "a chat that runs Antigravity's Gemini 4 Neon at Medium",
      { harness: "antigravity", model: "gemini-4-neon", effort: { levels: NEON_LEVELS, current: "medium" } },
    ],
    [
      "a Claude Code chat whose next message forks to Antigravity's Gemini 4 Neon at Medium",
      {
        harness: "claude",
        model: "claude-opus-5-5",
        effort: { levels: ["low", "medium", "high", "xhigh", "max"], current: "high" },
        fork: {
          targets: ["antigravity", "codex", "opencode", "pi", "github-copilot"],
          held: { harness: "antigravity", model: "gemini-4-neon", effort: "medium", name: "Antigravity" },
        },
      },
    ],
  ];
  for (const [label, chat] of states)
    test(`"neon xhigh" on ${label}: the Reasoning column checks Extra High and Return lands it`, async () => {
      const landed = await openPicker(undefined, chat);
      await type("neon xhigh");
      const first = highlighted();
      const levels = checkedLevel();
      const context = `highlighted ${JSON.stringify(first)}; levels ${levels.all.join(", ")}`;
      expect(first?.family, context).toBe("antigravity");
      expect(first?.id, context).toBe("gemini-4-neon");
      expect(levels.checked, context).toEqual([expect.stringMatching(/^(extra high|xhigh)$/i)]);
      await pressReturn();
      const last = landed.at(-1);
      const summary = `${context}; Return landed ${JSON.stringify(landed)}`;
      // The composer's level becomes Extra High: as one combo pick, or the running session's level.
      const effort = last?.kind === "combo" || last?.kind === "effort" ? last.effort : undefined;
      expect(effort, summary).toBe("xhigh");
      if (last?.kind === "combo") expect(last, summary).toMatchObject({ harness: "antigravity", model: "gemini-4-neon" });
    });
});

// The words that are not model names (level and mode spellings, a model's other names) come with the
// catalog the server delivers, so a new spelling reaches the menu without an app or page release.
describe("search words delivered with the catalog", () => {
  test("a level spelling, a mode spelling and a model's name the delivered catalog adds change what the menu finds", async () => {
    const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/modelCatalogData");
    const { receiveModelCatalog, modelCatalogStateForTests, resetModelCatalogForTests } = await import(
      "../src/agent-session/acpmux/modelCatalogHost"
    );
    const { searchWords: _bundled, ...bundled } = BUNDLED_MODEL_CATALOG as ModelCatalog & { searchWords?: unknown };
    const delivered = {
      ...bundled,
      delivery: undefined,
      searchWords: {
        efforts: { xhigh: ["ludicrous"] },
        modes: { ultracode: ["ucx"] },
        models: { "gemini-4-neon": ["glowstick"] },
      },
    };
    try {
      // Before: the bundled words know none of them.
      let landed = await openPicker(bundled as ModelCatalog);
      await type("neon");
      expect(highlighted()?.id, "the menu lists Gemini 4 Neon").toBe("gemini-4-neon");
      await type("neon ludicrous");
      expect(highlighted(), "an unknown word finds nothing").toBeUndefined();
      act(() => root?.unmount());
      root = undefined;

      // The host delivers the catalog (models.catalog); the page reads and keeps it.
      receiveModelCatalog({ catalog: delivered, delivery: "network" });
      const catalog = modelCatalogStateForTests().catalog;
      landed = await openPicker(catalog);
      await type("neon ludicrous");
      expect(highlighted()?.id, `listed ${JSON.stringify(listed())}`).toBe("gemini-4-neon");
      await pressReturn();
      expect(landed.at(-1)).toMatchObject({ kind: "combo", harness: "antigravity", effort: "xhigh" });
      act(() => root?.unmount());
      root = undefined;

      landed = await openPicker(catalog);
      await type("opus ucx");
      await pressReturn();
      expect(landed.at(-1)).toMatchObject({
        kind: "combo",
        harness: "claude",
        model: "claude-opus-5-5",
        effort: "ultracode",
      });
      act(() => root?.unmount());
      root = undefined;

      landed = await openPicker(catalog);
      await type("glowstick");
      expect(highlighted()?.id, `listed ${JSON.stringify(listed())}`).toBe("gemini-4-neon");
    } finally {
      resetModelCatalogForTests();
    }
  });
});
