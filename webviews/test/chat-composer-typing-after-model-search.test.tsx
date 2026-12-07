// CMUX-2092 (Lawrence 2026-12-04), in a chat: "i type stuff in input and it's not laggy, but then i
// open the model picker, and type stuff in model picker (typing like "opus" in there is super laggy),
// and then i focus back to the main typing text area content, and typing becomes very laggy".
//
// The whole acpmux chat pane (AcpmuxApp, JSDOM) on its in-page mock daemon, with a large model catalog:
// Claude Code and Codex, Codex with a few hundred OpenRouter-style models more. The person opens the
// chat composer's model chip, types "opus" in its search, closes it, goes back to the prompt and types.
// Each key renders the composer, its chips and the model picker again. Those renders must build no
// model search index and no harness's sections: before the fix, once the picker had opened, every key
// rebuilt both for the whole catalog (about 45 ms a key in the app).
//
// The index builds are counted on the real ModelSearchIndex class (one count per `new`), so the count
// reads the same on every version of the picker; the acpmuxPerf counters (perf.ts) name the rest.
import { afterAll, afterEach, beforeAll, expect, mock, setDefaultTimeout, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

setDefaultTimeout(60_000);

/// OpenRouter-style models Codex lists beside its own (a local or routed provider).
const EXTRA_MODELS = 400;
/// Keys typed in the prompt after the model search.
const PROMPT = "fix the retry path";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;

// Every `new ModelSearchIndex` the picker makes, on any version of it. mock.module replaces the
// module for every later file in this process and mock.restore() does not undo it: afterAll hands
// the real exports back.
const SEARCH = "../src/agent-session/acpmux/modelSearch";
const realSearch = { ...(await importWithDom(() => import(SEARCH))) } as Record<string, unknown>;
const { COMPOSER_EDITOR } = await importWithDom(() => import("../src/agent-session/acpmux/composerSelectors"));
let indexBuilds = 0;
class CountedModelSearchIndex extends (realSearch.ModelSearchIndex as new (...args: unknown[]) => object) {
  constructor(...args: unknown[]) {
    super(...args);
    indexBuilds += 1;
  }
}
await mock.module(SEARCH, () => ({ ...realSearch, ModelSearchIndex: CountedModelSearchIndex }));

beforeAll(async () => {
  // A quiet console: jsdom has no canvas, and the pane's glass asks for one.
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
    virtualConsole: new VirtualConsole(),
  });
  const { claudeModels, codexModels } = await import("../src/agent-session/acpmux/mockFixture");
  const routed = Array.from({ length: EXTRA_MODELS }, (_, index) => ({
    id: `openrouter/vendor-${index % 12}/model-${index}`,
    name: `Vendor ${index % 12}: Model ${index}`,
  }));
  // The mock daemon's own ids, so its health answers both signed in.
  const harnesses = [
    { id: "claude", name: "Claude Code", models: claudeModels },
    { id: "codex", name: "Codex", models: [...codexModels, ...routed] },
  ];
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    location: dom.window.location,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
    cmuxAcpmuxMockHarnesses: harnesses,
  };
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key))
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  Object.assign(dom.window, { matchMedia: replacements.matchMedia, cmuxAcpmuxMockHarnesses: harnesses });
  // jsdom's Range has no rects; the prompt's editor measures one when it scrolls the caret into view.
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const range = dom.window.Range.prototype as unknown as Record<string, unknown>;
  if (typeof range.getClientRects !== "function")
    Object.assign(range, { getClientRects: () => Object.assign([box()], { item: () => box() }) });
  if (typeof range.getBoundingClientRect !== "function") Object.assign(range, { getBoundingClientRect: box });
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
});

afterAll(async () => {
  await mock.module(SEARCH, () => realSearch);
  // The pane marked the page as the mock daemon's (App.tsx): later files see a plain page again.
  (await import("../src/agent-session/acpmux/newtab/chatStore")).markMockPage(false);
  await settleReact();
  dom.window.close();
  for (const [key, entry] of saved) {
    if (entry.had) scope[key] = entry.value;
    else delete scope[key];
  }
});

/// One turn of the page's event loop: what is due now runs, and React renders it.
const tick = () =>
  act(async () => {
    await new Promise((done) => setTimeout(done, 0));
  });
const pause = (ms: number) =>
  act(async () => {
    await new Promise((done) => setTimeout(done, ms));
  });
async function until(check: () => boolean, what: string, within = 15_000) {
  const deadline = Date.now() + within;
  while (!check() && Date.now() < deadline) await tick();
  expect(check(), what).toBe(true);
}

