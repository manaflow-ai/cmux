// l10n-allow-file: test fixtures.
// A New Tab's model button (no chat yet; ComposerChips `startsChat`): a typed level, Fast or mode shows
// in the settings column what Return holds for the chat it starts, and the menu shows it again when
// reopened. Reported from a dev build on 2026-12-06: "opus ultracode" over a held GPT-6.2 Sol showed
// Ultracode checked on Opus 5.5, but the chat started at Medium and the reopened menu checked no
// level; over a held Opus 5.5 it showed no Ultracode row and checked nothing, yet Return sent
// Ultracode. The start dropped a held Ultracode (no level the model lists); it now sends it where
// Claude Code's session offers its switch (heldOptions.ts), and the menu shows it held. Lawrence, on a
// fix that offered Extra High in its place: "did you just remove opus ultracode?? we need it".
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
const added: string[] = [];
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
    Node: dom.window.Node,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  // The DOM constructors the menus and App's registered elements read at import time.
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  // A hold made outside a composer (the send's own tests) goes with the test.
  (await import("../src/agent-session/acpmux/forkHold")).clearHeldFork("s1");
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols, .acpmux-quick-menu")) popup.remove();
  delete (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const key of added) delete scope[key];
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
type Call = [string, ...unknown[]];

async function bundled(): Promise<Snapshot["catalog"]> {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  return BUNDLED_MODEL_CATALOG.harnesses
    .filter((harness) => harness.id === "claude" || harness.id === "codex")
    .map((harness) => ({
      id: harness.id,
      name: harness.name,
      family: harness.families[0],
      ...(harness.id === "claude" ? { kind: "claude-stdio" } : {}),
      models: harness.models.map((model) => ({ id: model.id, name: model.name })),
    })) as Snapshot["catalog"];
}

/// A New Tab composer: no session; the chips start the chat on `harness`/`model`. Picks are held as the
/// switch holds them (harnessSwitch.ts projection): an option the reported list names takes the held value.
/// `chat`: a started chat (session `s1`) instead, whose harness switch opens session `s2` reporting `opened`.
async function mountNewTab(
  harness: string,
  model: string,
  reported: object[],
  heldStart: Record<string, string> = {},
  chat?: { opened: object[] },
) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { OnNewTab } = await import("../src/agent-session/acpmux/newTabComposer");
  const { heldOptionPick } = await import("../src/agent-session/acpmux/heldOptions");
  const React = await import("react");
  const catalog = await bundled();
  const calls: Call[] = [];
  let state = {
    harness,
    model,
    held: { ...heldStart } as Record<string, string>,
    started: !chat && Object.keys(heldStart).length > 0,
    session: chat ? "s1" : "",
    reported,
  };
  let bump: () => void = () => undefined;
  function Host() {
    const [, setTick] = React.useState(0);
    bump = () => setTick((n) => n + 1);
    const options = (state.reported as { id: string; currentValue?: string; options?: { value: string }[] }[]).map(
      (option) => {
        const entry = Object.entries(state.held).find(
          ([id, value]) =>
            heldOptionPick(id, value, [option as never], { anyEffortLevel: true })?.configId === option.id,
        );
        const pick = entry
          ? heldOptionPick(entry[0], entry[1], [option as never], { anyEffortLevel: true })
          : undefined;
        return pick ? { ...option, currentValue: pick.value } : option;
      },
    );
    const snapshot = {
      type: "snapshot",
      protocolVersion: 1,
      rows: [],
      sessions: [],
      connection: "test",
      isWorking: false,
      queue: [],
      canLoadOlder: false,
      catalog,
      summary: {
        sessionId: state.session,
        turnCount: chat ? 1 : 0,
        harness: state.harness,
        model: state.model,
        configOptions: options,
      },
      ...(state.started ? { switching: { harness: state.harness, name: state.harness, phase: "deferred" } } : {}),
    } as unknown as Snapshot;
    const picker = usePickerCatalog(snapshot.catalog, { harness: state.harness }, snapshot.sessions);
    return (
      <OnNewTab.Provider value={!chat}>
        <ComposerPickers
          snapshot={snapshot}
          pickerCatalog={picker.catalog}
          startsChat={!chat}
          holdsModePick={!chat}
          onModel={(picked) => {
            calls.push(["model", picked]);
            state = { ...state, model: picked, started: true };
            bump();
          }}
          onMode={() => undefined}
          onEffort={(configId, value) => {
            calls.push(["option", configId, value]);
            state = { ...state, held: { ...state.held, [configId]: value }, started: true };
            bump();
          }}
          onHarness={(picked, pickedModel, held) => {
            calls.push(["harness", picked, pickedModel, held]);
            // A started chat's switch opens a session that dropped a held value it does not list.
            state = chat
              ? {
                  ...state,
                  harness: picked,
                  model: pickedModel ?? state.model,
                  held: {},
                  session: "s2",
                  reported: chat.opened,
                }
              : {
                  ...state,
                  harness: picked,
                  model: pickedModel ?? state.model,
                  held: { ...(held ?? {}) },
                  started: true,
                };
            bump();
          }}
          showPlan={false}
        />
      </OnNewTab.Provider>
    );
  }
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Host />
      </QueryClientProvider>,
    ),
  );
  return { calls, state: () => state };
}

