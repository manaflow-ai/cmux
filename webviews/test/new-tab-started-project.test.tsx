// Leo 2026-10-21 (screenshot: New Tab chip read "leo-workspace · briefs/2026-10-20-gui-push", a folder only agents used): "we dont wanna have stuff constantly get clobbered by agents making
// projects and then the new workspace has to keep redoing the default... your recently PICKED AND
// STARTED CHAT... makes more sense". A folderless New Tab starts in the project of the chat last picked and started from a composer; agent/CLI/socket starts never move it. The newest chat's folder is only the fallback.
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat, session } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { EMPTY_OMNIBAR } = await importWithDom(() => import("../src/agent-session/acpmux/omnibar"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const HOME = "/Users/you";
const PICKED = "/Users/you/src/atlas";
const AGENT_FOLDER = "/Users/you/Projects/leo-workspace/briefs/2026-10-20-gui-push";
const minutesAgo = (minutes: number) => Date.now() - minutes * 60_000;
const theirs = session({ sessionId: "person", cwd: PICKED, updatedAt: minutesAgo(60) });
// Newer chats started by agents (a coordinator and its lanes).
const agents = [
  session({ sessionId: "lane-1", cwd: AGENT_FOLDER, updatedAt: minutesAgo(2) }),
  session({ sessionId: "lane-2", cwd: "/Users/you/Projects/checkouts/cmux/lane-2", updatedAt: minutesAgo(1) }),
];

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "NodeFilter",
  "Element",
  "MutationObserver",
  "getSelection",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
const stored = new Map<string, string>();
let root: Root | undefined;
let host: HTMLElement;
let window: JSDOM["window"];

beforeAll(() => {
  window = new JSDOM("<!doctype html><div id=root></div>").window;
  Object.assign(window, {
    // The folder menu's virtual list reads the window's frame clock.
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    NodeFilter: window.NodeFilter,
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    ...proseMirrorGlobals(window as unknown as Window & typeof globalThis),
    // All agent pages share one store per run (AgentPaneView.sharedDataStore).
    localStorage: {
      getItem: (key: string) => stored.get(key) ?? null,
      setItem: (key: string, value: string) => void stored.set(key, value),
      removeItem: (key: string) => void stored.delete(key),
    },
  });
  host = window.document.getElementById("root")!;
});

beforeEach(async () => {
  stored.clear();
  // New launch: the module's copy of Cloud's last pick is gone with the page's storage.
  (await import("../src/agent-session/acpmux/newtab/startedProject")).forgetAppCloudPickForTests();
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const noop = () => {};

/// The person's Enter on a New Tab page with `picked` as the project pick, via the page's real actions (screenActions). Returns what the app was told.
async function startChat(
  picked: string | undefined,
  options: { noProject?: boolean; startsHere?: boolean; start?: "started" | "refused" | "failed" } = {},
) {
  const { newTabScreenActions } = await import("../src/agent-session/acpmux/newtab/screenActions");
  const sent: [string, unknown][] = [];
  let starting: Promise<unknown> = Promise.resolve();
  const actions = newTabScreenActions({
    callNative: (method, params) => {
      sent.push([method, params]);
      if (method !== "chat.new") return Promise.resolve();
      // `chat.new` resolves to the started chat; none if the host refused; rejects if the daemon went away.
      const start = options.start ?? "started";
      starting =
        start === "failed"
          ? Promise.reject(new Error("daemon stopped"))
          : Promise.resolve(start === "started" ? "session-1" : undefined);
      return starting;
    },
    cwd: HOME,
    leave: noop,
    selectSession: noop,
    showAllChats: noop,
    runShell: noop,
    ...(options.startsHere === false ? { startsHere: () => false } : {}),
  });
  await Promise.resolve(
    actions.onAsk("claude", "fix the flaky upload test", picked, undefined, options.noProject),
  ).catch(() => undefined);
  // The start settles, and what follows it runs.
  await starting.catch(() => undefined);
  await Promise.resolve();
  return sent;
}

/// A fresh folderless New Tab page over `sessions`: its chip and the folder Enter asks in.
async function newTab(
  sessions: ReturnType<typeof session>[],
  fields: {
    knownProjects?: string[] | null;
    startedProject?: string;
    home?: string | undefined;
    cwd?: string;
    startCwd?: string;
  } = {},
) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  act(() => root?.unmount());
  root = createRoot(host);
  const calls: unknown[][] = [];
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={noChat(sessions)}
        omnibar={EMPTY_OMNIBAR}
        lastAgent="claude"
        home={HOME}
        {...fields}
        onAsk={(...args) => calls.push(args)}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
  // The composer's Markdown field (#26567): type via its handle once made, Return on its contenteditable.
  const field = host.querySelector<MarkdownFieldElement>(".nt-field")!;
  for (let turn = 0; turn < 200 && !(field.acpmuxMarkdownField && field.querySelector("[contenteditable]")); turn++)
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  await act(async () => {
    field.acpmuxMarkdownField!.focus();
    field.acpmuxMarkdownField!.type("fix the flaky upload test");
  });
  const editor = field.querySelector<HTMLElement>("[contenteditable]")!;
  const chip = host.querySelector(".nt-location")?.textContent ?? "";
  await act(async () =>
    editor.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true })),
  );
  return { chip, folder: calls[0]?.[2] };
}

