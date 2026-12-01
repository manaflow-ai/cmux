// Regression tests for:
// 1. Adopting a prewarmed New Tab spare with `sameNewTabScreen === true` (e.g. Cmd+D from a Cloud
//    chat) must still re-read `lastNewChatPlace` so the split opens with Cloud settings instead of
//    staying on This Mac.
// 2. Switching to Cloud when This Mac is on another harness (or unstarted) must look up the Cloud
//    permission mode under Cloud's agent (e.g. Claude -> Bypass permissions), not This Mac's harness.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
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
    matchMedia: () => ({
      matches: false,
      addEventListener() {},
      removeEventListener() {},
    }),
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key))
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  Object.assign(dom.window, { matchMedia: replacements.matchMedia });
  const box = () => ({
    left: 0,
    top: 0,
    right: 0,
    bottom: 0,
    width: 0,
    height: 0,
    x: 0,
    y: 0,
    toJSON: () => ({}),
  });
  Object.assign(dom.window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  host = dom.window.document.getElementById("root")!;
});

const FOLDER = "/tmp/cloud-split-test";

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick();
  (await import("../src/agent-session/acpmux/cloudAgentPick")).forgetCloudAgentPicksForTests();
  (await import("../src/agent-session/acpmux/newChatMode")).resetNewChatModesForTests();
});

afterAll(async () => {
  (await import("../src/agent-session/acpmux/newtab/chatStore")).markMockPage(false);
  await settleReact();
  dom.window.close();
  for (const [key, entry] of saved) {
    if (entry.had) scope[key] = entry.value;
    else delete scope[key];
  }
});

const tick = () =>
  act(async () => {
    await new Promise((done) => setTimeout(done, 0));
  });

async function until(check: () => boolean, what: string, within = 15_000) {
  const deadline = Date.now() + within;
  while (!check() && Date.now() < deadline) await tick();
  expect(check(), what).toBe(true);
}

type Debug = {
  runMode(mode?: string): { runMode?: string | null; error?: string };
};
const debug = () => (dom.window as unknown as { cmuxAcpmuxDebug?: Debug }).cmuxAcpmuxDebug!;

function modeChipText(): string | undefined {
  return host.querySelector(".acpmux-mode .acpmux-mode-text")?.textContent?.trim();
}

async function mountNewTab(
  ready: Record<string, unknown> = {},
  posted: { method: string; params?: Record<string, unknown> }[] = [],
) {
  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string; params?: Record<string, unknown> }) =>
            (posted.push(message), Promise).resolve({
              ok: true,
              value:
                message.method === "ready"
                  ? {
                      protocolVersion: 1,
                      transport: "mock",
                      newSession: true,
                      machineName: "Mac",
                      sandboxState: true,
                      cwd: FOLDER,
                      newTab: { kind: "agent", cwd: FOLDER, inputToken: "spare-0" },
                      ...ready,
                    }
                  : message.method === "sandbox.state"
                    ? {}
                    : message.method === "cloudMachine.list"
                      ? { machines: [], signedIn: true }
                      : undefined,
            }),
        },
      },
    },
  });
  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  root = createRoot(host);
  await act(async () => root!.render(<AcpmuxApp />));
  await until(() => debug() !== undefined && debug().runMode().runMode !== null, "new tab mounts and checks sandbox");
}

test("Cmd+D spare adoption with sameNewTabScreen picks up Cloud and its remembered permission mode", async () => {
  // Prewarmed spare loads while lastNewChatPlace is This Mac.
  dom.window.localStorage.setItem("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "local" }));
  await mountNewTab();
  expect(debug().runMode().runMode).toBe("persistent");

  // Another tab picks Cloud, Claude, and Bypass permissions.
  dom.window.localStorage.setItem("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "cloud" }));
  dom.window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "claude", model: "claude-opus-4-6" }, picked: true }),
  );
  dom.window.localStorage.setItem(
    "cmux.agentPane.newChatMode.v1",
    JSON.stringify({ cloud: { claude: "bypassPermissions" } }),
  );

  // Cmd+D adopts the spare with the same cwd and a new inputToken (sameNewTabScreen === true).
  await act(async () => {
    dom.window.dispatchEvent(
      new dom.window.CustomEvent("acpmux-newtab-adopt", {
        detail: { kind: "agent", cwd: FOLDER, inputToken: "split-1" },
      }),
    );
  });

  await until(() => debug().runMode().runMode === "cloud", "adopted spare switches to Cloud");
  await until(() => modeChipText() === "Bypass permissions", "Cloud permission mode chip shows Bypass permissions");
});

