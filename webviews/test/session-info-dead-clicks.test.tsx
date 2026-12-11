// l10n-allow-file: test fixture names, commands and titles, not shipped UI.
// No dead clicks in Session Info or the tray above the composer (Leo 2026-10-21, on the Subagents
// card's row of icons: "CLICKING ON THESE DOESN'T DO ANYTHING"). Both are drawn with a rich
// fixture (the gallery's busy chat: every section, seventeen running subagents and chats, ninety-four
// ended), every handler a spy, and then every element that looks clickable is clicked, folds and
// lists opening as it goes, until none is left:
// - an enabled button or role=button must call a handler or change what the page shows (a fold
//   opens, a menu opens, a list grows); a link must go somewhere (an http(s) href);
// - a chevron (`disclosure.*`) is drawn only inside something that clicks;
// - a disabled button never takes a hover background (a rule's `:hover` that would match it), so
//   what cannot be clicked never looks as if it could.
// A background task's row opens its terminal in a chat on this Mac or a Cloud chat (on its machine);
// a peer's (SSH) chat's has none, so the row shows the Bash call that started it, or, with no call
// to show, is not a button at all and says why (cmux#24116's audit).
// Every section in view (`setSessionInfoMore(true)`): the panel's compact default view is
// session-info-compact-default.test.tsx's.
import { afterAll, expect, setSystemTime, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  Node: dom.window.Node,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|Keyboard|Mouse|Focus|Event)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// One fixed clock: a running row's time then never ticks, so a click that changes nothing never
// passes for one that redrew the page.
setSystemTime(new Date("2026-10-21T12:00:00Z"));

const { act, createElement } = await import("react");
const { createRoot } = await import("react-dom/client");
const { setPaneLanguage, translatorFor } = await import("../src/agent-session/acpmux/i18n");
const { SessionInfo } = await import("../src/agent-session/acpmux/session-info/SessionInfo");
const { resetSessionInfoState, setSessionInfoMore } =
  await import("../src/agent-session/acpmux/session-info/sessionInfoState");
const { SubagentTray } = await import("../src/agent-session/acpmux/subagents/SubagentTray");
const { openCommand } = await import("../src/agent-session/acpmux/processTerminal");
const gallery = (await import("../src/agent-session/acpmux/session-info/SessionInfo.gallery")).default;
type SessionInfoProps = import("react").ComponentProps<typeof SessionInfo>;
type TrayItem = import("../src/agent-session/acpmux/subagents/runningTray").TrayItem;
type Subagent = import("../src/agent-session/acpmux/subagents/subagentFold").Subagent;
type AcpmuxRow = import("../src/agent-session/acpmux/model").AcpmuxRow;

afterAll(async () => {
  setSystemTime();
  setPaneLanguage("en");
  await teardownDom(saved, { window: dom.window, scope });
});
setPaneLanguage("en");

// The styles Session Info and the tray draw with, for the hover check.
const acpmux = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
for (const file of [
  "summary/summary.css",
  "session-info/sessionInfo.css",
  "subagents/subagents.css",
  // SubagentTray.tsx imports it: the crown header's stretched button and its pass-through chevron.
  "subagents/crownHat.css",
]) {
  const style = dom.window.document.createElement("style");
  style.textContent = readFileSync(path.join(acpmux, file), "utf8");
  dom.window.document.head.append(style);
}

// The host's bridge (native.ts `postNative`): a row that asks the app for something (a command's
// terminal) reaches it, which counts as doing something. `terminalOpens` is the host's answer to
// `chat.processTerminal` (false: a chat it cannot read the processes of).
const native: string[] = [];
let terminalOpens = true;
(dom.window as unknown as { webkit: unknown }).webkit = {
  messageHandlers: {
    agentSession: {
      postMessage: (message: { method: string }) => {
        native.push(message.method);
        return { ok: true, value: { opened: message.method === "chat.processTerminal" ? terminalOpens : true } };
      },
    },
  },
};

/// A fresh place to draw into.
function mount(): HTMLElement {
  // A view tall enough for every row of the fixture: a long list mounts the rows in view and its
  // overscan (WindowedRows.tsx; session-info-windowed-rows-renders.test.tsx counts that window), and
  // jsdom, which has no layout, cannot scroll to the rest. Every line has to be there to be clicked.
  Object.defineProperty(dom.window, "innerHeight", { configurable: true, value: 8_000 });
  const container = dom.window.document.createElement("main");
  dom.window.document.body.replaceChildren(container);
  return container;
}