test("a project the person picks and starts a chat in is the next New Tab's default", async () => {
  await startChat(PICKED);
  // A newer chat in another folder, with no composer send, does not take it.
  const page = await newTab([
    theirs,
    session({ sessionId: "other", cwd: "/Users/you/src/billing", updatedAt: minutesAgo(5) }),
  ]);
  expect(page.chip).toContain("atlas");
  expect(page.folder).toBe(PICKED);
});

async function openSshNewTab(
  callNative: Parameters<
    typeof import("../src/agent-session/acpmux/newtab/screenActions").newTabScreenActions
  >[0]["callNative"],
  onBrowseProject?: () => Promise<string>,
) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const { newTabScreenActions } = await import("../src/agent-session/acpmux/newtab/screenActions");
  const peer = "test-ssh";
  const recent = "/work/old-checkout";
  const snapshot = {
    ...noChat([session({ sessionId: "ssh-recent", host: peer, peer, cwd: recent })]),
    peers: [peer],
    peerKinds: { [peer]: "ssh" as const },
    peerConnected: { [peer]: true },
  };
  const actions = newTabScreenActions({
    callNative,
    cwd: HOME,
    leave: noop,
    selectSession: noop,
    showAllChats: noop,
    runShell: noop,
  });
  act(() => root?.unmount());
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={snapshot}
        omnibar={EMPTY_OMNIBAR}
        lastAgent="claude"
        home={HOME}
        {...(onBrowseProject ? { onBrowseProject } : {})}
        {...actions}
      />,
    ),
  );
  const machineButton = () =>
    host.querySelector<HTMLButtonElement>('.acpmux-location-picker[data-kind="computer"] button')!;
  await act(async () => machineButton().click());
  const choice = [...document.querySelectorAll<HTMLElement>('[role="option"]')].find((row) =>
    row.textContent?.startsWith(peer),
  );
  expect(choice).toBeDefined();
  await act(async () => choice!.click());
  const folderButton = host.querySelector<HTMLButtonElement>('.nt-location [aria-label="Folder"]')!;
  expect(folderButton.textContent).toContain("old-checkout");
  const field = host.querySelector<MarkdownFieldElement>(".nt-field")!;
  for (let turn = 0; turn < 200 && !(field.acpmuxMarkdownField && field.querySelector("[contenteditable]")); turn++)
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  const editable = field.querySelector("[contenteditable]")!;
  const typePrompt = (prompt: string) =>
    act(async () => {
      field.acpmuxMarkdownField!.focus();
      field.acpmuxMarkdownField!.type(prompt);
    });
  return { peer, recent, machineButton, folderButton, editable, typePrompt };
}

const pressEnter = (field: Element) =>
  act(async () =>
    field.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true })),
  );

