// l10n-allow-file: test fixtures.
// new-tab-pick-ignores-started-chats: Cmd+N opens a New Tab on the agent and model the person last
// picked in a New Tab, never on a chat they only looked at. Austin 2026-12-01: after Cmd+N the composer
// came up on Gemini 4 Neon, the agent of another chat, not the Claude model picked last. #71718 and
// #72055 had a started chat write its agent and model into New Tab's remembered pick when it took focus
// or was visible; #72469 took that out. This test keeps it out: a started chat drawn, focused, shown
// again or switched to another model leaves New Tab's saved pick byte for byte, and the next New Tab
// draws the person's own pick. The real chips and model menu, in JSDOM.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { readFileSync, readdirSync } from "node:fs";
import { join, relative } from "node:path";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { until } from "./support/until";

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
  "ResizeObserver",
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
    ResizeObserver: (dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await forgetPicks();
  (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.document.body.querySelectorAll(".ui-popup").forEach((node) => node.remove());
  dom.window.localStorage.clear();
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
type Summary = NonNullable<Snapshot["summary"]>;
type Call = { method: string; params: Record<string, unknown> };

const FOLDER = "/home/dev/new-tab-pick";

/// The bundled catalog plus Antigravity on its Gemini models (the chat the person looked at).
async function catalog(): Promise<Snapshot["catalog"]> {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  return [
    ...BUNDLED_MODEL_CATALOG.harnesses
      .filter((harness) => harness.id !== "antigravity")
      .map((harness) => ({
        id: harness.id,
        name: harness.name,
        family: harness.families[0],
        models: harness.models.map((model) => ({ id: model.id, name: model.name })),
      })),
    {
      id: "antigravity",
      name: "Antigravity",
      family: "gemini",
      models: [
        { id: "gemini-4-neon", name: "Gemini 4 Neon" },
        { id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen" },
      ],
    },
  ] as Snapshot["catalog"];
}

function base(): Omit<Snapshot, "catalog" | "summary"> {
  return {
    type: "snapshot",
    protocolVersion: 1,
    origin: "local",
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
  } as unknown as Omit<Snapshot, "catalog" | "summary">;
}

/// A New Tab page on This Mac before its first send.
async function newTab(harness = "claude"): Promise<Snapshot> {
  return {
    ...base(),
    catalog: await catalog(),
    summary: { sessionId: "", harness, turnCount: 0, cwd: FOLDER } as Summary,
  } as Snapshot;
}

/// A started This Mac chat on `harness` and `model`, in the same folder as the New Tab.
async function startedChat(sessionId: string, harness: string, model: string): Promise<Snapshot> {
  return {
    ...base(),
    sessionId,
    catalog: await catalog(),
    summary: {
      sessionId,
      harness,
      model,
      confirmedModel: model,
      turnCount: 3,
      hostKind: "local",
      cwd: FOLDER,
      configOptions: [
        {
          id: "model",
          name: "Model",
          category: "model",
          currentValue: model,
          options: [{ value: "gemini-4-neon" }, { value: "gemini-4-hydrogen" }],
        },
        {
          id: "thought_level",
          name: "Thinking",
          category: "thought_level",
          currentValue: "high",
          options: [{ value: "low" }, { value: "high" }],
        },
      ],
    } as Summary,
  } as Snapshot;
}

const calls: Call[] = [];
async function render(snapshot: Snapshot, chat = false) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { NewTabComposerChips, ChatComposerChips } = await import("../src/agent-session/acpmux/App");
  (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions = new Proxy(
    {},
    {
      get:
        (_target, method) =>
        async (params: Record<string, unknown> = {}) =>
          void calls.push({ method: String(method), params }),
    },
  );
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        {chat ? <ChatComposerChips snapshot={snapshot} /> : <NewTabComposerChips snapshot={snapshot} cwd={FOLDER} />}
      </QueryClientProvider>,
    ),
  );
  await settle();
}

const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const chip = () => host.querySelector<HTMLElement>('[data-menu="Model"]')!;
const chipFace = () => `${chip().textContent ?? ""} ${chip().getAttribute("title") ?? ""}`;
const cols = () => doc().querySelector<HTMLElement>(".acpmux-cols");
const nameOf = (row: Element) => row.querySelector(".acpmux-cols-name")?.textContent ?? "";
const click = async (target: HTMLElement) => {
  await act(async () => target.click());
  await settle();
};
const menuRows = () => [...cols()!.querySelectorAll<HTMLElement>('.acpmux-cols-row[role="option"]')];

async function forgetPicks() {
  const picks = (await import("../src/agent-session/acpmux/cloudAgentPick")) as Record<string, unknown>;
  const forget = (picks.forgetCloudAgentPicksForTests ?? picks.clearCloudAgentPick) as () => void;
  forget();
  const chips = (await import("../src/agent-session/acpmux/chipMemory")) as Record<string, unknown>;
  (chips.forgetLevelPicksForTests as (() => void) | undefined)?.();
}

async function openMenu() {
  if (!cols()) await click(chip());
  await until(
    () => cols() !== null,
    () => settle(),
  );
}

async function closeMenu() {
  if (!cols()) return;
  await act(async () => {
    cols()!.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
}

/// Picks `model` on the `tab` harness tab of the open menu.
async function pickModel(tab: string, model: string) {
  await openMenu();
  const rail = [...cols()!.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')].find(
    (candidate) => candidate.getAttribute("aria-label") === tab,
  );
  if (rail) await click(rail);
  const row = menuRows().find((candidate) => nameOf(candidate) === model);
  expect(row, `the ${model} row`).toBeDefined();
  await click(row!);
}

/// The chips gone and drawn again with `snapshot` (another tab selected, Cmd+N).
async function redraw(snapshot: Snapshot, chat = false) {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  doc()
    .body.querySelectorAll(".ui-popup")
    .forEach((node) => node.remove());
  await render(snapshot, chat);
}

/// New Tab's saved pick, value for value: the page's copies and every copy sent to the app. A started
/// chat's pick is its harness's own last choice (cmux#74125: `harnesses`, sent with `scope: "harness"`),
/// which names no New Tab start, so it is left out here.
const savedPicks = () => {
  const thisMac = JSON.parse(dom.window.localStorage.getItem("cmux.acpmux.lastPick") ?? "null") as Record<
    string,
    unknown
  > | null;
  const { harnesses: _harnesses, ...start } = thisMac ?? {};
  return JSON.stringify({
    thisMac: thisMac ? Object.fromEntries(Object.entries(start).sort(([a], [b]) => a.localeCompare(b))) : null,
    cloud: dom.window.localStorage.getItem("cmux.acpmux.cloudLastPick"),
    place: dom.window.localStorage.getItem("cmux.agentPane.lastNewChatPlace"),
    app: calls
      .filter((call) => call.method === "newTab.remember")
      .map((call) => call.params)
      .filter((params) => (params as { scope?: string }).scope !== "harness"),
  });
};
/// The model last picked on each harness (cmux#74125), New Tab's picks and started chats' alike.
const harnessPicks = () =>
  (JSON.parse(dom.window.localStorage.getItem("cmux.acpmux.lastPick") ?? "{}") as { harnesses?: unknown }).harnesses;

test("Cmd+N after looking at a Gemini chat opens on the Claude model picked last in a New Tab", async () => {
  calls.length = 0;
  // The person's pick: a New Tab on Claude Code, Sonnet 5.5.
  await render(await newTab("claude"));
  await pickModel("Claude Code", "Sonnet 5.5");
  await closeMenu();
  const picked = savedPicks();
  expect(JSON.parse(picked).thisMac.global).toEqual({ harness: "claude", model: "claude-sonnet-5-5" });

  const gemini = await startedChat("agy-1", "antigravity", "gemini-4-neon");
  const steps: [string, () => Promise<void>][] = [
    ["a started Gemini chat drawn", () => redraw(gemini, true)],
    [
      "that chat takes focus",
      async () => {
        await act(async () => {
          dom.window.dispatchEvent(new dom.window.Event("focus"));
          dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
          host.querySelector<HTMLElement>("button, [tabindex]")?.focus();
        });
        await settle();
      },
    ],
    ["that chat reports its options again", () => render({ ...gemini }, true)],
    ["another model picked in that chat", () => pickModel("Antigravity", "Gemini 4 Hydrogen").then(closeMenu)],
    [
      "that chat reports the new model",
      async () => render(await startedChat("agy-1", "antigravity", "gemini-4-hydrogen"), true),
    ],
  ];
  for (const [step, run] of steps) {
    await run();
    expect(savedPicks(), step).toBe(picked);
  }
  // The model picked in that chat is Antigravity's own last choice: coming back to it starts there.
  expect(harnessPicks()).toEqual({ claude: "claude-sonnet-5-5", antigravity: "gemini-4-hydrogen" });

  // Cmd+N: a New Tab starts on the person's own pick (newTabStart, as NewTabScreen does), not the chat
  // looked at, and its chip draws it.
  const { newTabStart } = await import("../src/agent-session/acpmux/newtab/chipDefaults");
  const fresh = { ...(await newTab()), summary: undefined } as Snapshot;
  const agents = fresh.catalog.map(({ id, name }) => ({ id, name }));
  const start = newTabStart(fresh, agents, "antigravity", FOLDER, undefined, true);
  expect(start.harness).toBe("claude");
  expect(start.snapshot.summary?.model).toBe("claude-sonnet-5-5");
  await redraw(start.snapshot);
  expect(chipFace()).toContain("Sonnet 5.5");
  expect(chipFace()).not.toContain("Gemini");
});

// Who may write New Tab's remembered start. Each of these writes only on a person's pick: a New Tab's
// own chips (ComposerPickers.tsx gates on `remembers`, screenActions.ts on a New Tab row), Cloud's pick
// (cloudAgentPick.ts) and a Where pick (App.tsx, PaneComposer.tsx, NewTabScreen.tsx). #71718 added
// selectedChatPick.ts, a writer run by a started chat taking focus, and Cmd+N came up on whatever chat
// was looked at last. A new writer here needs a reason it runs only on a click in a New Tab or a Where
// pick, never on a chat being shown, focused or switched; add it to the list with that reason.
const WRITERS: Record<string, { module: string; files: string[] }> = {
  rememberPick: { module: "lastPick", files: ["ComposerPickers.tsx", "newtab/screenActions.ts"] },
  // A harness's own last choice (cmux#74125): never a New Tab start, so ComposerPickers may write it from
  // a started chat's pick; only a pick writes it, never a chat being shown or focused (the test above).
  rememberHarnessPick: { module: "lastPick", files: ["ComposerPickers.tsx"] },
  rememberCloudPick: { module: "cloudLastPick", files: ["cloudAgentPick.ts"] },
  rememberNewChatPlace: {
    module: "lastNewChatPlace",
    files: ["App.tsx", "newtab/NewTabScreen.tsx", "pane/PaneComposer.tsx"],
  },
  // ComposerPickers writes only a pick on the Mode chip of a started chat holding another harness's model
  // (harnessAccess.ts `pickForkMode`): a click, for the harness that pick starts, never a chat being shown.
  rememberNewChatMode: {
    module: "newChatMode",
    files: ["cloudModePick.ts", "pane/ComposerChips.tsx", "ComposerPickers.tsx"],
  },
};

test("only New Tab picks and Where picks import New Tab's remembered-start writers", () => {
  const src = join(import.meta.dir, "../src/agent-session/acpmux");
  const files = (readdirSync(src, { recursive: true }) as string[])
    .filter((file) => /\.(ts|tsx)$/.test(file) && !/\.(test|gallery)\.tsx?$/.test(file))
    .map((file) => file.split("\\").join("/"));
  const found: Record<string, string[]> = Object.fromEntries(Object.keys(WRITERS).map((name) => [name, []]));
  for (const file of files) {
    const text = readFileSync(join(src, file), "utf8");
    for (const [, names, from] of text.matchAll(/import\s*(?:type\s*)?\{([^}]*)\}\s*from\s*"([^"]+)"/g)) {
      const module = from!.split("/").at(-1);
      for (const [writer, { module: owner }] of Object.entries(WRITERS))
        if (module === owner && new RegExp(`\\b${writer}\\b`).test(names!))
          found[writer]!.push(relative(src, join(src, file)));
    }
  }
  for (const [writer, { files: allowed }] of Object.entries(WRITERS))
    expect([...new Set(found[writer])].sort(), writer).toEqual([...allowed].sort());
});
