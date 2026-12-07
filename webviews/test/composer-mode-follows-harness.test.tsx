// l10n-allow-file: test fixtures.
// The Mode chip and its menu belong to the harness the next message runs on. A started chat on one
// harness (Codex, in Full access) that picks another harness's model (Opus 5.5, Claude Code) holds
// that pick for its next message, which forks (forkHold.ts). The chip kept drawing the running
// session's mode and menu, "Full access" from Codex, over Claude Code's model. It now lists Claude
// Code's own modes at the mode last picked for a Claude chat (newChatMode.ts), a pick there is held
// with the fork (never sent to the Codex chat), and switching back restores each harness's own mode
// (harnessAccess.ts). The real composer, model menu and Mode menu, in JSDOM.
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
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  const { clearHeldFork, clearForkModes } = await import("../src/agent-session/acpmux/forkHold");
  clearHeldFork("s1");
  clearForkModes("s1");
  (await import("../src/agent-session/acpmux/newChatMode")).resetNewChatModesForTests();
  (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick();
  (await import("../src/agent-session/acpmux/cloudAgentPick")).forgetCloudAgentPicksForTests();
  const { setStartModeSource, resetStartModesForTests } = await import("../src/agent-session/acpmux/startMode");
  setStartModeSource(undefined);
  resetStartModesForTests();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols, .acpmux-quick-menu")) popup.remove();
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

const CODEX_MODES = [
  { id: "read-only", name: "Read only" },
  { id: "agent", name: "Agent" },
  { id: "agent-full-access", name: "Agent (full access)" },
];

const GEMINI_MODES = [
  { id: "default", name: "Default" },
  { id: "autoEdit", name: "Auto Edit" },
  { id: "yolo", name: "YOLO" },
];

/// A started chat that can fork, on the real composer and menus: Codex in Full access unless
/// `running` names another. `modeSent`: the mode picks that reached the running chat (`onMode`).
async function mountCodexChat(
  running: { harness: string; modes: typeof CODEX_MODES; current: string } = {
    harness: "codex",
    modes: CODEX_MODES,
    current: "agent-full-access",
  },
  extraCatalog: (entry: Snapshot["catalog"][number]) => Snapshot["catalog"][number] = (entry) => entry,
) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { setStartModeSource } = await import("../src/agent-session/acpmux/startMode");
  // acpmux sets no start mode here: the chip names only a mode picked for the harness.
  setStartModeSource(async () => undefined);
  const catalog = BUNDLED_MODEL_CATALOG.harnesses.map((harness) =>
    extraCatalog({
      id: harness.id,
      name: harness.name,
      family: harness.families[0],
      models: harness.models.map((model) => ({ id: model.id, name: model.name })),
    } as Snapshot["catalog"][number]),
  ) as Snapshot["catalog"];
  const runningModel = catalog.find((entry) => entry.id === running.harness)!.models[0]!.id;
  const modeSent: string[] = [];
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
      sessionId: "s1",
      harness: running.harness,
      family: running.harness,
      model: runningModel,
      turnCount: 1,
      cwd: "/tmp/project",
      modes: { currentModeId: running.current, availableModes: running.modes },
    },
  } as unknown as Snapshot;
  function Host() {
    const picker = usePickerCatalog(snapshot.catalog, { harness: running.harness }, snapshot.sessions);
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={(modeId) => void modeSent.push(modeId)}
        onEffort={() => undefined}
        onHarness={() => undefined}
        fork
        showPlan={false}
      />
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
  await settle();
  return { modeSent };
}