const doc = () => dom.window.document;
type Field = HTMLElement & { acpmuxMarkdownField?: { type(markdown: string): boolean; focus(): void } };
/// The chat composer's prompt editor.
const prompt = () => host.querySelector<Field>(".acpmux-composer-prompt")?.acpmuxMarkdownField;
/// The prompt's editable element, where its keys land.
const editor = () => host.querySelector<HTMLElement>(COMPOSER_EDITOR);
/// The chat composer's model chip.
const chip = () => host.querySelector<HTMLButtonElement>('.acpmux-composer [data-menu="Model"]');
/// The open model menu: the columns, the list menu of a chat with no rail, or the full picker.
const menu = () => doc().querySelector<HTMLElement>(".acpmux-cols, .acpmux-quick-menu, .acpmux-mp");
const menuSearch = () =>
  menu()?.querySelector<HTMLInputElement>(
    ".acpmux-cols-search input, .acpmux-quick-search input, .acpmux-mp-search input",
  ) ?? null;

async function searchModels(text: string) {
  await act(async () => {
    const input = menuSearch()!;
    Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!.call(input, text);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await tick();
}

async function escapeMenu() {
  await act(async () => {
    menuSearch()!.dispatchEvent(
      new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
    );
  });
  await tick();
}

test("typing in the chat composer after a model search rebuilds no model index or sections", async () => {
  const { acpmuxPerf } = await import("../src/agent-session/acpmux/perf");
  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string }) =>
            Promise.resolve({
              ok: true,
              value:
                message.method === "ready" ? { protocolVersion: 1, transport: "mock", machineName: "Mac" } : undefined,
            }),
        },
      },
    },
  });
  root = createRoot(host);
  await act(async () => root!.render(<AcpmuxApp />));
  await until(() => prompt() !== undefined, "the chat composer's prompt is ready");
  await until(() => chip() !== null, "the chat composer's model chip shows");

  acpmuxPerf.enabled = true;
  try {
    // Open the chat composer's model chip and search for "opus", one key at a time.
    indexBuilds = 0;
    await act(async () => chip()!.click());
    await until(() => menuSearch() !== null, "the model menu opens with its search field");
    // The large catalog reached the chat's picker.
    await searchModels("Model 377");
    expect(menu()!.textContent, "a routed Codex model is in the chat's picker").toContain("Model 377");
    for (const text of ["o", "op", "opu", "opus"]) await searchModels(text);
    expect(menu()!.textContent).toContain("Opus 5.5");
    // The open picker searched with an index of the catalog: the count below sees the picker's builds.
    expect(indexBuilds, "model search indexes built for the open picker").toBeGreaterThan(0);
    // Escape clears the search, then closes the menu.
    await escapeMenu();
    if (menu()) await escapeMenu();
    await until(() => menu() === null, "the model menu closed");

    // Back in the prompt: every key renders the composer and its model chip again.
    await act(async () => prompt()!.focus());
    await tick();
    acpmuxPerf.resetRenders();
    indexBuilds = 0;
    // Each key as the person types it: its keydown in the editor (the composer's typing path, whose
    // draft writes and typing presence wait), then the edit. A pause after each word lets those
    // writes run, as they do between words (Composer.tsx TYPED_FLUSH_MS). The composer draws its chips
    // again when what it shows from the text changes (an empty prompt gets text, or loses it), so the
    // prompt is typed, deleted and typed again.
    const typeKey = async (key: string, text: string) => {
      await act(async () => {
        editor()!.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
        void prompt()!.type(text);
      });
      await tick();
    };
    for (const round of [1, 2]) {
      for (let length = 1; length <= PROMPT.length; length += 1) {
        const key = PROMPT[length - 1]!;
        await typeKey(key, PROMPT.slice(0, length));
        if (key === " " || length === PROMPT.length) await pause(200);
      }
      if (round === 1) {
        for (let length = PROMPT.length - 1; length >= 0; length -= 1)
          await typeKey("Backspace", PROMPT.slice(0, length));
        await pause(200);
      }
    }
    const renders = (name: string) => acpmuxPerf.renders.get(name) ?? 0;
    expect(renders("composer:model"), "the model chip rendered as the prompt was typed").toBeGreaterThanOrEqual(2);
    expect(indexBuilds, "model search indexes built while typing in the chat composer").toBe(0);
    expect(renders("modelPicker:index"), "picker index builds while typing in the chat composer").toBe(0);
    expect(renders("modelPicker:quickIndex"), "menu index builds while typing in the chat composer").toBe(0);
    expect(renders("modelPicker:quickSearch"), "menu searches while typing in the chat composer").toBe(0);
    expect(renders("modelPicker:sections"), "section builds while typing in the chat composer").toBe(0);
  } finally {
    acpmuxPerf.enabled = false;
    acpmuxPerf.resetRenders();
  }
});