const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const menu = () => doc().querySelector<HTMLElement>(".acpmux-cols");
async function click(element: HTMLElement) {
  await act(async () => element.click());
  await settle();
}
const chipButton = () =>
  host.querySelector<HTMLButtonElement>('[data-menu="Model"]') ?? host.querySelector<HTMLButtonElement>("[data-menu]");
async function open() {
  await click(chipButton()!);
}
const field = () => menu()!.querySelector<HTMLInputElement>(".acpmux-cols-search input[type=search]")!;
async function press(key: string) {
  await act(async () => {
    field().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key, bubbles: true }));
  });
  await settle();
}
async function search(text: string) {
  await act(async () => {
    const input = field();
    Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!.call(input, text);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await settle();
}
const radioLabel = (radio: HTMLElement) =>
  radio.querySelector(".acpmux-cols-name")?.textContent ?? radio.textContent ?? "";
function column() {
  const radios = [...doc().querySelectorAll<HTMLElement>(".acpmux-cols-tune [role=radio]")];
  const fast = doc().querySelector<HTMLElement>(".acpmux-cols-tune [role=switch]");
  return [
    ...radios.map((radio) => `${radioLabel(radio)}=${radio.getAttribute("aria-checked")}`),
    ...(fast ? [`Fast=${fast.getAttribute("aria-checked")}`] : []),
  ].join(", ");
}
const highlighted = () =>
  doc().querySelector<HTMLElement>(".acpmux-cols [data-flip][data-hl] .acpmux-cols-name")?.textContent ?? "";

const FAST = { id: "fast-mode", name: "Fast mode", currentValue: "off", options: [{ value: "off" }, { value: "on" }] };
const EFFORT = (current: string) => ({
  id: "effort",
  name: "Effort",
  category: "thought_level",
  currentValue: current,
  options: ["low", "medium", "high", "xhigh", "max"].map((value) => ({ value, name: value })),
});

// Guards (pass before the Ultracode fix too): over the New Tab's own model, a typed Fast sends the call
// the Fast switch sends, and the reopened menu shows it.
test("a New Tab holding Opus 5.5 at Medium: the Fast switch holds Fast for the chat", async () => {
  const app = await mountNewTab("claude", "claude-opus-5-5", [EFFORT("medium"), FAST], { effort: "medium" });
  await open();
  await click(doc().querySelector<HTMLElement>(".acpmux-cols-tune [role=switch]")!);
  expect(app.calls).toEqual([["option", "fast-mode", "on"]]);
});

test('a New Tab holding Opus 5.5 at Medium: "opus 5.5 fast" shows Fast, Return holds it, and the menu shows it again', async () => {
  const app = await mountNewTab("claude", "claude-opus-5-5", [EFFORT("medium"), FAST], { effort: "medium" });
  await open();
  await search("opus 5.5 fast");
  expect(highlighted()).toBe("Opus 5.5");
  expect(column()).toBe("Low=false, Medium=true, High=false, Extra High=false, Max=false, Fast=true");
  await press("Enter");
  expect(menu()).toBeNull();
  expect(app.calls).toEqual([["option", "fast-mode", "on"]]);
  await open();
  expect(column()).toBe("Low=false, Medium=true, High=false, Extra High=false, Max=false, Fast=true");
});

test('a New Tab holding GPT-6.2 Sol at High: "gpt 6.2 sol fast" holds Fast at High', async () => {
  const app = await mountNewTab("codex", "gpt-6.2-sol", [EFFORT("high"), FAST], { effort: "high" });
  await open();
  await search("gpt 6.2 sol fast");
  expect(column()).toBe("Low=false, Medium=false, High=true, Extra High=false, Max=false, Fast=true");
  await press("Enter");
  expect(app.calls).toEqual([["option", "fast-mode", "on"]]);
  await open();
  expect(column()).toBe("Low=false, Medium=false, High=true, Extra High=false, Max=false, Fast=true");
});

const ULTRACODE_OFF = {
  id: "ultracode",
  name: "Ultracode",
  currentValue: "off",
  options: [{ value: "off" }, { value: "on" }],
};

test('a New Tab holding GPT-6.2 Sol: "opus ultracode" shows Ultracode and starts Opus 5.5 holding it', async () => {
  const app = await mountNewTab("codex", "gpt-6.2-sol", [EFFORT("high"), FAST], { effort: "high" });
  await open();
  await search("opus ultracode");
  expect(highlighted()).toBe("Opus 5.5");
  expect(column()).toContain("Ultracode=true");
  await press("Enter");
  expect(app.calls).toEqual([["harness", "claude", "claude-opus-5-5", { effort: "ultracode" }]]);
});

test("a New Tab's /model opus ultracode starts Opus 5.5 holding Ultracode", async () => {
  const app = await mountNewTab("codex", "gpt-6.2-sol", [EFFORT("high"), FAST], { effort: "high" });
  const { runModelCommand } = await import("../src/agent-session/acpmux/pickerOpeners");
  let result: unknown;
  await act(async () => {
    result = runModelCommand("opus 5.5 ultracode");
  });
  await settle();
  expect(result).toBe(true);
  expect(app.calls).toEqual([["harness", "claude", "claude-opus-5-5", { effort: "ultracode" }]]);
});

test('a started Codex chat: "opus ultracode" switches to Claude Code and turns Ultracode on once the session offers it', async () => {
  const ULTRACODE = {
    id: "ultracode",
    name: "Ultracode",
    currentValue: "off",
    options: [{ value: "off" }, { value: "on" }],
  };
  const app = await mountNewTab(
    "codex",
    "gpt-6.2-sol",
    [EFFORT("high"), FAST],
    {},
    { opened: [EFFORT("medium"), ULTRACODE] },
  );
  await open();
  await search("opus ultracode");
  expect(highlighted()).toBe("Opus 5.5");
  expect(column()).toContain("Ultracode=true");
  await press("Enter");
  await settle();
  expect(app.calls).toEqual([
    ["harness", "claude", "claude-opus-5-5", { effort: "ultracode" }],
    ["option", "effort", "ultracode"],
  ]);
});

/// The New Tab as the app runs it: the page's harness switch (HarnessSwitch, `applySwitch`) holds every
/// pick before the chat has a session, the page's start (`newTabStart`, `newTabChipSnapshot`) names the
/// held agent and model, and the chips' handlers are ComposerChips' (`start` sends `chat.new` deferred;
/// `chat.model`, `chat.effort` and `chat.new` go to the switch as paneSnapshot.ts sends them). The
/// harness's last session (`harnessProfiles`) reported a level and Fast, as on a Mac that ran it.
async function mountPage(harness: string, model: string, profile: object[]) {
  const { createRoot } = await import("react-dom/client");
  const React = await import("react");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { OnNewTab } = await import("../src/agent-session/acpmux/newTabComposer");
  const { HarnessSwitch, applySwitch, lastOfferedModel } = await import("../src/agent-session/acpmux/harnessSwitch");
  const { pickEffort } = await import("../src/agent-session/acpmux/configurationActions");
  const { harnessProfiles } = await import("../src/agent-session/acpmux/harnessProfiles");
  const { newTabStart, newTabChipSnapshot } = await import("../src/agent-session/acpmux/newtab/chipDefaults");
  const catalog = await bundled();
  harnessProfiles.observe({ sessionId: "earlier", turnCount: 1, harness, model, configOptions: profile } as never);
  const store = new HarnessSwitch();
  store.setHandlers({ notice: () => undefined } as never);
  const calls: Call[] = [];
  const raw = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
  } as unknown as Snapshot;
  let page: Snapshot = raw;
  function Host() {
    const view = React.useSyncExternalStore(store.subscribe, store.view);
    page = applySwitch(raw, view, catalog);
    const started = newTabStart(page, page.catalog, harness, undefined, { harness, model }, true).snapshot;
    const picker = usePickerCatalog(started.catalog, { harness: started.summary?.harness }, started.sessions);
    const shown = newTabChipSnapshot(started, picker.catalog);
    const start = () => {
      if (page.summary?.sessionId || view.intent) return;
      const asked = lastOfferedModel(started.summary!.harness!, catalog);
      void store.switchTo(started.summary!.harness!, undefined, { deferred: true, ...(asked ? { model: asked } : {}) });
    };
    return (
      <OnNewTab.Provider value>
        <ComposerPickers
          snapshot={shown}
          pickerCatalog={picker.catalog}
          startsChat
          holdsModePick={page.switching !== undefined || !!shown.summary?.harness}
          onModel={(picked) => {
            calls.push(["model", picked]);
            start();
            void store.pickModel(picked, undefined);
          }}
          onMode={() => undefined}
          onEffort={(configId, value) => {
            calls.push(["option", configId, value]);
            start();
            void pickEffort(
              { configId, value },
              { summary: page.summary, switch: store, setConfig: async () => undefined },
            ).catch(() => undefined);
          }}
          onHarness={(picked, pickedModel, options) => {
            calls.push(["harness", picked, pickedModel, options]);
            void store.switchTo(picked, undefined, {
              deferred: true,
              ...(pickedModel ? { model: pickedModel } : {}),
              ...(options ? { options } : {}),
            });
          }}
          showPlan={false}
        />
      </OnNewTab.Provider>
    );
  }
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Host />
      </QueryClientProvider>,
    ),
  );
  return { calls, held: () => store.view().intent as { config?: unknown } | undefined };
}

