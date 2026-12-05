// l10n-allow-file: test fixtures.
// A new chat on this Mac with Settings' Start New Chats In set to Cloud (or Cloud picked in the
// composer's Where row) sends its first message to a Cloud machine (cloud.startChat): that machine
// starts the chat, in what it decides (an asking mode: the Cloud start's policy `ask`). The access
// chip named this Mac's acpmux start mode instead, "Bypass permissions", and the chat then came up
// in Manual on the machine (cloud-ergo-start-chat capture, 2026-11-09). With Cloud picked, the chip
// names the mode the Cloud machine starts the chat in, never the bare word "Mode" (Leo 2026-11-10:
// "the "mode" is weird"): the person's own machine starts it at their start level for new chats
// (cmux-tui agent_session_start.rs `start_policy`, `cloud_default_mode`), full access by default,
// so Claude Code's Auto and the Codex bridge's Full access (Lawrence 2026-11-20: "cloud mode should
// default in bypass permissions/auto mode", "we need to support auto mode for cloud mode for claude
// harness"); the harness's asking mode (Manual, Ask) when new chats ask. The real composer chips,
// in JSDOM.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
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

let clearCloudModePickSync: () => void = () => {};
beforeAll(async () => {
  clearCloudModePickSync = (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick;
});

afterEach(async () => {
  // The Cloud mode pick lives in the page's memory until the page goes.
  (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick();
  (await import("../src/agent-session/acpmux/cloudAgentPick")).clearCloudAgentPick();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  (await import("../src/agent-session/acpmux/newChatMode")).resetNewChatModesForTests();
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

const FOLDER = "/home/dev/cloud-proof";

async function catalog(): Promise<Snapshot["catalog"]> {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/modelCatalogData");
  return BUNDLED_MODEL_CATALOG.harnesses.map((harness) => ({
    id: harness.id,
    name: harness.name,
    family: harness.families[0],
    models: harness.models.map((model) => ({ id: model.id, name: model.name })),
  })) as Snapshot["catalog"];
}

/// A new chat on this Mac in FOLDER, before its first send; `startsOnCloud`: Cloud is picked.
async function newChat(startsOnCloud: boolean, harness = "claude", cloudStartMode?: string): Promise<Snapshot> {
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
    catalog: await catalog(),
    summary: { sessionId: "", harness, turnCount: 0, cwd: FOLDER } as Summary,
    ...(startsOnCloud ? { startsOnCloud: true } : {}),
    ...(cloudStartMode ? { cloudStartMode } : {}),
  } as Snapshot;
}

/// `level`: what this Mac's acpmux answers as a new Claude chat's start mode here (the person's level).
async function render(snapshot: Snapshot, level = { modeId: "bypassPermissions", name: "Bypass permissions" }) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ChatComposerChips } = await import("../src/agent-session/acpmux/App");
  // This Mac's acpmux answered the mode a new Claude chat here starts in (Bypass permissions by default).
  const { rememberStartMode } = await import("../src/agent-session/acpmux/startMode");
  rememberStartMode("claude", FOLDER, level);
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <ChatComposerChips snapshot={snapshot} />
      </QueryClientProvider>,
    ),
  );
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
}

const chipText = () => (host.querySelector(".acpmux-mode .acpmux-mode-text")?.textContent ?? "").trim();

test("a new chat that starts on this Mac names the mode this Mac's acpmux starts it in", async () => {
  await render(await newChat(false));
  expect(chipText()).toBe("Bypass permissions");
});

// cmux#57157: the mode last picked on This Mac is the next This Mac chat's (a new workspace, tab or split
// opens a fresh page), and Cloud's is the next Cloud chat's; neither bucket touches the other.
test("a new chat on this Mac names This Mac's last mode pick, not Cloud's", async () => {
  const { rememberNewChatMode } = await import("../src/agent-session/acpmux/newChatMode");
  rememberNewChatMode("local", "claude", "acceptEdits");
  rememberNewChatMode("cloud", "claude", "plan");
  await render(await newChat(false));
  expect(chipText()).toBe("Accept edits");
});

test("a Cloud mode picked on one page is what a fresh page's Cloud chip names", async () => {
  const { holdCloudModePick, clearCloudModePick, cloudModePickFor } =
    await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("claude", "bypassPermissions");
  // The next page holds no pick of its own; App.tsx passes the bucket's as `cloudStartMode`.
  clearCloudModePick();
  const mode = cloudModePickFor(undefined, "claude");
  expect(mode).toBe("bypassPermissions");
  await render(await newChat(true, "claude", mode));
  expect(chipText()).toBe("Bypass permissions");
});

