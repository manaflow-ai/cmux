// l10n-allow-file: test fixtures, not shipped UI.
// Cmd+N starts as the chat the person last sent in, not the one they are looking at (Austin 2026-12-01:
// "instead of cmd N doing it from the last selected workspace, maybe we just do the last used one
// instead ... for cloud and local stuff"):
// 1. Showing a chat's workspace (`visibilitychange`) or focusing it notes nothing; a send in it notes
//    its place, agent, model, level, mode and folder.
// 2. A send in another chat on the page notes nothing for this one.
// 3. A send notes the chat as it is then (options that loaded after it showed).
// 4. Only a send that went or was taken notes it: a kept prompt (false) or a refusal notes nothing.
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
let announceChatSent: typeof import("../src/agent-session/acpmux/selectedChatPick").announceChatSent;
let announcingSend: typeof import("../src/agent-session/acpmux/selectedChatPick").announcingSend;
let startedProjectChoices: typeof import("../src/agent-session/acpmux/newtab/startedProject").startedProjectChoices;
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
    dispatchEvent: dom.window.dispatchEvent.bind(dom.window),
    CustomEvent: dom.window.CustomEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  host = dom.window.document.getElementById("root")!;
  (dom.window as unknown as Record<string, unknown>).cmuxAcpmuxActions = { "newTab.remember": async () => undefined };
  ({ useSelectedChatPick, noteSelectedChat, announceChatSent, announcingSend } =
    await import("../src/agent-session/acpmux/selectedChatPick"));
  ({ startedProjectChoices } = await import("../src/agent-session/acpmux/newtab/startedProject"));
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

const LOCAL_FOLDER = "/Users/cmux/cmuxterm-hq/worktree";
const localChat = {
  harness: "antigravity",
  model: "gemini-4-neon",
  effort: "medium",
  mode: "full-access",
  optionsLoaded: true,
  folder: LOCAL_FOLDER,
  place: { kind: "local" as const },
};

function sentInCloudBefore() {
  noteSelectedChat({
    harness: "claude",
    model: "claude-opus-5-5",
    effort: "medium",
    mode: "bypassPermissions",
    folder: "/home/cmux/work/cmuxterm-hq-123456",
    place: { kind: "cloud" },
  });
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });
}

test("showing or focusing a chat's workspace leaves Cmd+N where the person last sent; a send moves it", async () => {
  sentInCloudBefore();
  await act(async () => {
    root = createRoot(host);
    root.render(<ChatProbe chat={localChat} sessionId="sess-local" />);
  });
  // Selecting the workspace from the sidebar shows it, then clicking into the chat focuses it.
  visibility = "visible";
  focused = true;
  await act(async () => {
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    dom.window.dispatchEvent(new dom.window.Event("focus"));
  });
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });
  expect(lastPick(LOCAL_FOLDER)).toBeUndefined();
  expect(startedProjectChoices(undefined)).toEqual([]);

  await act(async () => announceChatSent("sess-local"));
  expect(lastNewChatPlace()).toEqual({ kind: "local" });
  expect(lastPick(LOCAL_FOLDER)).toEqual({ harness: "antigravity", model: "gemini-4-neon", effort: "medium" });
  expect(newChatModeFor("local", "antigravity")).toBe("full-access");
  expect(startedProjectChoices(undefined)[0]).toBe(LOCAL_FOLDER);
});

test("a send in another chat on the page notes nothing for this one", async () => {
  sentInCloudBefore();
  visibility = "visible";
  focused = true;
  await act(async () => {
    root = createRoot(host);
    root.render(<ChatProbe chat={localChat} sessionId="sess-local" />);
  });
  await act(async () => announceChatSent("sess-other"));
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });
  expect(startedProjectChoices(undefined)).toEqual([]);
});

test("a send notes the chat as it is then, with options that loaded after it showed", async () => {
  visibility = "visible";
  await act(async () => {
    root = createRoot(host);
    root.render(
      <ChatProbe
        sessionId="sess-cold"
        chat={{ ...localChat, effort: undefined, mode: undefined, optionsLoaded: false }}
      />,
    );
  });
  await act(async () => {
    root!.render(<ChatProbe sessionId="sess-cold" chat={localChat} />);
  });
  expect(lastPick(LOCAL_FOLDER)).toBeUndefined();
  await act(async () => announceChatSent("sess-cold"));
  expect(lastPick(LOCAL_FOLDER)).toEqual({ harness: "antigravity", model: "gemini-4-neon", effort: "medium" });
  expect(newChatModeFor("local", "antigravity")).toBe("full-access");
});

test("a kept or refused send notes nothing; a taken or queued one notes the chat", async () => {
  sentInCloudBefore();
  visibility = "visible";
  await act(async () => {
    root = createRoot(host);
    root.render(<ChatProbe chat={localChat} sessionId="sess-local" />);
  });
  const chat = () => "sess-local";
  // No acpmux yet: the prompt stays in the composer.
  await act(async () => void announcingSend(chat, () => false)());
  // The host refused it.
  await act(async () => {
    await announcingSend(chat, () => Promise.reject(new Error("refused")))().catch(() => undefined);
  });
  // No started chat (a new chat's draft): nothing to note.
  await act(
    async () =>
      void announcingSend(
        () => undefined,
        () => true,
      )(),
  );
  expect(lastNewChatPlace()).toEqual({ kind: "cloud" });

  // Taken by the host.
  await act(async () => {
    await announcingSend(chat, () => Promise.resolve("taken"))();
  });
  expect(lastNewChatPlace()).toEqual({ kind: "local" });
  expect(startedProjectChoices(undefined)[0]).toBe(LOCAL_FOLDER);
});

test("a queued send (true) notes the chat at once", async () => {
  sentInCloudBefore();
  await act(async () => {
    root = createRoot(host);
    root.render(<ChatProbe chat={localChat} sessionId="sess-local" />);
  });
  await act(
    async () =>
      void announcingSend(
        () => "sess-local",
        () => true,
      )(),
  );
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