/// Every function prop a spy that names itself in `calls`, so a click that reaches a handler shows.
function spied<P extends object>(props: P, calls: string[]): P {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(props))
    out[key] =
      typeof value === "function"
        ? () => {
            calls.push(key);
            return key.startsWith("stop") || key === "onStopProcess" ? Promise.resolve() : undefined;
          }
        : key === "remoteControl" && value
          ? { ...(value as object), set: () => calls.push("remoteControl.set") }
          : value;
  return out as P;
}

const CLICKABLE = 'button:not(:disabled), [role="button"]:not([aria-disabled="true"]), a[href], [role="link"]';

/// What names an element in a failure: its tag, classes, label and text.
function describe(element: Element): string {
  const label = element.getAttribute("aria-label");
  const text = (element.textContent ?? "").replace(/\s+/g, " ").trim().slice(0, 60);
  return `<${element.tagName.toLowerCase()} class="${element.getAttribute("class") ?? ""}"${label ? ` aria-label="${label}"` : ""}> ${text}`;
}

const settle = () => act(async () => new Promise<void>((resolve) => setTimeout(resolve, 0)));

/// Clicks every clickable element in `container` (and what opening folds and lists adds), and
/// returns the ones whose click did nothing.
async function deadClicks(container: HTMLElement, calls: string[]): Promise<{ dead: string[]; clicked: number }> {
  const tried = new Set<string>();
  const dead: string[] = [];
  const closes = (element: Element) => element.getAttribute("aria-expanded") === "true";
  // Everything but what closes, round by round as folds and lists open; then what closes them.
  for (let round = 0; round < 10; round += 1) {
    const last = round === 9;
    // A section's six-dot handle drags (or moves with Up and Down Arrow); a click is not its use, and
    // session-info-section-order.test.tsx covers it.
    const fresh = [...container.querySelectorAll<HTMLElement>(CLICKABLE)].filter(
      (element) =>
        !element.matches(".acpmux-session-info-section__handle") &&
        !tried.has(describe(element)) &&
        (last || !closes(element)),
    );
    if (fresh.length === 0 && !last) {
      round = 8;
      continue;
    }
    for (const element of fresh) {
      const name = describe(element);
      if (tried.has(name) || !element.isConnected) continue;
      tried.add(name);
      if (element instanceof dom.window.HTMLAnchorElement) {
        const href = element.getAttribute("href") ?? "";
        if (!/^https?:\/\//.test(href)) dead.push(`${name} (href ${href})`);
        continue;
      }
      const before = calls.length + native.length;
      const page = dom.window.document.body.innerHTML;
      await act(async () => element.click());
      await settle();
      if (calls.length + native.length === before && dom.window.document.body.innerHTML === page) dead.push(name);
      // A menu it opened closes again, so it covers nothing that comes after.
      const menu = dom.window.document.querySelector('[role="menu"]');
      if (menu) {
        await act(async () => {
          menu.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
        });
        await settle();
      }
    }
  }
  return { dead, clicked: tried.size };
}

/// A chevron a press passes through (`pointer-events: none`) onto the control beside it: the crown
/// header's trailing chevron sits over its bar's stretched head button (crownHat.css), so a click on it
/// toggles the tray.
function passesToSibling(icon: Element): boolean {
  const none = (node: Element) => dom.window.getComputedStyle(node).pointerEvents === "none";
  if (!none(icon)) return false;
  // `pointer-events` inherits: the element that sets it is the outermost one that has it.
  let node = icon;
  while (node.parentElement && none(node.parentElement)) node = node.parentElement;
  const parent = node.parentElement;
  return !!parent && [...parent.children].some((sibling) => sibling !== node && sibling.matches(CLICKABLE));
}

/// Chevrons drawn outside anything that clicks.
const loneChevrons = (container: HTMLElement) =>
  [...container.querySelectorAll('[data-icon^="disclosure."]')]
    .filter((icon) => !icon.closest(CLICKABLE) && !passesToSibling(icon))
    .map((icon) => describe(icon.parentElement ?? icon));

/// Disabled buttons a `:hover` rule would still light up.
function hoverOnDisabled(container: HTMLElement): string[] {
  const out: string[] = [];
  const disabled = [...container.querySelectorAll("button:disabled")];
  for (const sheet of dom.window.document.styleSheets)
    for (const rule of sheet.cssRules) {
      if (!(rule instanceof dom.window.CSSStyleRule) || !/background|color/.test(rule.style.cssText)) continue;
      for (const part of rule.selectorText.split(",")) {
        if (!part.includes(":hover") || /:not\(:disabled\)|:enabled/.test(part)) continue;
        const base = part.replaceAll(":hover", "").trim();
        let matched: Element[] = [];
        try {
          matched = disabled.filter((element) => element.matches(base));
        } catch {
          continue; // a selector jsdom cannot match
        }
        for (const element of matched) out.push(`${part.trim()} lights ${describe(element)}`);
      }
    }
  return out;
}

test("every clickable thing in Session Info does something, and nothing else looks clickable", async () => {
  resetSessionInfoState();
  setSessionInfoMore(true);
  const container = mount();
  const calls: string[] = [];
  // The pane's own Show more (opened above), so its row is a live toggle here.
  const busy = { ...(gallery.variants["subagents-busy"]!.props as SessionInfoProps), more: undefined };
  const props = spied<SessionInfoProps>(busy, calls);
  const root = createRoot(container);
  await act(async () => root.render(createElement(SessionInfo, props)));
  await settle();
  // The fixture reaches every section, Subagents with its Show more and its ended row.
  const sections = [...container.querySelectorAll("section[data-section]")].map((section) =>
    section.getAttribute("data-section"),
  );
  for (const id of ["environment", "context", "connectors", "changes", "subagents", "tasks", "outputs"])
    expect(sections).toContain(id);
  // The dev servers head Background tasks (SessionInfo.tsx RAIL_LAYOUT).
  expect(container.querySelector('section[data-section="tasks"] [data-kind="server"]')).not.toBeNull();
  expect(container.querySelector(".acpmux-session-info-subagents__more")).not.toBeNull();
  expect(container.querySelector(".acpmux-session-info-subagents__ended")).not.toBeNull();
  expect(loneChevrons(container)).toEqual([]);
  const { dead, clicked } = await deadClicks(container, calls);
  expect(dead).toEqual([]);
  // The folds opened as it went: every ended subagent's line was clicked too.
  expect(clicked).toBeGreaterThan(150);
  for (const handler of ["onOpenSubagent", "onOpenSession", "onOpenUrl", "onStopProcess"])
    expect(calls).toContain(handler);
  // A background task's row opens its terminal through the host.
  expect(native).toContain("chat.processTerminal");
  expect(loneChevrons(container)).toEqual([]);
  expect(hoverOnDisabled(container)).toEqual([]);
  await act(async () => root.unmount());
});

const started = Date.now();
const agent = (index: number, fields: Partial<Subagent> = {}): Subagent => ({
  id: `tray-${index}`,
  parent: null,
  name: `Lane ${index}`,
  task: `Land piece ${index}`,
  state: "running",
  startedAt: started - (index + 1) * 60_000,
  action: "Reading SubagentTray.tsx",
  ...fields,
});

// The shipped header is one plain line of words (#56287; Leo, 2026-11-25: "like claude code just has this
// and they tuck it at the very bottom of the transcript after the latest message"); the kinds header,
// still an experiment arm, draws one icon per subagent and chat (#49824). Both are swept.
for (const foldHeadLook of [undefined, "kinds"] as const)
  test(`every line of the tray, and its header, does something (${foldHeadLook ?? "the default line"} header)`, async () => {
    const container = mount();
    const calls: string[] = [];
    const items: TrayItem[] = [
      { kind: "agent", id: "tray-0", agent: agent(0), depth: 0 },
      { kind: "agent", id: "tray-1", agent: agent(1, { parent: "tray-0" }), depth: 1 },
      {
        kind: "command",
        id: "cmd",
        command: { id: "cmd", command: "bun run dev", state: "running", startedAt: started - 30_000, processId: "p/1" },
      },
      {
        kind: "session",
        id: "lane-a",
        session: { sessionId: "lane-a", title: "summary-panel", state: "running", createdAt: started - 300_000 },
      },
      {
        kind: "session",
        id: "lane-b",
        session: { sessionId: "lane-b", title: "priority-view", state: "running", createdAt: started - 200_000 },
      },
    ];
    const props = spied(
      {
        items,
        working: true,
        waiting: new Set<string>(),
        onOpen: () => undefined,
        onOpenCommand: () => undefined,
        onOpenSession: () => undefined,
        stop: async () => undefined,
        stopProcess: async () => undefined,
        foldHeadLook,
      },
      calls,
    );
    const root = createRoot(container);
    await act(async () => root.render(createElement(SubagentTray, props)));
    await settle();
    // Five items start folded to the header; clicking it opens them, and then each line is clicked.
    expect(loneChevrons(container)).toEqual([]);
    // Folded, the header draws one icon per subagent and chat, and a click on one opens it (HatFaces.tsx,
    // #49824): the two chats' icons are there to click.
    const sessionFaces = [...container.querySelectorAll(".acpmux-hat-face")].filter((face) =>
      /^(summary-panel|priority-view),/.test(face.getAttribute("aria-label") ?? ""),
    );
    const faces = foldHeadLook === "kinds" ? 2 : 0;
    expect(sessionFaces).toHaveLength(faces);
    const { dead } = await deadClicks(container, calls);
    expect(dead).toEqual([]);
    for (const handler of ["onOpen", "onOpenCommand", "onOpenSession"]) expect(calls).toContain(handler);
    // Folded, the header names what runs; open, it reads the counts (#33104), so the sweep sees it as a
    // second control and its last round, the one that clicks what closes, folds the tray again. Open it
    // to reach the lines' menus.
    const head = container.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
    if (head.getAttribute("aria-expanded") !== "true") await act(async () => head.click());
    // A line's Stop is in its context menu (#28533), and each one there does something too.
    for (const name of ["Land piece 0", "bun run dev"]) {
      const line = [...container.querySelectorAll<HTMLElement>(".acpmux-agent-line")].find((each) =>
        each.textContent?.includes(name),
      )!;
      await act(async () => {
        line
          .querySelector(".acpmux-agent-line__button")!
          .dispatchEvent(new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true }));
        await Promise.resolve();
      });
      const item = dom.window.document.body.querySelector<HTMLButtonElement>('[role="menu"] [role="menuitem"]')!;
      await act(async () => item.click());
    }
    for (const handler of ["stop", "stopProcess"]) expect(calls).toContain(handler);
    // The session lines open their session (App.tsx `openOfferChat`), never nothing, and so do their
    // icons in the folded header: two lines, and two icons where the header draws them.
    expect(calls.filter((call) => call === "onOpenSession")).toHaveLength(2 + faces);
    expect(hoverOnDisabled(container)).toEqual([]);
    await act(async () => root.unmount());
  });