test("a mode picked on the chip is remembered in its bucket", async () => {
  const { newChatModeFor } = await import("../src/agent-session/acpmux/newChatMode");
  (dom.window as unknown as { cmuxAcpmuxActions?: Record<string, unknown> }).cmuxAcpmuxActions = {
    "chat.mode": async () => undefined,
    "chat.new": async () => undefined,
  };
  // A chat on this Mac that reports its modes (a new workspace's empty chat, say).
  const chat = await newChat(false);
  const modes = ["auto", "default", "acceptEdits", "plan", "bypassPermissions"].map((id) => ({ id }));
  await render({
    ...chat,
    sessionId: "s1",
    summary: { ...chat.summary, sessionId: "s1", modes: { currentModeId: "bypassPermissions", availableModes: modes } },
  } as Snapshot);
  const rows = await openModeMenu();
  const row = [...dom.window.document.querySelectorAll<HTMLElement>("[role=menuitemradio]")].find(
    (item) => item.textContent === rows.find((text) => text.includes("Plan")),
  )!;
  await act(async () => row.click());
  expect(newChatModeFor("local", "claude")).toBe("plan");
  expect(newChatModeFor("cloud", "claude")).toBeUndefined();
});

test("with Cloud picked, a Claude chat's chip names Bypass permissions, the machine's start under full access", async () => {
  await render(await newChat(true));
  expect(chipText()).toBe("Bypass permissions");
});

test("with Cloud picked, an Auto pick is what the chip names", async () => {
  await render(await newChat(true, "claude", "auto"));
  expect(chipText()).toBe("Auto");
});

test("with Cloud picked, a Codex chat's chip names the bridge's Full access", async () => {
  await render(await newChat(true, "codex"));
  expect(chipText()).toBe("Full access");
});

// cmux#51731: with Cloud picked, an agent pick is the machine's. The chips show it and the Cloud send
// names it, this Mac starts no chat for it (an agent only the machine carries would fail here), and
// this Mac's remembered pick stays as it was. A move back to This Mac shows this Mac's chat again.
test("with Cloud picked, a held Codex pick is what the chips show; this Mac starts nothing for it", async () => {
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { lastPick } = await import("../src/agent-session/acpmux/lastPick");
  const calls: string[] = [];
  (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions = new Proxy(
    {},
    { get: (_target, method) => async () => void calls.push(String(method)) },
  );
  holdCloudAgentPick({ harness: "codex" });
  await render(await newChat(true, "claude"));
  expect(chipText()).toBe("Full access");
  expect(calls.filter((method) => method === "chat.new")).toEqual([]);
  expect(lastPick(FOLDER)).toBeUndefined();
  // This Mac picked: this Mac's own chat shows again.
  await render(await newChat(false, "claude"));
  expect(chipText()).toBe("Bypass permissions");
});

test("with Cloud picked and new chats asking, the chip names the harness's asking mode", async () => {
  await render(await newChat(true), { modeId: "default", name: "Manual" });
  expect(chipText()).toBe("Manual");
});

test("with Cloud picked, a Codex chat's menu still offers the bridge's Ask", async () => {
  await render(await newChat(true, "codex"));
  const rows = await openModeMenu();
  expect(rows.some((row) => row.includes("Ask"))).toBe(true);
  expect(rows.some((row) => row.includes("Full access"))).toBe(true);
});

test("with Cloud picked, a Manual pick is what the chip names", async () => {
  await render(await newChat(true, "claude", "default"));
  expect(chipText()).toBe("Manual");
});

// Leo, 2026-11-10: "but shouldnt the user be allowed to just go through with stuff?" A mode picked
// for the Cloud start is what the chip names, and what the send carries to the machine.
test("with Cloud picked, a Bypass permissions pick is what the chip names", async () => {
  await render(await newChat(true, "claude", "bypassPermissions"));
  expect(chipText()).toBe("Bypass permissions");
});

test("with Cloud picked, a Codex full access pick is what the chip names", async () => {
  await render(await newChat(true, "codex", "agent-full-access"));
  expect(chipText()).toBe("Full access");
});

test("a pick for another harness is not this start's: the chip keeps the asking mode", async () => {
  const { holdCloudModePick, cloudStartModePick } = await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("codex", "agent-full-access");
  expect(cloudStartModePick("claude")).toEqual({});
  holdCloudModePick("claude", "bypassPermissions");
  expect(cloudStartModePick("claude")).toEqual({ mode: "bypassPermissions" });
  // A refused or held send goes again in the same mode: the pick stays held.
  expect(cloudStartModePick("claude")).toEqual({ mode: "bypassPermissions" });
});

test("with Cloud picked, the menu offers only the modes a Cloud start can run in", async () => {
  await render(await newChat(true));
  const button = host.querySelector<HTMLElement>(".acpmux-mode .acpmux-access-trigger");
  expect(button).not.toBeNull();
  await act(async () => {
    button!.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    button!.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true, button: 0 }));
    button!.click();
  });
  // The menu's rows, not a turn of the event loop: wait until the menu drew them.
  await until(
    () => dom.window.document.querySelectorAll("[role=menuitemradio]").length > 0,
    () => act(async () => {}),
  );
  const rows = [...dom.window.document.querySelectorAll("[role=menuitemradio]")].map((row) => row.textContent ?? "");
  expect(rows.some((row) => row.includes("Manual"))).toBe(true);
  expect(rows.some((row) => row.includes("Bypass permissions"))).toBe(true);
  expect(rows.some((row) => row.includes("Claude handles permission decisions"))).toBe(true);
  expect(rows.some((row) => row.includes("Accept edits"))).toBe(false);
  expect(rows.some((row) => row.includes("Plan"))).toBe(false);
});