function typeFolderPath(search: HTMLInputElement, value: string) {
  const setValue = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")!.set!;
  return act(async () => {
    setValue.call(search, value);
    search.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
}

test.each([
  ["clear the folder", undefined],
  ["pick an absolute path", "/work/current"],
] as const)("an SSH New Tab can %s and send to the same machine", async (_action, cwd) => {
  const starts: unknown[] = [];
  const { peer, machineButton, folderButton, editable, typePrompt } = await openSshNewTab(async (method, params) => {
    if (method === "chat.new") {
      starts.push(params);
      return "ssh-started";
    }
    return undefined;
  });
  await act(async () => folderButton.click());

  const search = document.querySelector<HTMLInputElement>(".acpmux-location-menu .acpmux-location-search")!;
  const suggestions = () => [...document.querySelectorAll('[role="option"]')].map((row) => row.textContent);
  await typeFolderPath(search, "~/unsupported");
  expect(suggestions()).not.toContain("~/unsupported");
  expect(document.querySelector(".acpmux-location-menu")?.textContent).toContain(
    "Use the folder’s full path, starting with /.",
  );
  await pressEnter(search);
  expect(folderButton.textContent).toContain("old-checkout");

  if (cwd) {
    await typeFolderPath(search, cwd);
    expect(suggestions()).toContain(cwd);
    await pressEnter(search);
    expect(folderButton.textContent).toContain("current");
  } else {
    const clear = [...document.querySelectorAll<HTMLButtonElement>(".acpmux-location-menu button")].find(
      (button) => button.textContent === "No folder",
    );
    expect(clear).toBeDefined();
    await act(async () => clear!.click());
    expect(folderButton.textContent).not.toContain("old-checkout");
  }
  expect(machineButton().textContent).toContain(peer);

  await typePrompt("check the working directory");
  await pressEnter(editable);
  expect(starts).toHaveLength(1);
  expect(starts[0]).toMatchObject({ harness: "claude", peer });
  if (cwd) expect(starts[0]).toHaveProperty("cwd", cwd);
  else expect(starts[0]).not.toHaveProperty("cwd");
});

test.each([
  ["remote.cwd_missing", "cwd", "This folder isn’t available on the selected machine."],
  ["remote.cwd_outside_roots", "cwd", "This folder is outside the folders this machine serves."],
  ["remote.cwd_missing", "additionalDirectories", undefined],
] as const)("an SSH New Tab handles %s for %s", async (reason, field, sentence) => {
  const { AcpmuxRpcError } = await import("../src/agent-session/acpmux/handoff/protocol");
  const starts: unknown[] = [];
  const messages: unknown[] = [];
  const technical = `${field} is refused by test-ssh`;
  let localBrowse = 0;
  const { peer, recent, machineButton, folderButton, editable, typePrompt } = await openSshNewTab(
    async (method, params) => {
      if (method === "chat.new") {
        starts.push(params);
        if (starts.length === 1)
          throw new AcpmuxRpcError({ code: -32602, message: technical, data: { reason, field } });
        return "ssh-recovered";
      }
      if (method === "chat.send") messages.push(params);
      return undefined;
    },
    async () => {
      localBrowse += 1;
      return "/local-folder";
    },
  );
  const draft = "check the working directory";
  await typePrompt(draft);
  await pressEnter(editable);

  expect(starts).toEqual([expect.objectContaining({ peer, cwd: recent })]);
  expect(messages).toHaveLength(0);
  const failure = host.querySelector(".acpmux-start-failure")!;
  expect(failure.querySelector("[data-error-detail]")?.textContent).toContain(technical);
  const chooseFolder = [...failure.querySelectorAll("button")].find(
    (button) => button.textContent === "Choose Folder…",
  );
  if (!sentence) {
    expect(chooseFolder).toBeUndefined();
    return;
  }
  expect(failure.querySelector('[role="alert"]')?.textContent).toBe(sentence);
  expect(chooseFolder).toBeDefined();
  await act(async () => chooseFolder!.click());
  const search = document.querySelector<HTMLInputElement>(".acpmux-location-menu .acpmux-location-search")!;
  expect(search).toBeTruthy();
  expect(localBrowse).toBe(0);
  expect(starts).toHaveLength(1);
  expect(editable.textContent).toBe(draft);

  await typeFolderPath(search, "/work/current");
  await pressEnter(search);
  expect(folderButton.textContent).toContain("current");
  expect(machineButton().textContent).toContain(peer);
  expect(host.querySelector(".acpmux-start-failure")).toBeNull();
  expect(starts).toHaveLength(1);
  await pressEnter(editable);
  expect(starts[1]).toMatchObject({ peer, cwd: "/work/current" });
  expect(messages).toEqual([expect.objectContaining({ text: draft, expectedSessionId: "ssh-recovered" })]);
});

// Lucas 2026-11-27: "if the user selects a folder (without even sending), that should be the new default on the
// next tab". A folder picked in the chip is the next New Tab's default before any send.
test("a folder the person picks in the chip, with no send, is the next New Tab's default", async () => {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  act(() => root?.unmount());
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={noChat([theirs, ...agents])}
        omnibar={EMPTY_OMNIBAR}
        lastAgent="claude"
        home={HOME}
        projects={[
          { cwd: PICKED, label: "atlas" },
          { cwd: "/Users/you/src/billing", label: "billing" },
        ]}
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>(".nt-location .acpmux-location-button")!.click());
  const option = [...window.document.querySelectorAll<HTMLElement>('[role="option"]')].find((row) =>
    row.textContent?.includes("billing"),
  );
  expect(option, "missing option billing").toBeDefined();
  await act(async () => option!.click());
  expect(stored.get("cmux.acpmux.newTab.startedProject.v1")).toBe("/Users/you/src/billing");
  // The next folderless New Tab starts there.
  const page = await newTab([theirs, ...agents]);
  expect(page.chip).toContain("billing");
  expect(page.folder).toBe("/Users/you/src/billing");
});

test("a folder picked on a page whose chats start on another machine never becomes this Mac's default", async () => {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  act(() => root?.unmount());
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <NewTabScreen
        snapshot={noChat([theirs, ...agents])}
        omnibar={EMPTY_OMNIBAR}
        lastAgent="claude"
        home={HOME}
        startsRemote
        projects={[
          { cwd: PICKED, label: "atlas" },
          { cwd: "/Users/you/src/billing", label: "billing" },
        ]}
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>(".nt-location .acpmux-location-button")!.click());
  const option = [...window.document.querySelectorAll<HTMLElement>('[role="option"]')].find((row) =>
    row.textContent?.includes("billing"),
  );
  expect(option, "missing option billing").toBeDefined();
  await act(async () => option!.click());
  expect(stored.has("cmux.acpmux.newTab.startedProject.v1")).toBe(false);
});

test("chats agents, the CLI or the socket start in another folder never change the default", async () => {
  await startChat(PICKED);
  // Agents' chats reach the page only as newer chat-list rows, never a composer send.
  const page = await newTab([theirs, ...agents]);
  expect(page.chip).not.toContain("gui-push");
  expect(page.chip).toContain("atlas");
  expect(page.folder).toBe(PICKED);
});

test("the app's copy names it after a relaunch, and this run's latest start wins over it", async () => {
  expect((await newTab([theirs, ...agents], { startedProject: PICKED })).folder).toBe(PICKED);
  await startChat("/Users/you/src/billing");
  expect((await newTab([theirs, ...agents], { startedProject: PICKED })).folder).toBe("/Users/you/src/billing");
});