const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
async function click(element: HTMLElement) {
  await act(async () => element.click());
  await settle();
}
const menu = () => doc().querySelector<HTMLElement>(".acpmux-cols");
const railTabs = () => [...(menu()?.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]') ?? [])];
const models = () => [...(menu()?.querySelectorAll<HTMLElement>('[role="listbox"] [role="option"]') ?? [])];
async function toggleModelMenu() {
  await click(host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!);
}
/// Picks the first model the model menu lists under `family`'s tab, or the row marked as this chat's.
async function pickModel(family: string, row: "first" | "running" = "first") {
  if (!menu()) await toggleModelMenu();
  const label = (candidate: HTMLElement) => candidate.getAttribute("aria-label") ?? "";
  const tab =
    railTabs().find((candidate) => label(candidate) === family) ??
    railTabs().find((candidate) => label(candidate).startsWith(family));
  expect(tab, `${family} tab in ${railTabs().map(label).join(", ")}`).toBeDefined();
  await click(tab!);
  const choice = row === "running" ? models().find((option) => option.querySelector(".acpmux-used-mark")) : models()[0];
  expect(choice, `${family} ${row} model`).toBeDefined();
  await click(choice!);
  if (menu()) await toggleModelMenu();
  expect(menu()).toBeNull();
}

/// The Mode chip's face.
const pill = () => host.querySelector<HTMLElement>(".acpmux-access .acpmux-mode-text")?.firstChild?.textContent ?? "";
const modeItems = () => [...doc().querySelectorAll<HTMLElement>(".acpmux-access-item")];
const itemName = (row: HTMLElement) => row.querySelector(".acpmux-access-name")?.textContent ?? row.textContent ?? "";
async function openModeMenu() {
  const { openPicker } = await import("../src/agent-session/acpmux/pickerOpeners");
  await act(async () => void openPicker("Mode"));
  await settle();
}
/// The Mode menu's rows and its checked row, read with the menu open, then closed again.
async function modeMenu(): Promise<{ rows: string[]; checked: string | undefined }> {
  await openModeMenu();
  const rows = modeItems();
  const checked = rows.find((row) => row.getAttribute("aria-checked") === "true");
  const read = { rows: rows.map(itemName), checked: checked ? itemName(checked) : undefined };
  await act(async () => {
    doc().activeElement?.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  return read;
}
async function pickMode(name: string) {
  await openModeMenu();
  const row = modeItems().find((candidate) => itemName(candidate).includes(name));
  expect(row, `${name} row in ${modeItems().map(itemName).join(", ")}`).toBeDefined();
  await click(row!);
}
const heldFork = async () => (await import("../src/agent-session/acpmux/forkHold")).heldFork("s1");

test("Codex (Full access) -> Opus 5.5 -> Codex -> Opus 5.5: the Mode chip and menu are each harness's own, at its last pick", async () => {
  const { rememberNewChatMode, newChatModeFor } = await import("../src/agent-session/acpmux/newChatMode");
  // The person last picked Accept edits for a Claude Code chat on this Mac.
  rememberNewChatMode("local", "claude", "acceptEdits");
  const { modeSent } = await mountCodexChat();
  expect(pill()).toBe("Full access");

  // Opus 5.5 (Claude Code) is held for the next message: Claude Code's modes, at its last pick.
  await pickModel("Claude Code");
  expect((await heldFork())?.harness).toBe("claude");
  expect((await heldFork())?.mode).toBe("acceptEdits");
  expect(pill()).toBe("Accept edits");
  const claudeMenu = await modeMenu();
  expect(claudeMenu.checked).toContain("Accept edits");
  expect(claudeMenu.rows.join("|")).toContain("Bypass permissions");
  expect(claudeMenu.rows.some((row) => row.includes("Full access"))).toBe(false);

  // A pick there is the fork's mode and Claude Code's last pick; the running Codex chat gets none.
  await pickMode("Auto");
  expect(pill()).toBe("Auto");
  expect((await heldFork())?.mode).toBe("auto");
  expect(newChatModeFor("local", "claude")).toBe("auto");
  expect(modeSent).toEqual([]);

  // Back to the chat's own Codex model: the held pick goes, and the chip is Codex's again.
  await pickModel("Codex", "running");
  expect(await heldFork()).toBeUndefined();
  expect(pill()).toBe("Full access");
  const codexMenu = await modeMenu();
  expect(codexMenu.checked).toContain("Full access");
  expect(codexMenu.rows.some((row) => row.includes("Bypass permissions"))).toBe(false);

  // Opus 5.5 again: the mode last picked for Claude Code comes back.
  await pickModel("Claude Code");
  expect(pill()).toBe("Auto");
  expect((await heldFork())?.mode).toBe("auto");

  // The next message forks onto Claude Code in that mode.
  const { sendHeldFork } = await import("../src/agent-session/acpmux/forkHold");
  const sent: unknown[] = [];
  await act(async () => {
    await sendHeldFork("s1", {
      fork: async (params) => {
        sent.push(params);
        return "s2";
      },
    });
  });
  expect(sent).toEqual([expect.objectContaining({ harness: "claude", mode: "auto" })]);
  expect(modeSent).toEqual([]);
});

test("a held harness with no mode picked names none of the running chat's modes", async () => {
  await mountCodexChat();
  await pickModel("Claude Code");
  expect((await heldFork())?.mode).toBeUndefined();
  // acpmux names no start mode here: the chip says "Mode" over Claude Code's own menu, never "Full access".
  expect(pill()).toBe("Mode");
  const { rows, checked } = await modeMenu();
  expect(checked).toBeUndefined();
  expect(rows.join("|")).toContain("Accept edits");
  expect(rows.some((row) => row.includes("Full access"))).toBe(false);
});

/// Gemini CLI's rows as the menu draws them (name, then description and key).
const GEMINI_ROWS = [/^Default/, /^Auto Edit/, /^YOLO/].map((name) => expect.stringMatching(name));

test("Gemini (YOLO) -> Claude Code -> Gemini: the menu lists Claude Code's modes, then Gemini's at YOLO again", async () => {
  const { rememberNewChatMode } = await import("../src/agent-session/acpmux/newChatMode");
  rememberNewChatMode("local", "claude", "bypassPermissions");
  await mountCodexChat({ harness: "gemini", modes: GEMINI_MODES, current: "yolo" });
  expect(pill()).toBe("YOLO");
  expect((await modeMenu()).rows).toEqual(GEMINI_ROWS);

  await pickModel("Claude Code");
  expect(pill()).toBe("Bypass permissions");
  const claude = await modeMenu();
  expect(claude.checked).toContain("Bypass permissions");
  for (const gemini of ["Auto Edit", "YOLO"]) expect(claude.rows.some((row) => row.includes(gemini))).toBe(false);
  expect(claude.rows.join("|")).toContain("Accept edits");

  await pickModel("Antigravity", "running");
  expect(pill()).toBe("YOLO");
  const back = await modeMenu();
  expect(back.rows).toEqual(GEMINI_ROWS);
  expect(back.checked).toContain("YOLO");
});

const CLAUDE_MODES = [
  { id: "default", name: "Manual" },
  { id: "acceptEdits", name: "Accept edits" },
  { id: "auto", name: "Auto" },
  { id: "bypassPermissions", name: "Bypass permissions" },
];

const ANTIGRAVITY_MODES = [
  { id: "default", name: "Ask" },
  { id: "auto", name: "Auto" },
  { id: "full-access", name: "Full access" },
];

test("Claude (Bypass permissions) -> Gemini/Antigravity -> Claude -> Antigravity: uses Antigravity's own modes and restores each harness's choice", async () => {
  const { modeSent } = await mountCodexChat(
    { harness: "claude", modes: CLAUDE_MODES, current: "bypassPermissions" },
    (entry) =>
      entry.id === "antigravity" || entry.id === "gemini"
        ? { ...entry, reportsModes: true, reportedModes: ANTIGRAVITY_MODES, ownStartMode: "auto" }
        : entry,
  );
  expect(pill()).toBe("Bypass permissions");

  // Picking a Gemini/Antigravity model switches the pill and menu off Claude's Bypass permissions
  // to Antigravity's own modes (at its ownStartMode when acpmux sets none).
  await pickModel("Antigravity");
  expect(pill()).toBe("Auto");
  const agyMenu = await modeMenu();
  expect(agyMenu.checked).toContain("Auto");
  expect(agyMenu.rows.some((row) => row.includes("Bypass permissions"))).toBe(false);
  expect(agyMenu.rows.some((row) => row.includes("Full access"))).toBe(true);

  // Pick a different mode for Antigravity; the running Claude chat stays untouched.
  await pickMode("Ask");
  expect(pill()).toBe("Ask");
  expect(modeSent).toEqual([]);

  // Back to Claude: restores Bypass permissions.
  await pickModel("Claude Code", "running");
  expect(pill()).toBe("Bypass permissions");

  // Back to Antigravity: restores Ask (the mode last picked for Antigravity).
  await pickModel("Antigravity");
  expect(pill()).toBe("Ask");
  expect((await heldFork())?.mode).toBe("default");
});

test("Claude (Bypass permissions) -> modeless harness (Pi) -> Claude: hides Mode chip on Pi and restores Claude's mode", async () => {
  await mountCodexChat({ harness: "claude", modes: CLAUDE_MODES, current: "bypassPermissions" }, (entry) =>
    entry.id === "pi" ? { ...entry, modeless: true, models: [{ id: "pi-1", name: "Pi 1" }] } : entry,
  );
  expect(pill()).toBe("Bypass permissions");

  await pickModel("Pi");
  expect(host.querySelector(".acpmux-access")).toBeNull();

  await pickModel("Claude Code", "running");
  expect(pill()).toBe("Bypass permissions");
});

test("local New Tab / empty chat HarnessSwitch: Claude -> Antigravity -> Claude -> Antigravity keeps each harness's mode and reported modes", async () => {
  const { HarnessSwitch, applySwitch } = await import("../src/agent-session/acpmux/harnessSwitch");
  const catalog = [
    { id: "claude", name: "Claude Code", family: "claude", models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }] },
    {
      id: "antigravity",
      name: "Antigravity",
      family: "antigravity",
      reportsModes: true,
      reportedModes: ANTIGRAVITY_MODES,
      ownStartMode: "auto",
      models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
    },
  ] as unknown as Snapshot["catalog"];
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
    summary: { sessionId: "", harness: "claude", turnCount: 0, cwd: "/tmp/project" },
  } as unknown as Snapshot;

  const sw = new HarnessSwitch();
  // Start on Claude and pick Accept edits.
  void sw.switchTo("claude", "/tmp/project", { deferred: true, model: "claude-opus-5-5" });
  sw.pickMode("acceptEdits");
  expect(applySwitch(raw, sw.view(), catalog).summary?.modes?.currentModeId).toBe("acceptEdits");

  // Switch to Antigravity (remembered "default"): applies Antigravity's reportedModes and its mode.
  void sw.switchTo("antigravity", "/tmp/project", {
    deferred: true,
    model: "gemini-4-neon",
    rememberedMode: "default",
  });
  const agySnap = applySwitch(raw, sw.view(), catalog);
  expect(agySnap.summary?.harness).toBe("antigravity");
  expect(agySnap.summary?.modes?.currentModeId).toBe("default");
  expect(agySnap.summary?.modes?.availableModes.map((m) => m.id)).toEqual(["default", "auto", "full-access"]);

  // Pick Auto on Antigravity, switch back to Claude -> restores Accept edits.
  sw.pickMode("auto");
  void sw.switchTo("claude", "/tmp/project", { deferred: true, model: "claude-opus-5-5" });
  const backClaude = applySwitch(raw, sw.view(), catalog);
  expect(backClaude.summary?.harness).toBe("claude");
  expect(backClaude.summary?.modes?.currentModeId).toBe("acceptEdits");

  // Switch back to Antigravity -> restores Auto, with Antigravity's reportedModes (not dropped).
  void sw.switchTo("antigravity", "/tmp/project", { deferred: true, model: "gemini-4-neon" });
  const backAgy = applySwitch(raw, sw.view(), catalog);
  expect(backAgy.summary?.harness).toBe("antigravity");
  expect(backAgy.summary?.modes?.currentModeId).toBe("auto");
  expect(backAgy.summary?.modes?.availableModes.map((m) => m.id)).toEqual(["default", "auto", "full-access"]);

  // A new chat on the SAME harness (not switching harnesses) ignores rememberedMode.
  const sameHarness = new HarnessSwitch();
  sameHarness.connect({
    turnRunning: () => false,
    shown: () => ({ sessionId: "s-agy", harness: "antigravity", modeId: "auto", empty: true }),
    create: async () => "s-agy-2",
    leave: () => undefined,
    open: async (sessionId) => sessionId,
    send: async () => undefined,
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  });
  void sameHarness.switchTo("antigravity", "/tmp/project", { deferred: false, rememberedMode: "default" });
  expect(sameHarness.view().intent?.config.mode).toBeUndefined();
});