test('the New Tab page: "opus 5.5 fast" over Opus 5.5 at Medium holds Fast, and the reopened menu shows it', async () => {
  const app = await mountPage("claude", "claude-opus-5-5", [EFFORT("medium"), FAST]);
  await open();
  await search("opus 5.5 fast");
  expect(highlighted()).toBe("Opus 5.5");
  expect(column()).toContain("Fast=true");
  await press("Enter");
  await settle();
  await open();
  expect(column(), JSON.stringify(app.calls)).toContain("Fast=true");
});

test('the New Tab page: the Fast switch, then "opus 5.5 high": High lands and Fast stays on', async () => {
  const app = await mountPage("claude", "claude-opus-5-5", [EFFORT("medium"), FAST]);
  await open();
  await click(doc().querySelector<HTMLElement>(".acpmux-cols-tune [role=switch]")!);
  await press("Escape");
  if (menu()) await open();
  await open();
  expect(column(), JSON.stringify(app.calls)).toContain("Fast=true");
  await search("opus 5.5 high");
  expect(column()).toContain("High=true");
  expect(column()).toContain("Fast=true");
  await press("Enter");
  await settle();
  await open();
  const shown = column();
  expect(shown, JSON.stringify(app.calls)).toContain("High=true");
  expect(shown, JSON.stringify(app.calls)).toContain("Fast=true");
});