test("the app is told the started project, and only for a chat started in a project on this Mac", async () => {
  const sent = await startChat(PICKED);
  expect(sent).toContainEqual(["newTab.remember", { started: PICKED }]);
  // No project, or a page on another machine: the default stays.
  stored.clear();
  const none = await startChat(undefined, { noProject: true });
  const remote = await startChat("/home/dev/api", { startsHere: false });
  expect(
    [...none, ...remote].some(([method, params]) => method === "newTab.remember" && "started" in (params as object)),
  ).toBe(false);
  // Nothing started in a project here: falls back to the newest chat's folder.
  expect((await newTab([theirs, ...agents])).folder).toBe("/Users/you/Projects/checkouts/cmux/lane-2");
});

test("with no started chat, or one whose folder the host no longer lists, the newest chat's folder is the default", async () => {
  expect((await newTab([theirs, ...agents])).folder).toBe("/Users/you/Projects/checkouts/cmux/lane-2");
  await startChat(PICKED);
  expect((await newTab([theirs, ...agents], { knownProjects: [AGENT_FOLDER] })).folder).toBe(AGENT_FOLDER);
});

test("the New Tab context's started project reaches the page, a relative or home folder never", async () => {
  const { newTabHost } = await import("../src/agent-session/acpmux/newTabModel");
  expect(newTabHost({ newTab: { startedProject: PICKED } })?.startedProject).toBe(PICKED);
  expect(newTabHost({ newTab: { startedProject: "briefs/2026-10-20-gui-push" } })?.startedProject).toBeUndefined();
  expect(newTabHost({ newTab: { startedProject: HOME } })?.startedProject).toBeUndefined();
});

// Codex review of #24274: a start the host refuses or that fails (daemon gone) creates no chat, so its folder never becomes the default.
test("a refused or failed chat start leaves the remembered project unchanged", async () => {
  await startChat(PICKED);
  for (const start of ["refused", "failed"] as const) {
    const sent = await startChat("/Users/you/src/billing", { start });
    expect(sent.some(([method, params]) => method === "newTab.remember" && "started" in (params as object))).toBe(
      false,
    );
    expect((await newTab([theirs, ...agents])).folder).toBe(PICKED);
  }
});

/// Classic New Tab page (Debug Settings `newTab.layout` "a"), folderless: its chip project and Enter's folder.
async function classicTab(fields: {
  home?: string;
  knownProjects?: string[] | null;
  startedProject?: string;
  cwd?: string;
}) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabPage } = await import("../src/agent-session/acpmux/NewTabPage");
  act(() => root?.unmount());
  root = createRoot(host);
  const asked: unknown[][] = [];
  await act(async () =>
    root!.render(
      <NewTabPage
        snapshot={noChat([theirs, ...agents])}
        initialKind="agent"
        {...fields}
        onSubmit={(...args) => void asked.push(args)}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
  const chip = host.querySelector(".acpmux-newtab-context .acpmux-project-button")?.textContent ?? "";
  const form = host.querySelector("form")!;
  await act(async () => form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true })));
  return { chip, folder: asked[0]?.[2] };
}

// Codex review of #24274: the classic page reads the same default, on this Mac only, while the host still lists it.
test("the classic New Tab page starts on the started project, else the newest listed chat folder", async () => {
  await startChat(PICKED);
  const page = await classicTab({ home: HOME, cwd: HOME });
  expect(page.chip).toContain("atlas");
  expect(page.folder).toBe(PICKED);
  // A started project the host no longer lists gives way to the newest listed chat folder.
  expect((await classicTab({ home: HOME, cwd: HOME, knownProjects: [AGENT_FOLDER] })).folder).toBe(AGENT_FOLDER);
  // The app's copy after a relaunch, when this run started nothing.
  stored.clear();
  expect((await classicTab({ home: HOME, startedProject: PICKED })).folder).toBe(PICKED);
});

test("a New Tab on another machine never starts in this Mac's started project", async () => {
  await startChat(PICKED);
  // Another machine's page has no `home` (NewTabPageMachine) or `startedProject` in its context.
  const classic = await classicTab({ cwd: "/home/dev" });
  expect(classic.chip).not.toContain("atlas");
  expect(classic.folder).toBe("/home/dev");
  const screen = await newTab([], { home: undefined });
  expect(screen.chip).not.toContain("atlas");
  expect(screen.folder).toBeUndefined();
});

// Codex review of #24274: a host project store that answered with no projects is not "not loaded yet": no chat folder or stored started project counts, on either page.
test("a project list that answered empty accepts no chat or started folder", async () => {
  const { firstProject, mostRecentProject } = await import("../src/agent-session/acpmux/sessionList");
  expect(firstProject([PICKED], HOME, null)).toBeUndefined();
  expect(mostRecentProject([theirs, ...agents], HOME, null)).toBeUndefined();
  // Not loaded yet (absent or empty): every folder counts.
  expect(firstProject([PICKED], HOME, [])).toBe(PICKED);
  expect(firstProject([PICKED], HOME)).toBe(PICKED);

  await startChat(PICKED);
  const screen = await newTab([theirs, ...agents], { knownProjects: null, startedProject: PICKED });
  expect(screen.chip).not.toContain("atlas");
  expect(screen.chip).not.toContain("lane-2");
  expect(screen.folder).toBeUndefined();
  const classic = await classicTab({ home: HOME, cwd: HOME, knownProjects: null, startedProject: PICKED });
  expect(classic.chip).not.toContain("atlas");
  expect(classic.folder).toBe(HOME);
});

