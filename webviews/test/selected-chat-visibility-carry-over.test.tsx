// l10n-allow-file: test fixtures, not shipped UI.
// Regression tests for switching workspaces without focusing the chat WebView:
// 1. A local chat that becomes visible (`visibilitychange`) while unfocused still updates
//    `lastNewChatPlace`, `lastPick` and `newChatMode`, so Cmd+N does not stay stuck on Cloud.
// 2. A cold local chat that loads while already visible (unfocused) carries over its place,
//    model, effort and mode once its options arrive.
// 3. A hidden workspace never overwrites the remembered chat, and an unfocused visible sibling
//    whose options already loaded does not clobber a focused chat on background updates.
// 4. `useLastNewChatPlace` updates live when another page writes `cmux.agentPane.lastNewChatPlace`
//    (the `storage` event).
import { afterAll, afterEach, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;
let focused = false;
let visibility: DocumentVisibilityState = "hidden";
const store = new Map<string, string>();

let useSelectedChatPick: typeof import("../src/agent-session/acpmux/selectedChatPick").useSelectedChatPick;
let noteSelectedChat: typeof import("../src/agent-session/acpmux/selectedChatPick").noteSelectedChat;
let lastNewChatPlace: typeof import("../src/agent-session/acpmux/lastNewChatPlace").lastNewChatPlace;
let useLastNewChatPlace: typeof import("../src/agent-session/acpmux/lastNewChatPlace").useLastNewChatPlace;
let lastPick: typeof import("../src/agent-session/acpmux/lastPick").lastPick;
let newChatModeFor: typeof import("../src/agent-session/acpmux/newChatMode").newChatModeFor;
let resetNewChatModesForTests: typeof import("../src/agent-session/acpmux/newChatMode").resetNewChatModesForTests;

beforeAll(async () => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.defineProperty(dom.window.document, "hasFocus", {
    configurable: true,
    value: () => focused,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => visibility,
  });
  const localStorageMock = {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
    removeItem: (key: string) => void store.delete(key),
  };
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    StorageEvent: dom.window.StorageEvent,
    localStorage: localStorageMock,
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  host = dom.window.document.getElementById("root")!;
  ({ useSelectedChatPick, noteSelectedChat } = await import("../src/agent-session/acpmux/selectedChatPick"));
  ({ lastNewChatPlace, useLastNewChatPlace } = await import("../src/agent-session/acpmux/lastNewChatPlace"));
  ({ lastPick } = await import("../src/agent-session/acpmux/lastPick"));
  ({ newChatModeFor, resetNewChatModesForTests } = await import("../src/agent-session/acpmux/newChatMode"));
});

beforeEach(() => {
  store.clear();
  resetNewChatModesForTests();
  focused = false;
  visibility = "hidden";
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = undefined;
  }
  await settleReact();
  host.innerHTML = "";
});

afterAll(() => {
  for (const [key, entry] of saved) {
    if (entry.had) scope[key] = entry.value;
    else delete scope[key];
  }
  dom.window.close();
});

function ChatProbe({ chat, sessionId }: { chat: Parameters<typeof useSelectedChatPick>[0]; sessionId?: string }) {
  useSelectedChatPick(chat, sessionId);
  return null;
}

test("switching to a warm local workspace via sidebar (visible without focus) overrides prior Cloud place", async () => {
  // User was previously on a Cloud chat.
  noteSelectedChat({
    harness: "claude",
    model: "claude-opus-5-5",
    effort: "medium",
    mode: "bypassPermissions",
    folder: "/home/cmux/work/cmuxterm-hq-123456",
    place: { kind: "cloud" },
  });
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });

  // Warm local chat is mounted while hidden: must not overwrite Cloud yet.
  visibility = "hidden";
  focused = false;
  const localChat = {
    harness: "antigravity",
    model: "gemini-4-neon",
    effort: "medium",
    mode: "full-access",
    optionsLoaded: true,
    folder: "/Users/cmux/cmuxterm-hq/worktree",
    place: { kind: "local" as const },
  };
  await act(async () => {
    root = createRoot(host);
    root.render(<ChatProbe chat={localChat} sessionId="sess-local" />);
  });
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });

  // Switching to that workspace makes the WebView visible without keyboard focus.
  visibility = "visible";
  await act(async () => {
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  });
  expect(lastNewChatPlace()).toEqual({ kind: "local" });
  expect(lastPick("/Users/cmux/cmuxterm-hq/worktree")).toEqual({
    harness: "antigravity",
    model: "gemini-4-neon",
    effort: "medium",
  });
  expect(newChatModeFor("local", "antigravity")).toBe("full-access");
});