test("a line that cannot open (no handler) is disabled and never lights on hover", async () => {
  resetSessionInfoState();
  setSessionInfoMore(true);
  const container = mount();
  const agents: Subagent[] = [agent(0), agent(1, { state: "completed", endedAt: started })];
  const root = createRoot(container);
  await act(async () => root.render(createElement(SessionInfo, { agents })));
  await settle();
  const lines = [...container.querySelectorAll<HTMLButtonElement>("button.acpmux-agent-line__button")];
  expect(lines.length).toBeGreaterThan(0);
  for (const line of lines) expect(line.disabled).toBe(true);
  expect(hoverOnDisabled(container)).toEqual([]);
  await act(async () => root.unmount());
});

// A chat with two background commands: `pytest`, whose Bash call is in the transcript, and
// `cargo watch`, whose call is not loaded.
const bashRow: AcpmuxRow = {
  id: "row-bash",
  version: 1,
  at: 1,
  kind: "activity",
  items: [
    { kind: "tool", text: "", tool: { id: "call-pytest", title: "pytest -x", kind: "execute", status: "pending" } },
  ],
};
const taskProcesses = [
  { id: "s/1", toolCallId: "call-pytest", command: "pytest -x", startedAt: started - 60_000, state: "running" },
  { id: "s/2", toolCallId: "call-unloaded", command: "cargo watch", startedAt: started - 30_000, state: "running" },
];