test('the New Tab page: "gpt 6.2 sol fast" over GPT-6.2 Sol at High holds Fast at High', async () => {
  const app = await mountPage("codex", "gpt-6.2-sol", [EFFORT("high"), FAST]);
  await open();
  await search("gpt 6.2 sol fast");
  expect(column()).toContain("Fast=true");
  await press("Enter");
  await settle();
  await open();
  const shown = column();
  expect(shown, JSON.stringify(app.calls)).toContain("High=true");
  expect(shown, JSON.stringify(app.calls)).toContain("Fast=true");
});

// A harness whose last session this page did not see has no Fast option to draw a held Fast on: the
// menu drew the start's off, so a Fast held by Return (or by the switch) read off after a reopen.
test('the New Tab page with no Fast option seen yet: "opus 5.5 fast" holds Fast, and the reopened menu shows it', async () => {
  const app = await mountPage("claude", "claude-opus-5-5", [EFFORT("medium")]);
  await open();
  await search("opus 5.5 fast");
  expect(column()).toContain("Fast=true");
  await press("Enter");
  await settle();
  await open();
  expect(column(), JSON.stringify(app.calls)).toContain("Fast=true");
});

// A row with no Fast switch says nothing about the chat's Fast (#48444): its pick keeps the held Fast.
test('the New Tab page with Fast held on: "sonnet 5.5 high" (no Fast) keeps the held Fast', async () => {
  const app = await mountPage("claude", "claude-opus-5-5", [EFFORT("medium"), FAST]);
  await open();
  await click(doc().querySelector<HTMLElement>(".acpmux-cols-tune [role=switch]")!);
  await search("sonnet 5.5 high");
  expect(highlighted()).toBe("Sonnet 5.5");
  await press("Enter");
  await settle();
  expect(app.calls, JSON.stringify(app.calls)).not.toContainEqual(["option", "fast-mode", "off"]);
});