// cmux#49610 (screenshot: composer read "tmp"): harness/script chats run in temp folders, and the newest of them set the next composer's folder. A temp folder is never a project: New Tabs start on the folder used last.
const SCRATCH = [
  session({ sessionId: "scratch-1", cwd: "/private/tmp", updatedAt: minutesAgo(1) }),
  session({ sessionId: "scratch-2", cwd: "/tmp/claude-501/run", updatedAt: minutesAgo(1) }),
  session({ sessionId: "scratch-3", cwd: "/private/var/folders/xy/T/job", updatedAt: minutesAgo(1) }),
];

test("a chat in a temporary folder never becomes the next New Tab's folder", async () => {
  const { isTemporaryFolder, mostRecentProject } = await import("../src/agent-session/acpmux/sessionList");
  for (const scratch of SCRATCH) expect(isTemporaryFolder(scratch.cwd)).toBe(true);
  expect(isTemporaryFolder("/Users/you/src/tmp")).toBe(false);
  expect(isTemporaryFolder("/tmpfiles")).toBe(false);
  // Newest chats are scratch: the newest project chat's folder is the fallback.
  expect(mostRecentProject([theirs, ...SCRATCH], HOME)).toBe(PICKED);

  // With nothing started from a composer, the page uses the newest project chat, not "tmp".
  const fallback = await newTab([theirs, ...SCRATCH]);
  expect(fallback.chip).not.toContain("tmp");
  expect(fallback.folder).toBe(PICKED);

  // A send from a /tmp composer leaves the folder used last as default.
  await startChat(PICKED);
  const sent = await startChat("/private/tmp");
  expect(sent.some(([method, params]) => method === "newTab.remember" && "started" in (params as object))).toBe(false);
  expect((await newTab([theirs, ...SCRATCH])).folder).toBe(PICKED);
  // So does a stale temp folder the app kept from before this fix.
  stored.clear();
  expect((await newTab([theirs, ...SCRATCH], { startedProject: "/private/tmp" })).folder).toBe(PICKED);
});

test("a New Tab opened beside a tab in a temporary folder starts on the folder used last", async () => {
  await startChat(PICKED);
  for (const cwd of ["/private/tmp", "/tmp/claude-501/run"]) {
    const page = await newTab([theirs, ...SCRATCH], { cwd });
    expect(page.chip).not.toContain("tmp");
    expect(page.chip).toContain("atlas");
    expect(page.folder).toBe(PICKED);
  }
  // The app's start folder beside a /tmp tab is that /tmp folder: it doesn't win either.
  const hosted = await newTab([theirs, ...SCRATCH], { cwd: "/private/tmp", startCwd: "/private/tmp" });
  expect(hosted.chip).toContain("atlas");
  expect(hosted.folder).toBe(PICKED);
  // A project start folder from the app still beats the folder used last.
  expect((await newTab([theirs, ...SCRATCH], { startCwd: "/Users/you/src/billing" })).chip).not.toContain("atlas");
  // With no folder used last, a /tmp folder stays the page's folder (a project can live there).
  stored.clear();
  const alone = await newTab([], { cwd: "/tmp/real/work/uploader", startCwd: "/tmp/real/work/uploader" });
  expect(alone.chip).toContain("uploader");
  await startChat(PICKED);
  // A real project folder the tab has stays the page's own.
  expect((await newTab([theirs, ...SCRATCH], { cwd: "/Users/you/src/billing" })).folder).toBe("/Users/you/src/billing");
  // The classic page too.
  const classic = await classicTab({ home: HOME, cwd: "/private/tmp" });
  expect(classic.chip).toContain("atlas");
  expect(classic.folder).toBe(PICKED);
});

test("classic New Tab: a second Add folder… while the host's panel is open asks nothing, and its pick lands", async () => {
  const { NewTabPage } = await import("../src/agent-session/acpmux/NewTabPage");
  let resolveBrowse!: (cwd: string | undefined) => void;
  let calls = 0;
  const browse = () => {
    calls += 1;
    return new Promise<string | undefined>((resolve) => (resolveBrowse = resolve));
  };
  act(() => root?.unmount());
  root = (await import("react-dom/client")).createRoot(host);
  await act(async () =>
    root!.render(
      <NewTabPage
        snapshot={noChat()}
        projects={[{ cwd: PICKED, label: "atlas" }]}
        onBrowseProject={browse}
        onSubmit={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    ),
  );
  const addFolder = async () => {
    const trigger = host.querySelector<HTMLButtonElement>(".acpmux-context-chip.acpmux-project-button")!;
    await act(async () => {
      trigger.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true }));
      trigger.click();
    });
    const option = [...document.querySelectorAll<HTMLElement>('[role="option"]')].find(
      (element) => element.textContent?.trim() === "Add folder…",
    );
    expect(option, "missing option Add folder…").toBeTruthy();
    await act(async () =>
      option!.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 })),
    );
    await act(async () => Promise.resolve());
  };

  await addFolder();
  expect(calls).toBe(1);
  expect(document.querySelector(".acpmux-add-project-palette")).toBeNull();
  await addFolder();
  expect(calls).toBe(1);
  await act(async () => resolveBrowse("/work/late"));
  expect(host.querySelector(".acpmux-project-button")?.textContent).toContain("late");
});

