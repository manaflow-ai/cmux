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
// The captured OpenCode menu under Copilot contains only other providers.
// Add one qualified choice to exercise a real Copilot pick beside those decoys.
const acpmux = (fixture as unknown as { catalog: AcpmuxSnapshot["catalog"] }).catalog.map((entry) => {
  if (entry.id !== "github-copilot") return entry;
  const model = { id: "github-copilot/gemini-4-neon", name: "Gemini 4 Neon" };
  return { ...entry, models: [...entry.models, model], topModels: [...(entry.topModels ?? []), model.id] };
});

/** The picker's harness entries as the composer makes them from `catalog` (ComposerPickers). */
async function pickerEntries(catalog?: ModelCatalog) {
  const { buildPickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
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
  | { kind: "effort"; effort: string }
  | { kind: "fast"; on: boolean };

type ChatState = {
  harness: string;
  model: string;
  /** The session's level list and level (the composer's Reasoning). */
  effort?: { levels: string[]; current: string };
  /** A started chat whose next message forks to another harness's held pick (forkHold.ts). */
  fork?: { targets: string[]; held: { harness: string; model: string; effort?: string; fast?: boolean; name: string } };
  /** The session's Fast switch (the running model's). */
  fast?: boolean;
  /** Harness entries in place of the realistic catalog's. */
  entries?: unknown[];
  /** Harnesses this Mac found signed out, with their login command (ModelPicker `signedOut`). */
  signedOut?: Record<string, string>;
};

/** Renders the composer's model chip on a Claude Code chat running Opus 5.5 (or `chat`) and opens its menu. */
async function openPicker(catalog?: ModelCatalog, chat?: ChatState) {
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const { createRoot } = await import("react-dom/client");
  const built = await pickerEntries(catalog);
  const picker = built.picker;
  const entries = (chat?.entries ?? built.entries) as typeof built.entries;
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
        signedOut={chat?.signedOut ?? {}}
        onLand={(model) => landed.push({ kind: "land", model })}
        onCombo={(combo) => landed.push({ kind: "combo", ...combo })}
        onHarness={(harness) => landed.push({ kind: "harness", harness })}
        onEffort={() => {}}
        onSetUpPick={(pick) => landed.push({ kind: "setup", harness: pick.harness, model: pick.model })}
        quick={{
          ...(chat?.effort
            ? {
                effort: {
                  levels: chat.effort.levels.map((id) => ({ id, name: id })),
                  current: chat.effort.current,
                  onPick: (value: string) => landed.push({ kind: "effort", effort: value }),
                },
              }
            : {}),
          ...(chat?.fast !== undefined
            ? { fast: { checked: chat.fast, onChange: (on: boolean) => landed.push({ kind: "fast", on }) } }
            : {}),
        }}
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
    model: /^github-copilot\/gemini-4-neon$/,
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
  {
    query: "pi opus 5.5",
    harness: /^pi$/,
    model: /claude-opus-5[.-]5$/,
    effort: null,
    why: "router named by its harness",
  },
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

const LEVEL_NAMES = /^(none|minimal|low|medium|high|extra high|xhigh|max|ultra|ultracode)$/i;
const radioLabel = (radio: HTMLElement) => (radio.getAttribute("aria-label") ?? radio.textContent ?? "").trim();

/** The settings column: the checked level, the checked provider, Fast, and every row's state for failure messages. */
function column() {
  const radios = [...doc().querySelectorAll<HTMLElement>(".acpmux-cols-tune [role=radio]")];
  const fastSwitch = doc().querySelector<HTMLElement>(".acpmux-cols-tune [role=switch]");
  const checked = (radio: HTMLElement) => radio.getAttribute("aria-checked") === "true";
  return {
    level: radios.filter((radio) => LEVEL_NAMES.test(radioLabel(radio)) && checked(radio)).map(radioLabel),
    provider: radios.filter((radio) => !LEVEL_NAMES.test(radioLabel(radio)) && checked(radio)).map(radioLabel),
    fast: fastSwitch ? fastSwitch.getAttribute("aria-checked") === "true" : undefined,
    all: [
      ...radios.map((radio) => `${radioLabel(radio)}=${radio.getAttribute("aria-checked")}`),
      ...(fastSwitch ? [`Fast=${fastSwitch.getAttribute("aria-checked")}`] : []),
    ],
  };
}

/** Clicks the settings column's row named `name` (a level, a provider) or its Fast switch. */
async function clickSetting(name: string | "fast") {
  const target =
    name === "fast"
      ? doc().querySelector<HTMLElement>(".acpmux-cols-tune [role=switch]")
      : [...doc().querySelectorAll<HTMLElement>(".acpmux-cols-tune [role=radio]")].find(
          (radio) => radioLabel(radio).toLowerCase() === name.toLowerCase(),
        );
  expect(target, `${name} in ${column().all.join(", ")}`).toBeDefined();
  await act(async () => target!.click());
  await settle();
}

const LEVEL = { medium: /^medium$/i, high: /^high$/i, xhigh: /^(extra high|xhigh)$/i } as const;
const FORK_TARGETS = ["antigravity", "codex", "codex-acp", "codex-app-server", "opencode", "pi", "github-copilot"];
const CLAUDE_CHAT = {
  harness: "claude",
  model: "claude-opus-5-5",
  effort: { levels: ["low", "medium", "high", "xhigh", "max"], current: "high" },
};
/** A Claude Code chat whose next message forks to the held pick (forkHold.ts). */
const forkHolding = (held: NonNullable<ChatState["fork"]>["held"]): ChatState => ({
  ...CLAUDE_CHAT,
  fork: { targets: FORK_TARGETS, held },
});
const NEON_HELD = { harness: "antigravity", model: "gemini-4-neon", name: "Antigravity" };
const SOL_HELD = { harness: "codex", model: "gpt-6.2-sol", name: "Codex" };

/** The last pick that landed a model (a combo), with what the column showed, for failure messages. */
function lastCombo(landed: Landed[]) {
  return [...landed].reverse().find((pick) => pick.kind === "combo") as Extract<Landed, { kind: "combo" }> | undefined;
}

/** An OpenCode chat on GLM 5.3 whose menu has DeepSeek V4 Pro from two providers, each with levels. */
const deepseekChat = (): ChatState => {
  const levels = ["low", "medium", "high"];
  return {
    harness: "opencode",
    model: "zai/glm-5.3",
    entries: [
      {
        id: "opencode",
        name: "OpenCode",
        models: [
          { id: "zai/glm-5.3", name: "GLM 5.3", efforts: levels },
          { id: "opencode/deepseek-v4-pro", name: "DeepSeek V4 Pro", efforts: levels },
          { id: "openrouter/deepseek/deepseek-v4-pro", name: "DeepSeek V4 Pro", efforts: levels },
        ],
      },
    ],
  };
};
const SOL_RUNNING = (fastOn: boolean): ChatState => ({
  harness: "codex",
  model: "gpt-6.2-sol",
  effort: { levels: ["low", "medium", "high", "xhigh"], current: "medium" },
  fast: fastOn,
});

async function pressKey(key: string) {
  const input = doc().querySelector<HTMLInputElement>(".acpmux-cols input")!;
  await act(async () => {
    input.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
  });
  await settle();
}
/** A Codex chat on `running` whose menu lists GPT-6.1 Terra and GPT-6.2 Sol, each with levels and Fast. */
const codexTwo = (running: string, fastOn: boolean): ChatState => ({
  harness: "codex",
  model: running,
  effort: { levels: ["low", "medium", "high", "xhigh"], current: "medium" },
  fast: fastOn,
  entries: [
    {
      id: "codex",
      name: "Codex",
      models: [
        { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", efforts: ["low", "medium", "high", "xhigh"], fast: true },
        { id: "gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: ["low", "medium", "high", "xhigh"], fast: true },
      ],
    },
  ],
});
const clickRow = async () => {
  const row = doc().querySelector<HTMLElement>(".acpmux-cols [data-flip][data-hl]");
  await act(async () => row!.click());
  await settle();
};

// Reported 2026-12-06 on a dev build: with "neon xhigh" typed, the first row was right, but the Reasoning
// column kept Medium checked and Return left the chat at Medium: the chat held a fork pick of Gemini 4 Neon at
// Medium, and the held level hid the level the query named. Each case asserts the settings column and what lands.
describe("a typed level or Fast over a model the chat runs or holds", () => {
  type Want = { level?: RegExp; fast?: boolean; harness: RegExp; model: RegExp; effort?: string; landsFast?: boolean };
  const cases: { label: string; chat: ChatState; query: string; want: Want }[] = [
    {
      label: "a fork pick held at Medium, then a typed level",
      chat: forkHolding({ ...NEON_HELD, effort: "medium" }),
      query: "neon xhigh",
      want: { level: LEVEL.xhigh, harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: "xhigh" },
    },
    {
      label: "a fork pick held with no level, then a typed level",
      chat: forkHolding(NEON_HELD),
      query: "neon xhigh",
      want: { level: LEVEL.xhigh, harness: /^antigravity$/, model: /^gemini-4-neon$/, effort: "xhigh" },
    },
    {
      label: "a fork pick held at Medium without Fast, then a typed Fast",
      chat: forkHolding({ ...SOL_HELD, effort: "medium" }),
      query: "gpt 6.2 sol fast",
      want: {
        level: LEVEL.medium,
        fast: true,
        harness: /^codex/,
        model: /^gpt-6\.2-sol$/,
        effort: "medium",
        landsFast: true,
      },
    },
    {
      label: "a fork pick held at Medium with Fast, then a typed level (Fast stays)",
      chat: forkHolding({ ...SOL_HELD, effort: "medium", fast: true }),
      query: "gpt 6.2 sol high",
      want: {
        level: LEVEL.high,
        fast: true,
        harness: /^codex/,
        model: /^gpt-6\.2-sol$/,
        effort: "high",
        landsFast: true,
      },
    },
  ];
  for (const { label, chat, query, want } of cases)
    test(`${label}: "${query}" shows and Return lands it`, async () => {
      const landed = await openPicker(undefined, chat);
      await type(query);
      const first = highlighted();
      const shown = column();
      const context = `highlighted ${JSON.stringify(first)}; column ${shown.all.join(", ")}`;
      expect(first?.family, context).toMatch(want.harness);
      expect(first?.id, context).toMatch(want.model);
      if (want.level) expect(shown.level, context).toEqual([expect.stringMatching(want.level)]);
      if (want.fast !== undefined) expect(shown.fast, context).toBe(want.fast);
      await pressReturn();
      const combo = lastCombo(landed);
      const summary = `${context}; Return landed ${JSON.stringify(landed)}`;
      expect(combo?.harness, summary).toMatch(want.harness);
      expect(combo?.model, summary).toMatch(want.model);
      expect(combo?.effort, summary).toBe(want.effort);
      expect(combo?.fast === true, summary).toBe(want.landsFast === true);
    });

  // Passes on the code before the fix too: with no pick held, the running row never hid the typed level.
  // Kept as the guard for the running path; the Fast switch case below is the running case that failed.
  test('a chat that runs Gemini 4 Neon at Medium: "neon xhigh" shows and Return lands Extra High', async () => {
    const landed = await openPicker(undefined, {
      harness: "antigravity",
      model: "gemini-4-neon",
      effort: { levels: ["low", "medium", "high", "xhigh"], current: "medium" },
    });
    await type("neon xhigh");
    const shown = column();
    expect(shown.level, shown.all.join(", ")).toEqual([expect.stringMatching(LEVEL.xhigh)]);
    await pressReturn();
    const last = landed.at(-1);
    const effort = last?.kind === "combo" || last?.kind === "effort" ? last.effort : undefined;
    expect(effort, JSON.stringify(landed)).toBe("xhigh");
  });

  test("a level picked by hand under the query beats the typed one, also after a space is typed", async () => {
    const landed = await openPicker(undefined, forkHolding({ ...NEON_HELD, effort: "medium" }));
    await type("neon xhigh");
    await clickSetting("medium");
    // Medium is what the fork pick holds already: nothing lands.
    expect(landed, JSON.stringify(landed)).toEqual([]);
    await type("neon xhigh ");
    const shown = column();
    expect(shown.level, shown.all.join(", ")).toEqual([expect.stringMatching(LEVEL.medium)]);
    const before = landed.length;
    await pressReturn();
    // Return lands nothing new: Medium already landed.
    expect(
      landed.slice(before).filter((pick) => pick.kind === "combo"),
      JSON.stringify(landed),
    ).toEqual([]);
  });

  // Guards (pass on 0f3d7d6ba45a too, fail on e4ff738c006e): the Fast switch and a provider pick already
  // used the typed level there.
  test("the Fast switch keeps the typed level on a held pick", async () => {
    const landed = await openPicker(undefined, forkHolding({ ...SOL_HELD, effort: "medium" }));
    await type("gpt 6.2 sol high");
    await clickSetting("fast");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.fast, context).toBe(true);
    expect(lastCombo(landed), context).toMatchObject({ model: "gpt-6.2-sol", effort: "high", fast: true });
  });

  test("the Fast switch keeps the typed level on the running model", async () => {
    const landed = await openPicker(undefined, {
      harness: "codex",
      model: "gpt-6.2-sol",
      effort: { levels: ["low", "medium", "high", "xhigh"], current: "medium" },
      fast: false,
    });
    await type("gpt 6.2 sol high");
    expect(column().level, column().all.join(", ")).toEqual([expect.stringMatching(LEVEL.high)]);
    await clickSetting("fast");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.fast, context).toBe(true);
    // The session's level and Fast change: High and Fast on.
    expect(landed, context).toContainEqual({ kind: "effort", effort: "high" });
    expect(landed, context).toContainEqual({ kind: "fast", on: true });
  });

  test("a provider picked in the column keeps the typed level", async () => {
    const landed = await openPicker(undefined, deepseekChat());
    await type("deepseek v4 pro high");
    expect(column().level, column().all.join(", ")).toEqual([expect.stringMatching(LEVEL.high)]);
    await clickSetting("OpenRouter");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.provider, context).toEqual(["OpenRouter"]);
    expect(lastCombo(landed), context).toMatchObject({
      harness: "opencode",
      model: "openrouter/deepseek/deepseek-v4-pro",
      effort: "high",
    });
  });

  // Guard (passes on b8750555423f, fails on 0f3d7d6ba45a).
  test("Return after a provider pick and a new typed level lands that provider at the new level", async () => {
    const landed = await openPicker(undefined, deepseekChat());
    await type("deepseek v4 pro high");
    await clickSetting("OpenRouter");
    await type("deepseek v4 pro medium");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.medium)]);
    expect(shown.provider, context).toEqual(["OpenRouter"]);
    const before = landed.length;
    await pressReturn();
    expect(landed.slice(before), context).toEqual([
      expect.objectContaining({ kind: "combo", model: "openrouter/deepseek/deepseek-v4-pro", effort: "medium" }),
    ]);
  });

  test("a level picked by hand on the running model stays after a space, and Return lands nothing more", async () => {
    const landed = await openPicker(undefined, SOL_RUNNING(false));
    await type("gpt 6.2 sol high");
    await clickSetting("low");
    expect(landed, JSON.stringify(landed)).toContainEqual({ kind: "effort", effort: "low" });
    await type("gpt 6.2 sol high ");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(/^low$/i)]);
    const before = landed.length;
    await pressReturn();
    expect(landed.slice(before), context).toEqual([]);
  });

  test("a level picked by hand on the running model keeps the typed Fast", async () => {
    const landed = await openPicker(undefined, SOL_RUNNING(false));
    await type("gpt 6.2 sol high fast");
    expect(column().fast, column().all.join(", ")).toBe(true);
    await clickSetting("low");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(/^low$/i)]);
    expect(shown.fast, context).toBe(true);
    expect(landed, context).toContainEqual({ kind: "effort", effort: "low" });
    expect(landed, context).toContainEqual({ kind: "fast", on: true });
  });

  // Return right after a click in the settings column only closes the menu; a click on the row lands it.
  test("the Fast switch turns a typed Fast off on a shown model, and its row lands without Fast", async () => {
    const landed = await openPicker(undefined, CLAUDE_CHAT);
    await type("gpt 6.2 sol fast");
    expect(column().fast, column().all.join(", ")).toBe(true);
    await clickSetting("fast");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.fast, context).toBe(false);
    expect(landed, context).toEqual([]);
    const row = doc().querySelector<HTMLElement>(".acpmux-cols [data-flip][data-hl]");
    expect(row?.getAttribute("data-flip")?.endsWith("\u0000gpt-6.2-sol"), context).toBe(true);
    await act(async () => row!.click());
    await settle();
    const combo = lastCombo(landed);
    expect(combo?.model, context).toBe("gpt-6.2-sol");
    expect(combo?.fast === true, `${context}; the row landed ${JSON.stringify(landed)}`).toBe(false);
  });

  // Third review (b8750555423f..32c7cb56e955), findings 1-5: what the column shows is what lands.
  test("a Fast switched off, then a query that names fast again: Fast shows and lands", async () => {
    const landed = await openPicker(undefined, CLAUDE_CHAT);
    await type("gpt 6.2 sol fast");
    await clickSetting("fast");
    await type("gpt 6.2 sol fast high");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.fast, context).toBe(true);
    await pressReturn();
    expect(lastCombo(landed), context).toMatchObject({ model: "gpt-6.2-sol", effort: "high", fast: true });
  });

  test("Return after a Fast switch-off on another model of the chat's harness turns the chat's Fast off", async () => {
    const landed = await openPicker(undefined, codexTwo("gpt-6.1-terra", true));
    await type("gpt 6.2 sol");
    expect(column().fast, column().all.join(", ")).toBe(true);
    await clickSetting("fast");
    await type("gpt 6.2 sol ");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.fast, context).toBe(false);
    await pressReturn();
    const combo = lastCombo(landed);
    expect(combo?.model, context).toBe("gpt-6.2-sol");
    expect(combo?.fast === true, context).toBe(false);
    expect(landed, context).toContainEqual({ kind: "fast", on: false });
  });

  test("Return on the running row after a hand pick on another row lands the running row as shown", async () => {
    const landed = await openPicker(undefined, codexTwo("gpt-6.2-sol", false));
    await type("gpt high");
    expect(highlighted()?.id).toBe("gpt-6.2-sol");
    await pressKey("ArrowDown");
    expect(highlighted()?.id).toBe("gpt-6.1-terra");
    await clickSetting("low");
    expect(lastCombo(landed), JSON.stringify(landed)).toMatchObject({ model: "gpt-6.1-terra", effort: "low" });
    await type("gpt high ");
    const shown = column();
    const context = `highlighted ${JSON.stringify(highlighted())}; column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(highlighted()?.id, context).toBe("gpt-6.2-sol");
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    await pressReturn();
    expect(lastCombo(landed), context).toMatchObject({ model: "gpt-6.2-sol", effort: "high" });
  });

  test("Return on the running row with a fork pick held, after a hand-picked level, lands that level and drops the hold", async () => {
    const landed = await openPicker(undefined, forkHolding({ ...NEON_HELD, effort: "medium" }));
    await type("opus 5.5 low");
    await clickSetting("medium");
    expect(landed, JSON.stringify(landed)).toContainEqual({ kind: "effort", effort: "medium" });
    await type("opus 5.5 low ");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.medium)]);
    const before = landed.length;
    await pressReturn();
    expect(landed.slice(before), context).toEqual([
      expect.objectContaining({ kind: "combo", harness: "claude", model: "claude-opus-5-5", effort: "medium" }),
    ]);
  });

  test("the Fast switch on the running row after a pick here shows and lands the typed level", async () => {
    const landed = await openPicker(undefined, SOL_RUNNING(false));
    await type("gpt 6.2 sol low");
    await clickRow();
    expect(lastCombo(landed), JSON.stringify(landed)).toMatchObject({ model: "gpt-6.2-sol", effort: "low" });
    await type("gpt 6.2 sol high");
    await clickSetting("fast");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.fast, context).toBe(true);
    expect(landed, context).toContainEqual({ kind: "effort", effort: "high" });
    expect(landed, context).toContainEqual({ kind: "fast", on: true });
  });

  test("a held pick with no level and a typed Fast lands Fast without a carried level", async () => {
    const landed = await openPicker(undefined, forkHolding(SOL_HELD));
    await type("gpt 6.2 sol fast");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.fast, context).toBe(true);
    expect(shown.level, context).toEqual([]);
    await pressReturn();
    const combo = lastCombo(landed);
    expect(combo, context).toMatchObject({ model: "gpt-6.2-sol", fast: true });
    expect(combo?.effort, context).toBeUndefined();
  });

  test("the Fast switch after a pick here at the typed level does not land that level again", async () => {
    const landed = await openPicker(undefined, SOL_RUNNING(false));
    await type("gpt 6.2 sol high");
    await clickRow();
    const before = landed.length;
    await clickSetting("fast");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.fast, context).toBe(true);
    expect(landed.slice(before), context).toEqual([{ kind: "fast", on: true }]);
  });
});

describe("one value for what the settings column shows and lands", () => {
  test("Return on the running row with another pick here lands the hand-picked session level, not the typed one", async () => {
    const landed = await openPicker(undefined, codexTwo("gpt-6.2-sol", false));
    await type("gpt 6.1 terra");
    await clickRow();
    expect(lastCombo(landed), JSON.stringify(landed)).toMatchObject({ model: "gpt-6.1-terra" });
    await type("gpt 6.2 sol high");
    expect(highlighted()?.id).toBe("gpt-6.2-sol");
    await clickSetting("medium");
    await type("gpt 6.2 sol high ");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.medium)]);
    const before = landed.length;
    await pressReturn();
    const after = landed.slice(before);
    expect(
      after.some((pick) => "effort" in pick && pick.effort === "high"),
      context,
    ).toBe(false);
    expect(
      after.some((pick) => "model" in pick && pick.model === "gpt-6.2-sol"),
      context,
    ).toBe(true);
  });

  test("a provider pick, then the running provider again, lands the running provider", async () => {
    const chat = { ...deepseekChat(), model: "opencode/deepseek-v4-pro" };
    const landed = await openPicker(undefined, {
      ...chat,
      effort: { levels: ["low", "medium", "high"], current: "medium" },
    });
    await type("deepseek v4 pro");
    await clickSetting("OpenRouter");
    expect(lastCombo(landed), JSON.stringify(landed)).toMatchObject({ model: "openrouter/deepseek/deepseek-v4-pro" });
    const before = landed.length;
    await clickSetting("OpenCode");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.provider, context).toEqual(["OpenCode"]);
    expect(landed.slice(before).at(-1), context).toMatchObject({ model: "opencode/deepseek-v4-pro" });
  });

  test("the Fast switch off on a shown model keeps the typed level checked, and Return lands it", async () => {
    const landed = await openPicker(undefined, CLAUDE_CHAT);
    await type("gpt 6.2 sol high fast");
    await clickSetting("fast");
    await type("gpt 6.2 sol high fast ");
    const shown = column();
    const context = `column ${shown.all.join(", ")}; landed ${JSON.stringify(landed)}`;
    expect(shown.level, context).toEqual([expect.stringMatching(LEVEL.high)]);
    expect(shown.fast, context).toBe(false);
    await pressReturn();
    const combo = lastCombo(landed);
    expect(combo, context).toMatchObject({ model: "gpt-6.2-sol", effort: "high" });
    expect(combo?.fast === true, context).toBe(false);
  });
});

// The words that are not model names (level and mode spellings, a model's other names) come with the
// catalog the server delivers, so a new spelling reaches the menu without an app or page release.
// Reported 2026-12-06 on a dev build's New Tab: before Antigravity's model probe ended it listed only
// "default", the only Neon in the Antigravity tab was Gemini CLI's, and "neon xhigh" then Return started a
// Gemini CLI chat that failed at once: Gemini CLI was signed out, but acpmux read its sign-in as unknown. A row
// whose harness a pick must sign in or set up first ranks after every ready harness's row that holds the same
// words, and a pick of it opens that sign-in, never a chat start; legacy Gemini CLI beside a working Antigravity
// ranks so too while its sign-in is unknown.
describe("a harness that is signed out or needs setup in search", () => {
  const neonTab = (opencode: boolean): ChatState => ({
    harness: "claude",
    model: "claude-opus-5-5",
    signedOut: { gemini: "gemini" },
    entries: [
      {
        id: "claude",
        name: "Claude Code",
        models: [{ id: "claude-opus-5-5", name: "Claude Opus 5.5", efforts: ["low", "medium", "high", "xhigh"] }],
      },
      {
        id: "antigravity",
        name: "Antigravity",
        family: "antigravity",
        models: [{ id: "default", name: "default (agent's choice)" }],
      },
      { id: "gemini", name: "Gemini CLI", family: "gemini", models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }] },
      ...(opencode
        ? [
            {
              id: "opencode",
              name: "OpenCode",
              family: "opencode",
              models: [{ id: "google/gemini-4-neon", name: "Gemini 4 Neon" }],
            },
          ]
        : []),
    ],
  });

  test("a ready harness's Neon leads a signed-out Gemini CLI's, and Return lands it", async () => {
    const landed = await openPicker(undefined, neonTab(true));
    await type("neon xhigh");
    expect(highlighted(), listed().join("\n")).toMatchObject({ family: "opencode", id: "google/gemini-4-neon" });
    await pressReturn();
    // A chat start on OpenCode's Neon (the level the query named, as a harness that lists no levels lands it).
    expect(
      landed.map((pick) =>
        pick.kind === "combo" ? { kind: pick.kind, harness: pick.harness, model: pick.model } : pick,
      ),
    ).toEqual([{ kind: "combo", harness: "opencode", model: "google/gemini-4-neon" }]);
  });

  test("with its sign-in still unknown, legacy Gemini CLI's Neon comes after a ready harness's while Antigravity works", async () => {
    // The dev build's state: acpmux could not tell whether Gemini CLI is signed in, and its probe had not failed yet.
    const { signedOut: _known, ...chat } = neonTab(true);
    const landed = await openPicker(undefined, chat);
    await type("neon xhigh");
    expect(highlighted(), listed().join("\n")).toMatchObject({ family: "opencode", id: "google/gemini-4-neon" });
    await pressReturn();
    expect(
      landed.map((pick) =>
        pick.kind === "combo" ? { kind: pick.kind, harness: pick.harness, model: pick.model } : pick,
      ),
    ).toEqual([{ kind: "combo", harness: "opencode", model: "google/gemini-4-neon" }]);
  });

  test("a chat that runs on Gemini CLI keeps its own Neon first", async () => {
    const { signedOut: _known, entries, ...chat } = neonTab(true);
    const gemini = {
      id: "gemini",
      name: "Gemini CLI",
      family: "gemini",
      models: [
        { id: "gemini-4-carbon", name: "Gemini 4 Carbon" },
        { id: "gemini-4-neon", name: "Gemini 4 Neon" },
      ],
    };
    const landed = await openPicker(undefined, {
      ...chat,
      harness: "gemini",
      model: "gemini-4-carbon",
      entries: (entries as { id: string }[]).map((entry) => (entry.id === "gemini" ? gemini : entry)),
    });
    await type("neon xhigh");
    expect(highlighted(), listed().join("\n")).toMatchObject({ family: "gemini", id: "gemini-4-neon" });
    await pressReturn();
    expect(
      landed.some((pick) => "harness" in pick && pick.harness === "opencode"),
      JSON.stringify(landed),
    ).toBe(false);
  });

  test("when only a signed-out harness lists the model, Return opens its sign-in, not a chat start", async () => {
    const landed = await openPicker(undefined, neonTab(false));
    await type("neon xhigh");
    expect(highlighted(), listed().join("\n")).toMatchObject({ family: "gemini", id: "gemini-4-neon" });
    await pressReturn();
    expect(landed).toEqual([{ kind: "setup", harness: "gemini", model: "gemini-4-neon" }]);
  });
});

describe("search words delivered with the catalog", () => {
  test("a level spelling, a mode spelling and a model's name the delivered catalog adds change what the menu finds", async () => {
    const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
    const { receiveModelCatalog, modelCatalogStateForTests, resetModelCatalogForTests } =
      await import("../src/agent-session/acpmux/modelCatalogHost");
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

describe("space-separated x high and mode fit on harnesses without efforts", () => {
  test("neon x high matches Antigravity Neon at Extra High", async () => {
    const landed = await openPicker();
    await type("neon x high");
    expect(highlighted(), listed().join("\n")).toMatchObject({ family: "antigravity", id: "gemini-4-neon" });
    await pressReturn();
    expect(landed.at(-1)).toMatchObject({
      kind: "combo",
      harness: "antigravity",
      model: "gemini-4-neon",
      effort: "xhigh",
    });
  });

  test("opus ultracode ranks Claude Code ahead of routers with no efforts and lands ultracode even when Claude efforts are unlisted", async () => {
    const landed = await openPicker(undefined, {
      harness: "opencode",
      model: "anthropic/claude-opus-5-5",
      entries: [
        {
          id: "opencode",
          name: "OpenCode",
          family: "opencode",
          models: [{ id: "anthropic/claude-opus-5-5", name: "Claude Opus 5.5" }],
        },
        {
          id: "claude",
          name: "Claude Code",
          kind: "claude-stdio",
          models: [{ id: "claude-opus-5-5", name: "Claude Opus 5.5" }],
        },
      ],
    });
    await type("opus ultracode");
    expect(highlighted(), listed().join("\n")).toMatchObject({ family: "claude", id: "claude-opus-5-5" });
    await pressReturn();
    expect(landed.at(-1)).toMatchObject({
      kind: "combo",
      harness: "claude",
      model: "claude-opus-5-5",
      effort: "ultracode",
    });
  });
});