test("a cold local chat loading while already visible (unfocused) carries over place and loaded options", async () => {
  noteSelectedChat({
    harness: "claude",
    model: "claude-opus-5-5",
    effort: "medium",
    mode: "bypassPermissions",
    place: { kind: "cloud" },
  });

  // Cold workspace is already visible when its snapshot arrives (focus is on the sidebar).
  visibility = "visible";
  focused = false;
  await act(async () => {
    root = createRoot(host);
    root.render(
      <ChatProbe
        sessionId="sess-cold"
        chat={{
          harness: "antigravity",
          model: "gemini-4-neon",
          optionsLoaded: false,
          folder: "/Users/cmux/cmuxterm-hq/worktree",
          place: { kind: "local" },
        }}
      />,
    );
  });
  expect(lastNewChatPlace()).toEqual({ kind: "local" });
  expect(lastPick("/Users/cmux/cmuxterm-hq/worktree")).toEqual({
    harness: "antigravity",
    model: "gemini-4-neon",
  });

  // Config options and mode finish loading while still visible and unfocused.
  await act(async () => {
    root!.render(
      <ChatProbe
        sessionId="sess-cold"
        chat={{
          harness: "antigravity",
          model: "gemini-4-neon",
          effort: "medium",
          mode: "full-access",
          optionsLoaded: true,
          folder: "/Users/cmux/cmuxterm-hq/worktree",
          place: { kind: "local" },
        }}
      />,
    );
  });
  expect(lastPick("/Users/cmux/cmuxterm-hq/worktree")).toEqual({
    harness: "antigravity",
    model: "gemini-4-neon",
    effort: "medium",
  });
  expect(newChatModeFor("local", "antigravity")).toBe("full-access");
});

test("an unfocused visible sibling whose options already loaded does not overwrite a focused chat on background updates", async () => {
  visibility = "visible";
  focused = false;
  await act(async () => {
    root = createRoot(host);
    root.render(
      <ChatProbe
        sessionId="sess-unfocused"
        chat={{
          harness: "claude",
          model: "claude-opus-5-5",
          mode: "bypassPermissions",
          optionsLoaded: true,
          folder: "/a",
          place: { kind: "cloud" },
        }}
      />,
    );
  });
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });

  // Another sibling chat in the same workspace takes focus.
  noteSelectedChat({
    harness: "antigravity",
    model: "gemini-4-neon",
    effort: "medium",
    mode: "full-access",
    optionsLoaded: true,
    folder: "/b",
    place: { kind: "local" },
  });
  expect(lastNewChatPlace()).toEqual({ kind: "local" });

  // Unfocused sibling gets a background update (e.g. effort change): must not clobber local.
  await act(async () => {
    root!.render(
      <ChatProbe
        sessionId="sess-unfocused"
        chat={{
          harness: "claude",
          model: "claude-opus-5-5",
          effort: "high",
          mode: "bypassPermissions",
          optionsLoaded: true,
          folder: "/a",
          place: { kind: "cloud" },
        }}
      />,
    );
  });
  expect(lastNewChatPlace()).toEqual({ kind: "local" });
});

test("useLastNewChatPlace reacts to storage events from another workspace", async () => {
  store.set("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "cloud" }));
  let seen: ReturnType<typeof useLastNewChatPlace>;
  function PlaceProbe() {
    seen = useLastNewChatPlace();
    return null;
  }
  await act(async () => {
    root = createRoot(host);
    root.render(<PlaceProbe />);
  });
  expect(seen).toEqual({ kind: "cloud" });

  // Another pane writes local to localStorage and fires the browser storage event.
  store.set("cmux.agentPane.lastNewChatPlace", JSON.stringify({ kind: "local" }));
  await act(async () => {
    dom.window.dispatchEvent(
      new dom.window.StorageEvent("storage", {
        key: "cmux.agentPane.lastNewChatPlace",
        newValue: JSON.stringify({ kind: "local" }),
      }),
    );
  });
  expect(seen).toEqual({ kind: "local" });
});