test("switching from This Mac to Cloud keeps Cloud's remembered Bypass permissions mode", async () => {
  dom.window.localStorage.setItem("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "local" }));
  dom.window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "claude", model: "claude-opus-4-6" }, picked: true }),
  );
  dom.window.localStorage.setItem(
    "cmux.agentPane.newChatMode.v1",
    JSON.stringify({ cloud: { claude: "bypassPermissions" } }),
  );

  await mountNewTab();
  expect(debug().runMode().runMode).toBe("persistent");

  // Switch Where to Cloud on a page whose local harness is not Claude (unstarted / different).
  await act(async () => {
    debug().runMode("cloud");
  });

  await until(() => debug().runMode().runMode === "cloud", "switched to Cloud");
  await until(() => modeChipText() === "Bypass permissions", "permission chip shows Bypass permissions, not Auto");
});

async function pickModeRow(label: string) {
  const button = host.querySelector<HTMLElement>(".acpmux-mode .acpmux-access-trigger");
  expect(button, "mode chip").not.toBeNull();
  await act(async () => {
    button!.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    button!.dispatchEvent(new dom.window.MouseEvent("mousedown", { bubbles: true, button: 0 }));
    button!.click();
  });
  await until(() => dom.window.document.querySelectorAll("[role=menuitemradio]").length > 0, "mode menu opens");
  const rows = [...dom.window.document.querySelectorAll<HTMLElement>("[role=menuitemradio]")];
  const row = rows.find((item) => (item.textContent ?? "").includes(label));
  expect(row, `row ${label} in ${rows.map((r) => r.textContent).join(" | ")}`).toBeDefined();
  await act(async () => row!.click());
}

test("a Cloud mode pick goes to the app, and the app's copy brings it back after a relaunch", async () => {
  const posted: { method: string; params?: Record<string, unknown> }[] = [];
  dom.window.localStorage.setItem("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "local" }));
  await mountNewTab({}, posted);
  await act(async () => {
    debug().runMode("cloud");
  });
  await until(() => debug().runMode().runMode === "cloud", "switched to Cloud");
  await until(() => modeChipText() === "Auto", "Cloud starts in Auto before any pick");
  await pickModeRow("Bypass");
  await until(() => modeChipText() === "Bypass permissions", "picked Bypass");
  expect(posted.filter((m) => m.method === "newTab.remember").map((m) => m.params?.newChatMode)).toContainEqual({
    bucket: "cloud",
    harness: "claude",
    mode: "bypassPermissions",
  });

  // A relaunch: the page's in-memory storage is gone; the app's copy rides in the New Tab context.
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick();
  (await import("../src/agent-session/acpmux/newChatMode")).resetNewChatModesForTests();
  dom.window.localStorage.setItem("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "local" }));
  await mountNewTab({
    newTab: {
      kind: "agent",
      cwd: FOLDER,
      inputToken: "spare-1",
      lastPicks: { folders: [], newChatModes: { cloud: { claude: "bypassPermissions" } } },
    },
  });
  await act(async () => {
    debug().runMode("cloud");
  });
  await until(() => debug().runMode().runMode === "cloud", "switched to Cloud after the relaunch");
  await until(() => modeChipText() === "Bypass permissions", "Cloud chip shows the last pick, not Auto");
});

test("the app's copy never overrides a pick this launch's pages made", async () => {
  const { newChatModeFor, seedNewChatModes, rememberNewChatMode } =
    await import("../src/agent-session/acpmux/newChatMode");
  rememberNewChatMode("cloud", "claude", "default");
  seedNewChatModes({ cloud: { claude: "bypassPermissions", codex: "full-access" }, local: { claude: "plan" } });
  expect(newChatModeFor("cloud", "claude")).toBe("default");
  expect(newChatModeFor("cloud", "codex")).toBe("full-access");
  expect(newChatModeFor("local", "claude")).toBe("plan");
});