// A Mac with no agent CLI shows another harness (unii) in the composer; the Cloud send names none,
// so the machine starts its default agent, Claude (acpmux default_harness.rs). The chip and its menu
// name that agent's modes, never a bare "Mode" (journey run 42975854214: every cell read "Mode").
test("with Cloud picked and a harness cmux knows no Cloud mode for, the chip names Claude's start mode", async () => {
  await render(await newChat(true, "unii"));
  expect(chipText()).toBe("Bypass permissions");
});

test("with Cloud picked and such a harness, a Manual pick is what the chip names", async () => {
  await render(await newChat(true, "unii", "default"));
  expect(chipText()).toBe("Manual");
});

test("with Cloud picked and such a harness, the menu offers Claude's Cloud modes, Bypass included", async () => {
  await render(await newChat(true, "unii"));
  const button = host.querySelector<HTMLElement>(".acpmux-mode .acpmux-access-trigger");
  expect(button).not.toBeNull();
  await act(async () => {
    button!.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    button!.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true, button: 0 }));
    button!.click();
  });
  // The menu's rows, not a turn of the event loop: wait until the menu drew them.
  await until(
    () => dom.window.document.querySelectorAll("[role=menuitemradio]").length > 0,
    () => act(async () => {}),
  );
  const rows = [...dom.window.document.querySelectorAll("[role=menuitemradio]")].map((row) => row.textContent ?? "");
  expect(rows.some((row) => row.includes("Manual"))).toBe(true);
  expect(rows.some((row) => row.includes("Bypass permissions"))).toBe(true);
  expect(rows.some((row) => row.includes("Accept edits"))).toBe(false);
});

async function openModeMenu(): Promise<string[]> {
  const button = host.querySelector<HTMLElement>(".acpmux-mode .acpmux-access-trigger");
  expect(button).not.toBeNull();
  await act(async () => {
    button!.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    button!.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true, button: 0 }));
    button!.click();
  });
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  return [...dom.window.document.querySelectorAll("[role=menuitemradio]")].map((row) => row.textContent ?? "");
}