test("Claude (Bypass permissions) -> Gemini CLI (Default / Auto Edit / YOLO) -> Claude -> Gemini round trip", async () => {
  const { modeSent } = await mountCodexChat(
    { harness: "claude", modes: CLAUDE_MODES, current: "bypassPermissions" },
    (entry) =>
      entry.id === "gemini"
        ? { ...entry, reportsModes: true, reportedModes: GEMINI_MODES, ownStartMode: "default" }
        : entry,
  );
  expect(pill()).toBe("Bypass permissions");
  const initialClaude = await modeMenu();
  expect(initialClaude.checked).toContain("Bypass permissions");
  expect(initialClaude.rows.some((row) => row.includes("YOLO"))).toBe(false);

  // Switch Claude -> Gemini CLI: pill and menu show Gemini's Default / Auto Edit / YOLO, not Claude's.
  await pickModel("Antigravity");
  expect(pill()).toBe("Default");
  const geminiMenu = await modeMenu();
  expect(geminiMenu.rows).toEqual(GEMINI_ROWS);
  expect(geminiMenu.checked).toContain("Default");
  expect(geminiMenu.rows.some((row) => row.includes("Bypass permissions"))).toBe(false);

  // Pick YOLO on Gemini; running Claude chat gets no mode change.
  await pickMode("YOLO");
  expect(pill()).toBe("YOLO");
  expect(modeSent).toEqual([]);

  // Switch back Gemini -> Claude: restores Claude's modes with Bypass permissions checked.
  await pickModel("Claude Code", "running");
  expect(pill()).toBe("Bypass permissions");
  const backClaude = await modeMenu();
  expect(backClaude.checked).toContain("Bypass permissions");
  for (const gemini of ["Auto Edit", "YOLO"]) expect(backClaude.rows.some((row) => row.includes(gemini))).toBe(false);

  // Switch Claude -> Gemini again: restores YOLO.
  await pickModel("Antigravity");
  expect(pill()).toBe("YOLO");
  const backGemini = await modeMenu();
  expect(backGemini.rows).toEqual(GEMINI_ROWS);
  expect(backGemini.checked).toContain("YOLO");
});

