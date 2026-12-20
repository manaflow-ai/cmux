// Leo 2026-10-22, on a claude-sr2 chat's model button and its Effort submenu: "this should just
// show the effort too right? and then the effort tells you what you're already currrently on?"
// The button read "Opus 5.5" alone and no level was checked: the chat ran the agent's default
// effort, and the profile's own model row names no default level, so it resolved to nothing. The
// real composer, catalog and menu, in JSDOM.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useState } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { MODEL_PICKER } = await importWithDom(() => import("../src/agent-session/acpmux/composerSelectors"));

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
  Object.assign(dom.window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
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
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols, .acpmux-quick-menu")) popup.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

/// A chat on Claude Code's profile `claude-sr2` (a second account's harness id the model catalog
/// does not map): acpmux lists its models by name only, as its probe reports them.
const PROFILE_MODELS = [
  { id: "default", name: "Default (Claude Code's choice)" },
  { id: "opus", name: "Opus" },
  { id: "claude-opus-5-5", name: "Opus 5.5" },
  { id: "claude-fable-5-1", name: "Fable 5.1" },
];

type Chat = {
  harness: string;
  family: string;
  effort: string;
  /** The model the session reports (`summary.model`); Opus 5.5's release id when unset. */
  model?: string;
  /** What the session's model option says it runs; `model` when unset. */
  running?: string;
  /** The profile's model rows as acpmux lists them; PROFILE_MODELS when unset. */
  rows?: { id: string; name: string; release?: string }[];
  /** The catalogued `claude` profile also reports Claude Code's `opus` as "Opus 5.5": the catalog
   *  join folds it into Opus 5.5's row, whose own level is Medium. */
  claudeOpus?: boolean;
};

async function mount(chat: Chat) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
  const acpmux = [
    ...BUNDLED_MODEL_CATALOG.harnesses.map((harness) => ({
      id: harness.id,
      name: harness.name,
      family: harness.families[0],
      models: [
        ...(chat.claudeOpus && harness.id === "claude" ? [{ id: "opus", name: "Opus 5.5" }] : []),
        ...harness.models.map((model) => ({ id: model.id, name: model.name })),
      ],
    })),
    { id: "claude-sr2", name: "claude-sr2", family: "claude-sr2", models: chat.rows ?? PROFILE_MODELS },
  ] as Snapshot["catalog"];
  const sent: string[] = [];
  function Host() {
    const [effort, setEffort] = useState(chat.effort);
    const snapshot = {
      type: "snapshot",
      protocolVersion: 1,
      rows: [],
      sessions: [],
      connection: "test",
      isWorking: false,
      queue: [],
      canLoadOlder: false,
      catalog: acpmux,
      summary: {
        sessionId: "s1",
        harness: chat.harness,
        family: chat.family,
        model: chat.model ?? "claude-opus-5-5",
        turnCount: 1,
        configOptions: [
          {
            id: "model",
            name: "Model",
            category: "model",
            currentValue: chat.running ?? chat.model ?? "claude-opus-5-5",
            options: PROFILE_MODELS.map((model) => ({ value: model.id, name: model.name })),
          },
          // acpmux's Claude Code Reasoning option: "default" leaves the model's own level.
          {
            id: "effort",
            name: "Reasoning",
            category: "thought_level",
            currentValue: effort,
            options: [
              { value: "default", name: "Default" },
              { value: "low", name: "Low" },
              { value: "medium", name: "Medium" },
              { value: "high", name: "High" },
              { value: "xhigh", name: "Extra High" },
              { value: "max", name: "Max" },
            ],
          },
        ],
      },
    } as Snapshot;
    const picker = usePickerCatalog(snapshot.catalog, { harness: chat.harness }, snapshot.sessions);
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={(_id, value) => {
          sent.push(value);
          setEffort(value);
        }}
        showPlan={false}
      />
    );
  }
  root = createRoot(host);
  const client = new QueryClient();
  await act(async () =>
    root!.render(
      <QueryClientProvider client={client}>
        <Host />
      </QueryClientProvider>,
    ),
  );
  return { sent };
}

const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const modelButton = () => host.querySelector<HTMLButtonElement>(MODEL_PICKER)!;
/// The level the row names: the effort chip after the model's (Aziz, 2026-12-15: match the iPhone
/// composer's model and effort pickers), else the model button's own detail; undefined when neither.
const level = () =>
  (
    host.querySelector('.acpmux-effort .acpmux-picker-button [data-fit-forms~="full"]') ??
    host.querySelector(".acpmux-effort .acpmux-picker-button") ??
    host.querySelector(".acpmux-model-detail")
  )?.textContent ?? undefined;
// Every chat's model chip opens the one shared columns picker (cmux#55750); its Reasoning column
// lists the shown model's levels, the running model's when the menu opens.
const menu = () => doc().querySelector<HTMLElement>(".acpmux-cols");

async function openEffort() {
  if (menu()) await act(async () => modelButton().click());
  await act(async () => modelButton().click());
  await settle();
  const tune = menu()?.querySelector<HTMLElement>(".acpmux-cols-tune");
  expect(tune).not.toBeNull();
  return tune!;
}