// The chip names the agent and mode the Cloud machine starts; both sends (the chat composer's, which
// names a harness only after a switch, and New Tab's `onCloud`) start exactly that. A face harness
// with no Cloud start mode (unii on a Mac with no agent CLI) is left out of the send, so the machine
// starts its default agent, Claude, in the mode the chip names.
test("both Cloud sends start the agent and mode the chip names, for every face harness", async () => {
  const { cloudStartAgent, CLOUD_DEFAULT_AGENT, remoteStartMode } =
    await import("../src/agent-session/acpmux/harnessModes");
  const { cloudSendAgent, clearCloudModePick, cloudStartModePick } =
    await import("../src/agent-session/acpmux/cloudModePick");
  const cases = [
    { face: "claude", family: "claude", runs: "claude", starts: "Bypass permissions", asking: "Manual" },
    { face: "codex", family: "codex", runs: "codex", starts: "Full access", asking: "Ask" },
    { face: "unii", family: "unii", runs: CLOUD_DEFAULT_AGENT, starts: "Bypass permissions", asking: "Manual" },
  ];
  // Another agent the person picked is the one the machine runs, never swapped for Claude.
  expect(cloudSendAgent("opencode", "opencode", "m")).toEqual({ harness: "opencode", model: "m" });
  expect(cloudStartAgent("opencode", "opencode")).toEqual({ family: "opencode", harness: "opencode", named: true });
  for (const { face, family, runs, starts, asking } of cases) {
    // Each face is its own new chat: a fresh page, no pick or menu left from the last.
    clearCloudModePick();
    act(() => root?.unmount());
    root = undefined;
    host.replaceChildren();
    await render(await newChat(true, face));
    expect(chipText()).toBe(starts);
    // Pick the asking mode through the chip's own menu, as a click does.
    const rows = await openModeMenu();
    const picked = rows.find((row) => row.includes(asking));
    expect(picked).toBeDefined();
    const row = [...dom.window.document.querySelectorAll<HTMLElement>("[role=menuitemradio]")].find(
      (item) => item.textContent === picked,
    )!;
    await act(async () => row.click());
    // New Tab's send: the harness and model only when the machine runs that agent.
    const newTab = cloudSendAgent(family, face, "some-model");
    const started = newTab.harness ?? CLOUD_DEFAULT_AGENT;
    expect(started).toBe(runs);
    expect(newTab.model).toBe(started === face ? "some-model" : undefined);
    // The chat composer's send names no harness (no switch): the machine starts its default unless
    // the face is an agent it runs, which acpmux also starts first for that face (cloudStartAgent).
    expect(cloudStartAgent(family, face).harness).toBe(runs);
    // Both carry the picked mode, the asking mode of the agent that starts, named as the chip named it. The
    // chips show (and hold the mode under) the agent the machine starts (model-picker-local-cloud-state:
    // the chip and the send name one agent), so the send reads it there.
    expect(cloudStartModePick(runs).mode).toBe(remoteStartMode(runs, runs)!.id);
    expect(picked).toContain(remoteStartMode(runs, runs)!.name);
    expect(chipText()).toBe(asking);
  }
});

// A real app's New Agent Chat opens a session on this Mac before the first send (journey run
// 43021965230): it has an id, and may report modes, with none current. Cloud picked, that session is
// not the one that runs, so the chip still names the Cloud start's mode and a pick shows.
function withLocalSession(snapshot: Snapshot, modes: { id: string; name: string }[]): Snapshot {
  return {
    ...snapshot,
    summary: {
      ...snapshot.summary!,
      sessionId: "local-session-1",
      ...(modes.length ? { modes: { availableModes: modes } } : {}),
    } as Summary,
  };
}

const CLAUDE_MODES = [
  { id: "default", name: "Manual" },
  { id: "acceptEdits", name: "Accept edits" },
  { id: "plan", name: "Plan" },
  { id: "bypassPermissions", name: "Bypass permissions" },
];

for (const [face, modes] of [
  ["claude", CLAUDE_MODES],
  ["claude", []],
  ["unii", []],
] as const) {
  test(`with Cloud picked and a local ${face} session already open (${modes.length ? "with" : "no"} modes), the chip names the Cloud start's mode and a pick`, async () => {
    clearCloudModePickSync();
    await render(withLocalSession(await newChat(true, face), [...modes]));
    expect(chipText()).toBe("Bypass permissions");
    const rows = await openModeMenu();
    expect(rows.some((row) => row.includes("Manual"))).toBe(true);
    expect(rows.some((row) => row.includes("Accept edits"))).toBe(false);
    await render(withLocalSession(await newChat(true, face, "default"), [...modes]));
    expect(chipText()).toBe("Manual");
  });
}

test("with Cloud picked and no harness listed yet, the chip names the machine's default agent's mode", async () => {
  const snapshot = await newChat(true);
  await render({ ...snapshot, summary: { ...snapshot.summary!, harness: undefined } as unknown as Summary });
  expect(chipText()).toBe("Bypass permissions");
});

test("the Cloud start request carries the picked mode to the host, and only a pick", async () => {
  const { startCloudChat } = await import("../src/agent-session/acpmux/cloudRun");
  const calls: Record<string, unknown>[] = [];
  const call = async (_method: string, params: Record<string, unknown>) => void calls.push(params);
  await startCloudChat(call, { task: "go", harness: "claude", mode: "bypassPermissions" }, "k");
  expect(calls[0]).toMatchObject({ harness: "claude", mode: "bypassPermissions" });
  await startCloudChat(call, { task: "go", harness: "claude" }, "k");
  expect("mode" in calls[1]!).toBe(false);
});