test("Auto/Cloud picker (NewTabComposerChips): Gemini (YOLO) -> Claude Opus 5.5 never leaks Gemini's Default / Auto Edit / YOLO", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { NewTabComposerChips } = await import("../src/agent-session/acpmux/pane/ComposerChips");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { setStartModeSource } = await import("../src/agent-session/acpmux/startMode");
  setStartModeSource(async (harness) =>
    harness === "claude" ? { modeId: "bypassPermissions", name: "Bypass permissions" } : undefined,
  );
  const catalog = BUNDLED_MODEL_CATALOG.harnesses.map((harness) => ({
    id: harness.id,
    name: harness.name,
    family: harness.families[0],
    models: harness.models.map((model) => ({ id: model.id, name: model.name })),
    ...(harness.id === "gemini"
      ? { reportsModes: true as const, reportedModes: GEMINI_MODES, ownStartMode: "default" }
      : {}),
  })) as Snapshot["catalog"];
  // Auto mode (`cloudPicker: true`, `startsOnCloud: undefined`) over a sessionless deferred Gemini
  // summary carrying Gemini's YOLO mode and family.
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    origin: "local",
    cloudPicker: true as const,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    summary: {
      sessionId: "",
      harness: "gemini",
      family: "gemini",
      model: "gemini-2.5-pro",
      turnCount: 0,
      cwd: "/tmp/project",
      modes: { currentModeId: "yolo", availableModes: GEMINI_MODES },
    },
  } as unknown as Snapshot;

  holdCloudAgentPick({ harness: "claude", model: "claude-opus-5-5" });
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <NewTabComposerChips snapshot={snapshot} cwd="/tmp/project" />
      </QueryClientProvider>,
    ),
  );
  await settle();

  // Pill and menu must show Claude Code's modes, never Gemini's Default / Auto Edit / YOLO.
  expect(pill()).toBe("Bypass permissions");
  const claudeMenu = await modeMenu();
  expect(claudeMenu.checked).toContain("Bypass permissions");
  expect(claudeMenu.rows.join("|")).toContain("Accept edits");
  for (const gemini of ["Auto Edit", "YOLO"]) expect(claudeMenu.rows.some((row) => row.includes(gemini))).toBe(false);

  // Pick Accept edits for Claude, switch to Codex, switch back to Claude -> restores Accept edits.
  await pickMode("Accept edits");
  expect(pill()).toBe("Accept edits");
  await act(async () => holdCloudAgentPick({ harness: "codex", model: "gpt-5.4" }));
  await settle();
  const codexMenu = await modeMenu();
  expect(codexMenu.rows.some((row) => row.includes("Ask for approval"))).toBe(true);
  expect(codexMenu.rows.some((row) => row.includes("Accept edits"))).toBe(false);

  await act(async () => holdCloudAgentPick({ harness: "claude", model: "claude-opus-5-5" }));
  await settle();
  expect(pill()).toBe("Accept edits");
  expect((await modeMenu()).checked).toContain("Accept edits");
});