// cmux#51272 (screenshots: after Cmd-N the chip was a blank gap, then read "cmuxterm-hq"): a fresh page has no chat list until its daemon answers (`chatsPending`), and holds the chip's place nameless meanwhile. The project used last is known earlier: this run's copy (localStorage), the app's (`startedProject`), and folders kept this run. One the host no longer lists (a removed worktree) must not hide the others, on the first frame or when the project list lands later.
const GONE = "/Users/you/Projects/checkouts/cmux/lane-9";
const RECENT_KEY = "cmux.acpmux.newTab.recentFolders.v1";
const STARTED_KEY = "cmux.acpmux.newTab.startedProject.v1";

/// A Cmd-N page before its daemon listed chats: the chip on its first frame, then after the host's project list (`later`).
async function firstFrame(
  fields: { knownProjects?: string[] | null; startedProject?: string },
  later?: { knownProjects?: string[] | null },
) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const { resetRecentProjectForTests } = await import("../src/agent-session/acpmux/newtab/recentProject");
  resetRecentProjectForTests();
  act(() => root?.unmount());
  root = createRoot(host);
  const page = (props: typeof fields) => (
    <NewTabScreen
      snapshot={noChat([])}
      omnibar={EMPTY_OMNIBAR}
      lastAgent="claude"
      home={HOME}
      cwd={HOME}
      chatsPending
      {...props}
      onAsk={noop}
      onOpen={noop}
      onSearch={noop}
      onShell={noop}
      onJump={noop}
      onOpenSession={noop}
      onShowAll={noop}
    />
  );
  const read = () => ({
    pending: host.querySelector("[data-project-pending]") !== null,
    label: host.querySelector(".nt-location .acpmux-location-label")?.textContent ?? "",
  });
  await act(async () => root!.render(page(fields)));
  const first = read();
  if (!later) return { first };
  await act(async () => root!.render(page({ ...fields, ...later })));
  return { first, after: read() };
}

test("cmd-N: the app's started project names the folder on the first frame, never a blank chip", async () => {
  const { first } = await firstFrame({ startedProject: PICKED });
  expect(first.pending).toBe(false);
  expect(first.label).toContain("atlas");
});

test("cmd-N: this run's started project the host no longer lists gives way to the app's, not to a blank chip", async () => {
  stored.set(STARTED_KEY, GONE);
  const { first, after } = await firstFrame({ startedProject: PICKED }, { knownProjects: [PICKED, AGENT_FOLDER] });
  expect(first.pending).toBe(false);
  expect(after!.pending).toBe(false);
  expect(after!.label).toContain("atlas");
  // The host listed only the run's own (fresh) folder: it still names that one.
  stored.set(STARTED_KEY, AGENT_FOLDER);
  expect(
    (await firstFrame({ startedProject: PICKED }, { knownProjects: [PICKED, AGENT_FOLDER] })).after!.label,
  ).toContain("gui-push");
});

test("cmd-N: a kept recent folder the host no longer lists gives way to the next kept one, not to a blank chip", async () => {
  stored.set(RECENT_KEY, JSON.stringify([GONE, PICKED]));
  const { first, after } = await firstFrame({}, { knownProjects: [PICKED] });
  expect(first.pending).toBe(false);
  expect(after!.pending).toBe(false);
  expect(after!.label).toContain("atlas");
});

test("cmd-N: with nothing known the chip still holds its place (no layout shift) rather than guess", async () => {
  const { first } = await firstFrame({});
  expect(first.pending).toBe(true);
  // The label keeps its text (CSS-hidden), so the chip has width from the first frame.
  expect(first.label.length).toBeGreaterThan(0);
});

/// A New Tab with Cloud picked; Return starts Cloud (`onCloud`), and its folder grants (`onProjectPicked`).
async function cloudTab(
  sessions: ReturnType<typeof session>[],
  fields: { startedProject?: string; cloudStartedProject?: string; knownProjects?: string[] } = {},
  { offeredLate = false } = {},
) {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  act(() => root?.unmount());
  root = createRoot(host);
  const clouded: unknown[][] = [];
  const granted: string[] = [];
  // PaneBody passes onProjectPicked only while Cloud is offered: `offeredLate` mounts before that.
  const render = (offered: boolean) =>
    root!.render(
      <NewTabScreen
        snapshot={noChat(sessions)}
        omnibar={EMPTY_OMNIBAR}
        lastAgent="claude"
        home={HOME}
        {...fields}
        // PICKED is a clone of a GitHub repository: Cloud still starts in it as itself.
        projects={[{ cwd: PICKED, label: "atlas", repo: { root: PICKED, name: "atlas", github: "acme/atlas" } }]}
        environments
        runMode={{ mode: "cloud", onMode: noop }}
        onCloud={(...args: unknown[]) => (clouded.push(args), true)}
        onProjectPicked={offered ? (cwd: string) => void granted.push(cwd) : undefined}
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    );
  await act(async () => render(!offeredLate));
  if (offeredLate) {
    expect(granted).toEqual([]);
    await act(async () => render(true));
  }
  const field = host.querySelector<MarkdownFieldElement>(".nt-field")!;
  for (let turn = 0; turn < 200 && !(field.acpmuxMarkdownField && field.querySelector("[contenteditable]")); turn++)
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  await act(async () => {
    field.acpmuxMarkdownField!.focus();
    field.acpmuxMarkdownField!.type("fix the flaky upload test");
  });
  const editor = field.querySelector<HTMLElement>("[contenteditable]")!;
  const chip = host.querySelector(".nt-location")?.textContent ?? "";
  await act(async () =>
    editor.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true })),
  );
  return { chip, folder: clouded[0]?.[2], granted };
}