test("a start in another mode is another start; one with no pick keeps its key", async () => {
  const { cloudStartFingerprint } = await import("../src/agent-session/acpmux/cloudRun");
  const plain = cloudStartFingerprint({ task: "go", harness: "claude" });
  expect(cloudStartFingerprint({ task: "go", harness: "claude", mode: "bypassPermissions" })).not.toBe(plain);
  expect(cloudStartFingerprint({ task: "go", harness: "claude" })).toBe(plain);
});

// Austin, 2026-11-27: "We should store a state for the local models and a different state for the
// cloud+autocloud so that we can remain consistent". A new page with Cloud picked and nothing held on it
// shows Cloud's own last pick (cloudLastPick.ts), never the agent This Mac picked last; This Mac's page
// still shows This Mac's.
test("with Cloud picked and nothing held on the page, the chips show Cloud's last pick, not This Mac's", async () => {
  const { rememberCloudPick } = await import("../src/agent-session/acpmux/cloudLastPick");
  const { rememberPick, lastPick } = await import("../src/agent-session/acpmux/lastPick");
  const sent: { method: string; params: Record<string, unknown> }[] = [];
  const post = async (method: string, params: Record<string, unknown>) => void sent.push({ method, params });
  rememberPick({ harness: "claude", model: "default" }, FOLDER, post);
  rememberCloudPick({ harness: "codex" }, post);
  await render(await newChat(true, "claude"));
  expect(chipText()).toBe("Full access");
  await render(await newChat(false, "claude"));
  expect(chipText()).toBe("Bypass permissions");
  expect(lastPick(FOLDER)?.harness).toBe("claude");
  expect(sent.map((call) => call.params)).toEqual([
    { agent: "claude", model: "default", folder: FOLDER },
    { agent: "codex", place: "cloud" },
  ]);
});

// After the first Cloud send the page holds the Cloud chat's session (`cloudPicked` ends, so no
// `startsOnCloud`) while Claude still starts on the machine and has reported no modes: the chip read a
// bare "Mode" until Claude started, though the send carried the picked mode (2026-12-01).
async function startingCloudChat(sessionId: string, turnCount = 1): Promise<Snapshot> {
  const chat = await newChat(false);
  return {
    ...chat,
    origin: "remote",
    sessionId,
    summary: { ...chat.summary!, sessionId, hostKind: "cloud", host: "cloud-machine", turnCount } as Summary,
  } as Snapshot;
}

test("a Cloud chat whose agent is still starting names the mode its send picked, not Mode", async () => {
  const { holdCloudModePick } = await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("claude", "bypassPermissions");
  await render(await startingCloudChat("cloud-new"));
  expect(chipText()).toBe("Bypass permissions");
});

test("a Cloud chat with no pick names the Cloud start default while its agent starts", async () => {
  await render(await startingCloudChat("cloud-default"));
  expect(chipText()).toBe("Bypass permissions");
});

test("a Cloud chat reopened while its machine connects names the mode it last reported", async () => {
  const { rememberChatMode } = await import("../src/agent-session/acpmux/chatChipMemory");
  rememberChatMode("cloud-old", { harness: "claude", mode: "default" });
  // Cloud's last pick differs and the chat is past its first turn: the chat's own mode wins.
  const { holdCloudModePick } = await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("claude", "bypassPermissions");
  await render(await startingCloudChat("cloud-old", 4));
  expect(chipText()).toBe("Manual");
});

test("an older Cloud chat never seen here keeps the placeholder, not Cloud's last pick", async () => {
  const { holdCloudModePick } = await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("claude", "bypassPermissions");
  await render(await startingCloudChat("cloud-unknown", 4));
  expect(chipText()).not.toBe("Bypass permissions");
});

// The in-between state (Austin, 2026-12-02: "the in between state not showing up the perms properly"): after the
// first Cloud send and before the machine's agent reports its modes, the page no longer starts on Cloud
// (`startsOnCloud` ends with the send's card, or once the page moves to the machine), so the chip fell back to the
// bare "Mode" placeholder, or to this Mac's own start mode. App.tsx marks such a page `cloudChat` (the start's card
// shows, or the handshake put the page on a Cloud machine) and passes the mode the start carried as
// `cloudStartMode`; the chip names it at every step.
async function cloudStartCard(origin: "local" | "remote", cloudStartMode?: string): Promise<Snapshot> {
  const chat = await newChat(false);
  return {
    ...chat,
    origin,
    cloudChat: true,
    cloudStartSent: true,
    ...(cloudStartMode ? { cloudStartMode } : {}),
  } as Snapshot;
}