test("HarnessSwitch deferred return to shown harness keeps the departed harness's picked mode and guards stale live summaries", async () => {
  const { HarnessSwitch, applySwitch } = await import("../src/agent-session/acpmux/harnessSwitch");
  const catalog = [
    { id: "claude", name: "Claude Code", family: "claude", models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }] },
    {
      id: "gemini",
      name: "Gemini",
      family: "gemini",
      reportsModes: true,
      reportedModes: GEMINI_MODES,
      ownStartMode: "default",
      models: [{ id: "gemini-2.5-pro", name: "Gemini 2.5 Pro" }],
    },
  ] as unknown as Snapshot["catalog"];
  const sw = new HarnessSwitch();
  sw.connect({
    turnRunning: () => false,
    shown: () => ({ sessionId: "s-gem", harness: "gemini", modeId: "yolo", empty: true }),
    create: async () => "s-claude",
    leave: () => undefined,
    open: async (id) => id,
    send: async () => undefined,
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  });

  // Switch Gemini -> Claude (deferred), pick default, then pick acceptEdits, return to Gemini, switch back to Claude.
  void sw.switchTo("claude", "/tmp/project", { deferred: true, model: "claude-opus-5-5", rememberedMode: "default" });
  sw.pickMode("acceptEdits");
  void sw.switchTo("gemini", "/tmp/project", { deferred: true, model: "gemini-2.5-pro" });
  // Returning to Claude must restore acceptEdits (not stale "default").
  void sw.switchTo("claude", "/tmp/project", { deferred: true, model: "claude-opus-5-5" });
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
    sessionId: "s-claude",
    summary: {
      // Stale Gemini summary still on screen while raw.sessionId already moved to s-claude.
      sessionId: "s-gem",
      harness: "gemini",
      family: "gemini",
      turnCount: 0,
      cwd: "/tmp/project",
      modes: { currentModeId: "yolo", availableModes: GEMINI_MODES },
    },
  } as unknown as Snapshot;
  const applied = applySwitch(raw, sw.view(), catalog);
  expect(applied.summary?.harness).toBe("claude");
  expect(applied.summary?.family).toBe("claude");
  expect(applied.summary?.modes?.currentModeId).toBe("acceptEdits");
  expect(applied.summary?.modes?.availableModes.some((m) => m.id === "yolo")).toBe(false);
});