// The page's own switch: a held Ultracode is drawn as Claude Code's session reports it (Extra High with
// Ultracode on), so the reopened menu checks Ultracode, not a level the chat would not run.
test('the New Tab page: "opus ultracode" over Opus 5.5 at Medium holds Ultracode, and the reopened menu shows it', async () => {
  const app = await mountPage("claude", "claude-opus-5-5", [EFFORT("medium"), FAST, ULTRACODE_OFF]);
  await open();
  await search("opus ultracode");
  expect(highlighted()).toBe("Opus 5.5");
  expect(column()).toContain("Ultracode=true");
  await press("Enter");
  await settle();
  expect(app.calls).toEqual([["option", "effort", "ultracode"]]);
  expect(JSON.stringify(app.held())).toContain('"effort":"ultracode"');
  await open();
  expect(column(), JSON.stringify(app.calls)).toContain("Ultracode=true");
});

test('the New Tab page over GPT-6.2 Sol: "opus ultracode" starts Claude Code holding Ultracode, and the reopened menu shows it', async () => {
  const app = await mountPage("codex", "gpt-6.2-sol", [EFFORT("high"), FAST]);
  await open();
  await search("opus ultracode");
  expect(column()).toContain("Ultracode=true");
  await press("Enter");
  await settle();
  expect(app.calls).toEqual([["harness", "claude", "claude-opus-5-5", { effort: "ultracode" }]]);
  await open();
  expect(column(), JSON.stringify(app.calls)).toContain("Ultracode=true");
});

// Review of the Ultracode fix: the page draws the harness's last session, so after a chat on Ultracode a
// New Tab holding High still drew Ultracode on, though the start sends High.
test('the New Tab page after a chat on Ultracode: "opus 5.5 high" holds High, and the reopened menu shows Ultracode off', async () => {
  const app = await mountPage("claude", "claude-opus-5-5", [
    EFFORT("xhigh"),
    FAST,
    { ...ULTRACODE_OFF, currentValue: "on" },
  ]);
  await open();
  await search("opus 5.5 high");
  await press("Enter");
  await settle();
  expect(app.calls).toEqual([["option", "effort", "high"]]);
  await open();
  const shown = column();
  expect(shown, JSON.stringify(app.calls)).toContain("High=true");
  expect(shown, JSON.stringify(app.calls)).toContain("Ultracode=false");
});

// The switch already sent Ultracode; a session that reports it on (Extra High, switch on) is not sent it again.
test('a started Codex chat: "opus ultracode" onto a session already on Ultracode sends it once', async () => {
  const ON = { ...ULTRACODE_OFF, currentValue: "on" };
  const app = await mountNewTab("codex", "gpt-6.2-sol", [EFFORT("high"), FAST], {}, { opened: [EFFORT("xhigh"), ON] });
  await open();
  await search("opus ultracode");
  await press("Enter");
  await settle();
  expect(app.calls).toEqual([["harness", "claude", "claude-opus-5-5", { effort: "ultracode" }]]);
});