test("with Cloud picked, a New Tab starts in the folder the person last picked, as itself, never its GitHub repository or No folder (cmux#53226)", async () => {
  await startChat(PICKED);
  const page = await cloudTab([theirs, ...agents]);
  // Before: the chip named acme/atlas (the folder's origin), or No folder if none.
  expect(page.chip).toContain("atlas");
  expect(page.chip).not.toContain("acme/atlas");
  expect(page.folder).toBe(PICKED);
  // The host grants it, so Cloud can copy it to the machine.
  expect(page.granted).toContain(PICKED);
});

test("Cloud comes back to its own last pick: a repository started on Cloud is the next Cloud New Tab's default (cmux#53226)", async () => {
  await startChat(PICKED);
  const { rememberCloudPick } = await import("../src/agent-session/acpmux/newtab/startedProject");
  rememberCloudPick("github:acme/api");
  const page = await cloudTab([theirs]);
  expect(page.chip).toContain("acme/api");
  expect(page.folder).toBe("github:acme/api");
});

test("a remembered Cloud folder the host no longer lists gives way to the folder last started, never a missing folder (cmux#53226)", async () => {
  await startChat(PICKED);
  const { rememberCloudPick } = await import("../src/agent-session/acpmux/newtab/startedProject");
  rememberCloudPick("/Users/dev/removed-project");
  const page = await cloudTab([theirs], { knownProjects: [PICKED] });
  expect(page.folder).toBe(PICKED);
  expect(page.granted).not.toContain("/Users/dev/removed-project");
});

test("a Cloud offered after the New Tab mounts still grants the default folder, so the start can copy it (cmux#53226)", async () => {
  await startChat(PICKED);
  const page = await cloudTab([theirs], {}, { offeredLate: true });
  expect(page.granted).toContain(PICKED);
  expect(page.folder).toBe(PICKED);
});