/// Session Info of a chat whose summary is `place`, its Background tasks open; the rows by command.
async function tasksOf(place: Partial<NonNullable<SessionInfoProps["summary"]>>, calls: string[]) {
  resetSessionInfoState();
  setSessionInfoMore(true);
  const container = mount();
  const root = createRoot(container);
  const props = spied<SessionInfoProps>(
    {
      summary: { sessionId: "chat-1", cwd: "/w", ...place },
      rows: [bashRow],
      processes: taskProcesses,
      listed: true,
      onStopProcess: async () => undefined,
      onShowCall: () => true,
    },
    calls,
  );
  await act(async () => root.render(createElement(SessionInfo, props)));
  await settle();
  const row = (command: string) =>
    [...container.querySelectorAll<HTMLButtonElement>("button.acpmux-session-info-task__open")].find((button) =>
      button.textContent?.includes(command),
    )!;
  return { container, root, row };
}

for (const [label, place] of [["an SSH peer's", { peer: "huge-blue", host: "huge-blue" }]] as const)
  test(`${label} chat's background task row shows its Bash call, or is not clickable and says why`, async () => {
    const calls: string[] = [];
    native.length = 0;
    const { container, root, row } = await tasksOf(place, calls);
    // No terminal can open there: the row shows the call that started it, without asking the host.
    const pytest = row("pytest -x");
    expect(pytest.disabled).toBe(false);
    await act(async () => pytest.click());
    await settle();
    expect(calls).toContain("onShowCall");
    expect(native).not.toContain("chat.processTerminal");
    // A command whose call is not loaded has nothing to open: not a button, and it says why.
    const cargo = row("cargo watch");
    expect(cargo.disabled).toBe(true);
    // It says why in the row's tooltip and to VoiceOver, never as row text that squeezes the command
    // (#51164, cmuxterm-hq#19495): the tooltip is on the row, since a disabled button takes no hover.
    const why = translatorFor("en")("sessionInfo.tasks.noTerminal.remote");
    expect(cargo.querySelector(".acpmux-session-info-task__why")).toBeNull();
    expect(cargo.closest("li")?.getAttribute("title")).toBe(why);
    expect(cargo.getAttribute("aria-description")).toBe(why);
    const { dead } = await deadClicks(container, calls);
    expect(dead).toEqual([]);
    expect(hoverOnDisabled(container)).toEqual([]);
    await act(async () => root.unmount());
  });