test("the start's card on this Mac's page names the mode the start carried, not this Mac's", async () => {
  // This Mac's acpmux answers Bypass permissions; the Cloud start carried Manual.
  await render(await cloudStartCard("local", "default"));
  expect(chipText()).toBe("Manual");
});

test("the start's card on this Mac's page with no pick names the Cloud start default", async () => {
  await render(await cloudStartCard("local"), { modeId: "default", name: "Manual" });
  // The Cloud start default follows the person's level (here: asking), as the pre-send chip did.
  expect(chipText()).toBe("Manual");
  act(() => root?.unmount());
  root = undefined;
  await render(await cloudStartCard("local"));
  expect(chipText()).toBe("Bypass permissions");
});

test("the start's card once the page moved to the machine (no session yet) names the start's mode, not Mode", async () => {
  await render(await cloudStartCard("remote", "bypassPermissions"));
  expect(chipText()).toBe("Bypass permissions");
  await render(await cloudStartCard("remote", "default"));
  expect(chipText()).toBe("Manual");
});

test("the start's card on the machine with no pick names the Cloud start default, not Mode", async () => {
  await render(await cloudStartCard("remote"));
  expect(chipText()).toBe("Bypass permissions");
});

// The chat's session is there but Claude hasn't reported its modes; the page is on the machine (the handshake named
// it), and the session's summary carries no Cloud host kind (the machine's acpmux runs it as its own).
// With `cloudStartMode`, this page sent the start and its card still shows (`cloudStartSent`).
async function machinePageChat(sessionId: string, turnCount = 1, cloudStartMode?: string): Promise<Snapshot> {
  const chat = await newChat(false);
  return {
    ...chat,
    origin: "remote",
    sessionId,
    cloudChat: true,
    ...(cloudStartMode ? { cloudStartMode, cloudStartSent: true } : {}),
    summary: { ...chat.summary!, sessionId, turnCount } as Summary,
  } as Snapshot;
}

test("a session on the machine page before its modes names the start's mode, not Mode", async () => {
  await render(await machinePageChat("machine-1", 1, "default"));
  expect(chipText()).toBe("Manual");
});

test("a chat this page did not send (started on the machine page) never names this Mac's Cloud pick", async () => {
  // Review of #73716: a held Cloud pick of Manual made a machine-page chat read "Manual" while the machine started it
  // in its own start level (Bypass permissions), and the guess was kept for the chat.
  const { holdCloudModePick } = await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("claude", "default");
  await render(await machinePageChat("machine-2"));
  expect(chipText()).toBe("Bypass permissions");
  expect((await import("../src/agent-session/acpmux/chatChipMemory")).loadChatMode("machine-2")).toBeUndefined();
});

// Cmd+D split, a reopened tab or a reload: the chat's first render named the start's mode, which is kept for the
// chat (chatChipMemory.ts), so a later page that shows it before its modes names that mode, even past turn one.
test("a split or reopen of that chat before its modes names the mode its start carried", async () => {
  await render(await machinePageChat("machine-4", 1, "default"));
  expect(chipText()).toBe("Manual");
  act(() => root?.unmount());
  root = undefined;
  const { holdCloudModePick } = await import("../src/agent-session/acpmux/cloudModePick");
  holdCloudModePick("claude", "bypassPermissions");
  await render(await machinePageChat("machine-4", 3));
  expect(chipText()).toBe("Manual");
});

test("once the agent reports its modes, the chip names the reported mode", async () => {
  const chat = await machinePageChat("machine-5", 1, "default");
  await render({
    ...chat,
    summary: {
      ...chat.summary!,
      modes: { currentModeId: "bypassPermissions", availableModes: CLAUDE_MODES },
    } as Summary,
  } as Snapshot);
  expect(chipText()).toBe("Bypass permissions");
});

test("the start's pick keeps the mode its send carried, shown while the start runs", async () => {
  const { shownCloudStartPick } = await import("../src/agent-session/acpmux/newtab/draftFolder");
  const pick = { harness: "claude", mode: "default" };
  expect(shownCloudStartPick(true, { state: "starting", pick }, {})?.mode).toBe("default");
  expect(shownCloudStartPick(false, { state: "starting", pick }, {})).toBeUndefined();
});