// Chief relaying the person (2026-11-25): with Where = Cloud the chip must name the last Cloud chat's folder, kept per mode across launches; This Mac keeps its own. Before, Cloud's memory was page storage, lost on relaunch, so Cloud fell back to This Mac's folder.
test("after a relaunch, Cloud's New Tab starts where the last Cloud chat did, not in This Mac's last folder (cmux#53226)", async () => {
  const { forgetAppCloudPickForTests } = await import("../src/agent-session/acpmux/newtab/startedProject");
  const posted: unknown[] = [];
  (
    window as unknown as { cmuxAcpmuxActions?: Record<string, (params: unknown) => Promise<unknown>> }
  ).cmuxAcpmuxActions = {
    "newTab.remember": async (params) => void posted.push(params),
  };
  try {
    // This run: a Cloud chat starts in a repository; the app is told, to keep it across launches.
    const first = await cloudTab([theirs], { cloudStartedProject: "github:acme/api" });
    expect(first.folder).toBe("github:acme/api");
    expect(posted).toContainEqual({ cloudStarted: "github:acme/api" });
    // Relaunch: page storage and this run's copy are gone; the app's copy names Cloud's last pick, and `startedProject` stays This Mac's.
    stored.clear();
    forgetAppCloudPickForTests();
    const page = await cloudTab([theirs], { startedProject: PICKED, cloudStartedProject: "github:acme/api" });
    expect(page.chip).toContain("acme/api");
    expect(page.folder).toBe("github:acme/api");
    expect(stored.get(STARTED_KEY)).toBeUndefined();
  } finally {
    delete (window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
    forgetAppCloudPickForTests();
  }
});

// Tagged build: picking Cloud showed Cloud's last repository, then picking This Mac again showed No folder (a Cloud folder would have stayed on This Mac's chip).
test("Cloud and back: This Mac's chip comes back to This Mac's own last folder, not Cloud's pick or No folder (cmux#53226)", async () => {
  const { createRoot } = await import("react-dom/client");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  type Mode = "persistent" | "cloud";
  act(() => root?.unmount());
  root = createRoot(host);
  const render = (mode: Mode) =>
    root!.render(
      <NewTabScreen
        snapshot={noChat([theirs])}
        omnibar={EMPTY_OMNIBAR}
        lastAgent="claude"
        home={HOME}
        startedProject={PICKED}
        cloudStartedProject="github:acme/api"
        projects={[{ cwd: PICKED, label: "atlas", repo: { root: PICKED, name: "atlas", github: "acme/atlas" } }]}
        environments
        runMode={{ mode, onMode: (next: string) => render(next as Mode) }}
        onCloud={() => true}
        onProjectPicked={noop}
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    );
  await act(async () => render("persistent"));
  const chip = () => host.querySelector('[aria-label="Folder"]')?.textContent ?? "";
  const where = async (name: string) => {
    await act(async () =>
      host.querySelector<HTMLElement>('.acpmux-location-picker[data-kind="computer"] button')!.click(),
    );
    const item = [...document.querySelectorAll<HTMLElement>(".acpmux-env-popover [role=option]")].find((option) =>
      option.textContent?.startsWith(name),
    );
    await act(async () => item!.click());
  };
  expect(chip()).toContain("atlas");
  await where("Cloud");
  expect(chip()).toContain("acme/api");
  // Before: No folder.
  await where("This Mac");
  expect(chip()).toContain("atlas");
  expect(chip()).not.toContain("acme/api");
  // Twice over, the same.
  await where("Cloud");
  expect(chip()).toContain("acme/api");
  await where("This Mac");
  expect(chip()).toContain("atlas");
});

test("after a relaunch, a remembered Cloud folder of this Mac is the default and is granted again (cmux#53226)", async () => {
  const { forgetAppCloudPickForTests } = await import("../src/agent-session/acpmux/newtab/startedProject");
  forgetAppCloudPickForTests();
  const BILLING = "/Users/you/src/billing";
  const page = await cloudTab([theirs], {
    startedProject: PICKED,
    cloudStartedProject: BILLING,
    knownProjects: [PICKED, BILLING],
  });
  expect(page.chip).toContain("billing");
  expect(page.folder).toBe(BILLING);
  expect(page.granted).toContain(BILLING);
  forgetAppCloudPickForTests();
});

test("the New Tab context's Cloud pick reaches the page: a folder or a GitHub repository, a relative path never", async () => {
  const { newTabHost } = await import("../src/agent-session/acpmux/newTabModel");
  expect(newTabHost({ newTab: { cloudStartedProject: "github:acme/api" } })?.cloudStartedProject).toBe(
    "github:acme/api",
  );
  expect(newTabHost({ newTab: { cloudStartedProject: PICKED } })?.cloudStartedProject).toBe(PICKED);
  expect(newTabHost({ newTab: { cloudStartedProject: "acme/api" } })?.cloudStartedProject).toBeUndefined();
  expect(newTabHost({ newTab: { cloudStartedProject: HOME } })?.cloudStartedProject).toBeUndefined();
});

test("the app's Cloud pick seeds this run's copy, so a chat restored after a relaunch (no New Tab context) reads it", async () => {
  const { cloudPickChoices, forgetAppCloudPickForTests } =
    await import("../src/agent-session/acpmux/newtab/startedProject");
  // The prewarmed spare page had the context; a restored chat's page (another module instance) has none.
  expect(cloudPickChoices("github:acme/api")).toEqual(["github:acme/api"]);
  forgetAppCloudPickForTests();
  expect(cloudPickChoices()).toEqual(["github:acme/api"]);
  // This run's own start wins over the app's older copy.
  stored.set("cmux.acpmux.newTab.cloudPick.v1", "github:acme/web");
  expect(cloudPickChoices("github:acme/api")).toEqual(["github:acme/web", "github:acme/api"]);
});

// Tagged build: a new chat's composer (no New Tab context or storage) showed No folder on Cloud after a relaunch. The page asks the app for Cloud's last pick once.
test("a chat page with no New Tab context asks the app for Cloud's last pick, and a pick made here wins (cmux#53226)", async () => {
  const { askAppCloudPick, cloudPickChoices, rememberCloudPick, forgetAppCloudPickForTests } =
    await import("../src/agent-session/acpmux/newtab/startedProject");
  forgetAppCloudPickForTests();
  const asked: string[] = [];
  const app = async (method: string) => (asked.push(method), { cloudStarted: "github:acme/api" });
  expect(cloudPickChoices()).toEqual([]);
  let answers = 0;
  askAppCloudPick(app, () => answers++);
  askAppCloudPick(app, () => answers++);
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  expect(asked).toEqual(["newTab.cloudPick"]);
  // The page hears the answer, so a chat already on Cloud takes it.
  expect(answers).toBe(1);
  expect(cloudPickChoices()).toEqual(["github:acme/api"]);
  // A pick this page made before the answer stays.
  forgetAppCloudPickForTests();
  stored.clear();
  askAppCloudPick(app);
  rememberCloudPick("github:acme/web");
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  expect(cloudPickChoices()).toEqual(["github:acme/web"]);
  // An older app build that doesn't know the call leaves the page as it was.
  forgetAppCloudPickForTests();
  stored.clear();
  askAppCloudPick(async () => Promise.reject(new Error("unsupported")));
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  expect(cloudPickChoices()).toEqual([]);
});

// A chat start settling after a newer folder pick (another page, mid-start) leaves the newer pick as the next New Tab's default.
test("a slow chat start never overwrites a folder picked after its send", async () => {
  const { rememberStartedProject, rememberedStartedProject } =
    await import("../src/agent-session/acpmux/newtab/startedProject");
  const post = () => Promise.resolve();
  const sentAt = Date.now() - 1_000;
  rememberStartedProject("/Users/you/src/billing", post);
  rememberStartedProject(PICKED, post, sentAt);
  expect(rememberedStartedProject()).toBe("/Users/you/src/billing");
  // A start sent after the pick still writes its folder.
  rememberStartedProject(PICKED, post, Date.now() + 1);
  expect(rememberedStartedProject()).toBe(PICKED);
});