// "Whatever works on a local chat should work on a Cloud chat" (Leo, cmuxterm-hq#7856): a Cloud
// chat's terminal opens on its machine (AgentPaneProcessViewer `onChatMachine`).
for (const [label, place] of [
  ["a local", {}],
  ["a Cloud", { host: "cloud-vm-1", hostKind: "cloud" as const }],
] as const)
  test(`${label} chat's background task row opens its terminal, else its Bash call`, async () => {
    const calls: string[] = [];
    native.length = 0;
    const { root, row } = await tasksOf(place, calls);
    await act(async () => row("pytest -x").click());
    await settle();
    expect(native).toContain("chat.processTerminal");
    expect(calls).not.toContain("onShowCall");
    // Its call not loaded, it still tries the terminal.
    expect(row("cargo watch").disabled).toBe(false);
    // The host refuses (no hook): the row shows the call instead.
    terminalOpens = false;
    try {
      await act(async () => row("pytest -x").click());
      await settle();
      expect(calls).toContain("onShowCall");
    } finally {
      terminalOpens = true;
    }
    await act(async () => root.unmount());
  });

test("the tray's command line opens the terminal, else the Bash call, else says it opened nothing", async () => {
  native.length = 0;
  const shown: string[] = [];
  const showCall = (id: string) => (id === "call-pytest" ? (shown.push(id), true) : false);
  expect(await openCommand("call-pytest", { local: true, showCall })).toBe("terminal");
  expect(native).toEqual(["chat.processTerminal"]);
  native.length = 0;
  expect(await openCommand("call-pytest", { local: false, showCall })).toBe("call");
  expect(native).toEqual([]);
  expect(await openCommand("call-unloaded", { local: false, showCall })).toBe("none");
  expect(await openCommand(undefined, { local: true, showCall })).toBe("none");
  terminalOpens = false;
  try {
    expect(await openCommand("call-pytest", { local: true, showCall })).toBe("call");
  } finally {
    terminalOpens = true;
  }
  expect(shown).toEqual(["call-pytest", "call-pytest"]);
});