test("withCloudStartPick drops stale modes, family, and configOptions when switching harnesses", async () => {
  const { withCloudStartPick } = await import("../src/agent-session/acpmux/newtab/draftFolder");
  const snap = {
    summary: {
      sessionId: "",
      harness: "gemini",
      family: "gemini",
      model: "gemini-2.5-pro",
      modes: { currentModeId: "yolo", availableModes: GEMINI_MODES },
      configOptions: [{ id: "effort", currentValue: "high", options: [] }],
    },
  } as unknown as Snapshot;
  const switched = withCloudStartPick(snap, { harness: "claude", model: "claude-opus-5-5" });
  expect(switched.summary?.harness).toBe("claude");
  expect(switched.summary?.family).toBeUndefined();
  expect(switched.summary?.modes).toBeUndefined();
  expect(switched.summary?.configOptions).toBeUndefined();
});

test("remote/peer started chat remembers per-harness fork modes without a local/cloud bucket", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { setStartModeSource } = await import("../src/agent-session/acpmux/startMode");
  setStartModeSource(async () => undefined);
  const catalog = BUNDLED_MODEL_CATALOG.harnesses.map((harness) => ({
    id: harness.id,
    name: harness.name,
    family: harness.families[0],
    models: harness.models.map((model) => ({ id: model.id, name: model.name })),
    ...(harness.id === "gemini"
      ? { reportsModes: true as const, reportedModes: GEMINI_MODES, ownStartMode: "default" }
      : {}),
  })) as Snapshot["catalog"];
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    origin: "peer",
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    summary: {
      sessionId: "s1",
      harness: "claude",
      family: "claude",
      peer: "other-mac",
      model: catalog.find((entry) => entry.id === "claude")!.models[0]!.id,
      turnCount: 1,
      cwd: "/tmp/project",
      modes: { currentModeId: "bypassPermissions", availableModes: CLAUDE_MODES },
    },
  } as unknown as Snapshot;
  function Host() {
    const picker = usePickerCatalog(snapshot.catalog, { harness: "claude" }, snapshot.sessions);
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        onHarness={() => undefined}
        fork
        showPlan={false}
      />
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
  await settle();

  await pickModel("Antigravity");
  await pickMode("YOLO");
  expect(pill()).toBe("YOLO");

  await pickModel("Claude Code", "running");
  expect(pill()).toBe("Bypass permissions");

  await pickModel("Antigravity");
  expect(pill()).toBe("YOLO");
});