const levelRows = (popup: HTMLElement) => [...popup.querySelectorAll<HTMLElement>('[role="radio"]')];
const levelName = (row: HTMLElement) => row.querySelector(".acpmux-cols-name")?.textContent ?? "";
const checked = (popup: HTMLElement) =>
  levelRows(popup)
    .filter((row) => row.getAttribute("aria-checked") === "true")
    .map(levelName);
/// The level the menu names for the running model: its Reasoning column's checked level.
const shownEffort = (popup: HTMLElement) => checked(popup)[0];

// The profile's probed Opus 5.5 row names no default level; the catalog's Opus 5.5 does (Medium).
// Inline effort controls use the catalogued level when the model is resolved.
test("a profile chat on the agent's default effort names the model's own level in its effort chip", async () => {
  await mount({ harness: "claude-sr2", family: "claude-sr2", effort: "default" });
  const face = modelButton().textContent ?? "";
  expect(face).toContain("Opus 5.5");
  // The model chip names the model alone; the level is the chip after it.
  expect(face).not.toContain("Medium");
  expect(level()).toBe("Medium");
});

test("its inline effort control names that level and checks it", async () => {
  await mount({ harness: "claude-sr2", family: "claude-sr2", effort: "default" });
  const levels = await openEffort();
  expect(shownEffort(levels)).toBe("Medium");
  expect(checked(levels)).toEqual(["Medium"]);
  // The check is the menus' own glyph, not a dot or a badge.
  const medium = levels.querySelector<HTMLElement>('[role="radio"][aria-checked="true"]')!;
  expect(medium.querySelector(".acpmux-cols-check svg")).not.toBeNull();
});

test("a level the chat picked wins over the model's default", async () => {
  const { sent } = await mount({ harness: "claude-sr2", family: "claude-sr2", effort: "default" });
  const levels = await openEffort();
  const high = levelRows(levels).find((row) => levelName(row) === "High")!;
  await act(async () => high.click());
  await settle();
  expect(sent).toEqual(["high"]);
  expect(level()).toBe("High");
  const again = await openEffort();
  expect(checked(again)).toEqual(["High"]);
});

test("a catalogued Claude chat on its default effort still names Medium", async () => {
  await mount({ harness: "claude", family: "claude", effort: "default" });
  expect(level()).toBe("Medium");
  const levels = await openEffort();
  expect(checked(levels)).toEqual(["Medium"]);
});

// Codex review of #24376: an unmapped profile can run Claude Code's alias `opus`. Its row names no
// level and no catalog row has the id `opus`, so the button named no effort and nothing was
// checked. The alias is looked up as the release it runs.
test("a profile chat on the alias opus, which runs Opus 5.5, names Medium and checks it", async () => {
  await mount({
    harness: "claude-sr2",
    family: "claude-sr2",
    effort: "default",
    model: "opus",
    running: "claude-opus-5-5",
  });
  expect(level()).toBe("Medium");
  const levels = await openEffort();
  expect(shownEffort(levels)).toBe("Medium");
  expect(checked(levels)).toEqual(["Medium"]);
});

test("an alias row that names its release resolves the same way", async () => {
  await mount({
    harness: "claude-sr2",
    family: "claude-sr2",
    effort: "default",
    model: "opus",
    rows: [
      { id: "default", name: "Default (Claude Code's choice)" },
      { id: "opus", name: "Opus", release: "claude-opus-5-5" },
      { id: "claude-fable-5-1", name: "Fable 5.1" },
    ],
  });
  expect(level()).toBe("Medium");
  const levels = await openEffort();
  expect(checked(levels)).toEqual(["Medium"]);
});

test("an alias whose release is unknown still names no level, never a guess", async () => {
  await mount({ harness: "claude-sr2", family: "claude-sr2", effort: "default", model: "opus" });
  expect(level()).toBeUndefined();
});

// Codex review of #24376 at 03c55364: another profile's alias is not this chat's. The catalogued
// `claude` profile reports `opus` as Opus 5.5, so the join folds `opus` into a row whose level is
// Medium. A claude-sr2 chat on `opus` that names no release, or one the catalog does not know, runs
// a model nobody here has resolved: its button names no level and its effort control checks none.
for (const running of ["opus", "claude-opus-9-9"]) {
  test(`an alias another profile folded does not lend its level (model option ${running})`, async () => {
    await mount({
      harness: "claude-sr2",
      family: "claude-sr2",
      effort: "default",
      model: "opus",
      running,
      claudeOpus: true,
    });
    expect(level()).toBeUndefined();
    const levels = await openEffort();
    // The column lists the levels; none is checked.
    expect(levelRows(levels).length).toBeGreaterThan(0);
    expect(shownEffort(levels)).toBeUndefined();
    expect(checked(levels)).toEqual([]);
  });
}

test("with that fold in place, the chat's own resolved release still names its level", async () => {
  await mount({
    harness: "claude-sr2",
    family: "claude-sr2",
    effort: "default",
    model: "opus",
    running: "claude-opus-5-5",
    claudeOpus: true,
  });
  expect(level()).toBe("Medium");
  const levels = await openEffort();
  expect(checked(levels)).toEqual(["Medium"]);
});

test("with that fold in place, a profile chat on the release itself names its level", async () => {
  await mount({ harness: "claude-sr2", family: "claude-sr2", effort: "default", claudeOpus: true });
  expect(level()).toBe("Medium");
});
