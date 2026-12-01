// l10n-allow-file: test fixture subagent names and commands, not shipped UI.
// Running subagents sit in one tray above the composer, never mid-transcript (Leo 2026-10-20:
// "put the subagent situation at the bottom of the chat and anchor"; subagents/runningTray.ts).
// - The transcript drops the group card where subagents started; a subagent that ended leaves one
//   line where it ended, with its name and how long it ran, a failure in the danger color.
// - The tray lists each running subagent (nested ones under their parent), background command and
//   chat the agent started: name, what it does now, its state and its time. One or several get a
//   header, folded at first (a lone item's header is its line); every one stays in the list that
//   scrolls (no View all).
// - It is the one place running background work shows: no "Running in background" row in the
//   transcript. Between turns a command shows only when acpmux's process registry says it runs; one
//   only the transcript knows (a peer's chat, whose end never arrived) does not pin the tray.
// - The tray's lines are the summary card's Subagents rows: one component (AgentLine.tsx).
import { PHASE_DWELL_MS } from "../src/agent-session/acpmux/subagents/hatStep";
import { afterAll, beforeAll, describe, expect, setSystemTime, test, afterEach } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import type { trayFoldHeadLook } from "../src/agent-session/acpmux/subagents/trayFoldHead.experiment";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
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
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const { RUNNING_TRAY_LINE, RUNNING_TRAY_LIST_LINE } =
  await import("../src/agent-session/acpmux/subagents/subagentSelectors");
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act, createElement } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
const { SUBAGENTS } = await import("../src/agent-session/acpmux/subagents/subagentFold");
const { SUBAGENT_DONE, SUBAGENT_STARTED } = await import("../src/agent-session/acpmux/subagents/subagentRows");
const { trayItems, finishedTrayItems, withSubagentLines } =
  await import("../src/agent-session/acpmux/subagents/runningTray");
const { SubagentTray } = await import("../src/agent-session/acpmux/subagents/SubagentTray");
const { resetTrayOpenMemory } = await import("../src/agent-session/acpmux/subagents/trayFoldMemory");
const { nestAgents } = await import("../src/agent-session/acpmux/subagents/agentsPillModel");
const { SubagentStatusList } = await import("../src/agent-session/acpmux/summary/SubagentStatusList");
const { SubagentNavContext } = await import("../src/agent-session/acpmux/subagents/subagentGroupModel");
const { TurnActionsContext } = await import("../src/agent-session/acpmux/conversation/turnActions");
const { backgroundCommands, commandLabel } = await import("../src/agent-session/acpmux/session-info/processes");
const { runningBackgroundTasks } = await import("../src/agent-session/acpmux/summary/sessionSummary");
const { SubagentFold } = await import("../src/agent-session/acpmux/subagents/subagentFold");

/// The header's stack of the lines' marks draws under the folded headers that are not `kinds`; `kinds`
/// (the default since #48542) draws each kind's own mark instead. A test of the stack pins the
/// `counts` arm, read when the tray mounts; every test ends with the arm unpinned.
const experiments = globalThis as { cmuxExperiments?: Record<string, string> };
function pinFoldHead(arm: keyof typeof trayFoldHeadLook.arms) {
  experiments.cmuxExperiments = { ...experiments.cmuxExperiments, "subagent-tray-fold-head": arm };
}
// This suite checks the headers from before the `tally` arm (the default since Leo's 2026-11-23 ask);
// subagent-tray-tally.test.tsx checks `tally`. Every test starts on `kinds`.
pinFoldHead("kinds");
afterEach(() => pinFoldHead("kinds"));
type BackgroundCommand = import("../src/agent-session/acpmux/session-info/processes").BackgroundCommand;
type StartedSession = import("../src/agent-session/acpmux/started/startedSessions").StartedSession;
type Row = import("../src/agent-session/acpmux/model").AcpmuxRow;
type Subagent = import("../src/agent-session/acpmux/subagents/subagentFold").Subagent;

afterAll(async () => {
  setPaneLanguage("en");
  await teardownDom(saved, { window: dom.window, scope });
});
setPaneLanguage("en");

const T0 = Date.UTC(2026, 9, 20, 9, 0, 0);
const at = (seconds: number) => T0 + seconds * 1000;
const agent = (id: string, fields: Partial<Subagent> = {}): Subagent => ({
  id,
  parent: null,
  name: id,
  state: "running",
  startedAt: at(10),
  ...fields,
});
const command = (id: string, fields: Partial<BackgroundCommand> = {}): BackgroundCommand => ({
  id,
  command: id,
  state: "running",
  startedAt: at(5),
  ...fields,
});
const NONE: StartedSession[] = [];
const row = (id: string, kind: string, seconds: number, fields: Partial<Row> = {}): Row => ({
  id,
  version: 1,
  at: at(seconds),
  kind,
  ...fields,
});

/// Where focus is, as a short name: a failed match prints this, not a whole DOM node.
const focusedName = () => {
  const node = dom.window.document.activeElement;
  return node ? `${node.tagName.toLowerCase()}.${[...node.classList].join(".")}` : "none";
};
/// Mounts `node`. With `open`, a headed tray, which starts folded to its header (cmux#28875), is
/// opened as the person would, by clicking its header.
async function render(
  node: ReturnType<typeof createElement>,
  { open = false }: { open?: boolean } = {},
): Promise<{
  root: HTMLElement;
  show: (next: ReturnType<typeof createElement>) => Promise<void>;
  done: () => Promise<void>;
}> {
  const host = dom.window.document.getElementById("root")!;
  const root = createRoot(host);
  await act(async () => root.render(node));
  const head = host.querySelector<HTMLButtonElement>('.acpmux-running-tray__head[aria-expanded="false"]');
  if (open && head) await act(async () => head.click());
  return {
    root: host,
    show: async (next) => act(async () => root.render(next)),
    done: async () => act(async () => root.unmount()),
  };
}

describe("the transcript keeps no running card", () => {
  const transcript = (agents: Subagent[]) => [
    row("u1", "user", 0, { text: "Review it" }),
    row("a1", "assistant", 5, { text: "Starting two reviewers." }),
    row(`${SUBAGENTS}-3`, SUBAGENTS, 10, { subagents: agents }),
    row("t1", "activity", 30, { items: [] }),
    row("a2", "assistant", 100, { text: "Both are back." }),
  ];

  test("a running subagent keeps its start line while the tray owns its progress", () => {
    const rows = transcript([agent("Reviewer", { action: "Read src/app.ts" })]);
    const out = withSubagentLines(rows);
    expect(out.map((entry) => entry.kind)).toEqual(["user", "assistant", SUBAGENT_STARTED, "activity", "assistant"]);
    const items = trayItems([agent("Reviewer", { action: "Read src/app.ts" })], [], NONE, true);
    expect(items.map((item) => item.id)).toEqual(["Reviewer"]);
  });

  test("a subagent that ended leaves one line where it ended, after the rows before its end", () => {
    const rows = transcript([
      agent("Reviewer", { state: "completed", endedAt: at(90) }),
      agent("Tester", { state: "failed", endedAt: at(40) }),
    ]);
    const out = withSubagentLines(rows);
    expect(out.map((entry) => entry.id)).toEqual([
      "u1",
      "a1",
      `${SUBAGENT_STARTED}:${SUBAGENTS}-3`,
      "t1",
      `${SUBAGENT_DONE}:Tester`,
      `${SUBAGENT_DONE}:Reviewer`,
      "a2",
    ]);
    // The rows around them are the same objects, and so is a line whose subagent did not change.
    expect(out[3]).toBe(rows[3]!);
    const cache = new Map();
    const first = withSubagentLines(rows, cache);
    const again = withSubagentLines([...rows], cache);
    expect(again[4]).toBe(first[4]!);
  });

  test("a transcript without subagents is returned as it is", () => {
    const rows = [row("u1", "user", 0), row("a1", "assistant", 5)];
    expect(withSubagentLines(rows)).toBe(rows);
  });

  test("a started line shares tool-row spacing and its name opens the actual agent", async () => {
    const started = withSubagentLines(transcript([agent("Reviewer")])).find(
      (entry) => entry.kind === SUBAGENT_STARTED,
    )!;
    const tool = row("read", "activity", 11, {
      items: [
        {
          kind: "tool",
          text: "Read source",
          tool: { id: "read", title: "Read source", kind: "read", status: "completed" },
        },
      ],
    });
    const opened: string[] = [];
    const { root, done } = await render(
      createElement(
        SubagentNavContext.Provider,
        { value: (id: string | undefined) => void opened.push(String(id)) },
        createElement(VirtualTranscript, {
          rows: [started, tool],
          onToggleActivity: () => {},
          expanded: new Set<string>(),
        }),
      ),
    );
    try {
      expect(
        root.querySelector(`article[data-row-id="${started.id}"]`)?.classList.contains("acpmux-row--before-step"),
      ).toBe(true);
      expect(root.querySelector('article[data-row-id="read"]')?.classList.contains("acpmux-row--after-step")).toBe(
        true,
      );
      const name = root.querySelector<HTMLButtonElement>(".cv-subagent-started .cv-agent-tag.is-open")!;
      await act(async () => name.click());
      expect(opened).toEqual(["Reviewer"]);
    } finally {
      await done();
    }
  });

  test("the line names the subagent and how long it ran; a failure is marked failed", async () => {
    const rows = withSubagentLines(
      transcript([
        agent("Reviewer", { state: "completed", startedAt: at(10), endedAt: at(90) }),
        agent("Tester", { state: "failed", startedAt: at(10), endedAt: at(40) }),
      ]),
    ) as Row[];
    const opened: string[] = [];
    const { root, done } = await render(
      createElement(
        SubagentNavContext.Provider,
        { value: (id: string | undefined) => void opened.push(String(id)) },
        createElement(VirtualTranscript, { rows, onToggleActivity: () => {}, expanded: new Set<string>() }),
      ),
    );
    try {
      const lines = [...root.querySelectorAll<HTMLButtonElement>(".cv-subagent-done")];
      // The duration is the row's trailing column; the line's button still reads it whole.
      expect(lines.map((line) => [line.dataset.state, line.getAttribute("aria-label")])).toEqual([
        ["failed", "Subagent failed: Tester · 30s"],
        ["completed", "Reviewer finished · 1m 20s"],
      ]);
      expect(root.querySelector(".cv-subagents")).toBeNull();
      // Only its name chip opens it (Leo, 2026-11-05: "subagents need to have their clickable bit be
      // highlighted instead of the whole line click").
      await act(async () => lines[1]!.click());
      expect(opened).toEqual([]);
      await act(async () => lines[1]!.querySelector<HTMLButtonElement>("button.cv-agent-tag.is-open")!.click());
      expect(opened).toEqual(["Reviewer"]);
    } finally {
      await done();
    }
  });
});

describe("a stopped subagent's line says why, and offers Restart", () => {
  const lineOf = (agents: Subagent[]) =>
    withSubagentLines([
      row("u1", "user", 0, { text: "Review it" }),
      row(`${SUBAGENTS}-3`, SUBAGENTS, 10, { subagents: agents }),
      row("a2", "assistant", 100, { text: "Done." }),
    ]) as Row[];
  const draw = (rows: Row[], restartSubagent?: (agent: Subagent) => void) =>
    render(
      createElement(
        TurnActionsContext.Provider,
        { value: restartSubagent ? { restartSubagent } : {} },
        createElement(VirtualTranscript, { rows, onToggleActivity: () => {}, expanded: new Set<string>() }),
      ),
    );

  test("the reason follows the name: stopped by you, interrupted by Send now; unknown shows none", async () => {
    const stopped = (id: string, stopReason?: Subagent["stopReason"]) =>
      agent(id, { state: "cancelled", endedAt: at(40), ...(stopReason && { stopReason }) });
    const { root, done } = await draw(
      lineOf([stopped("Reviewer", "user"), stopped("Tester", "sendNow"), stopped("Linter")]),
    );
    try {
      const lines = [...root.querySelectorAll<HTMLButtonElement>(".cv-subagent-done")];
      expect(lines.map((line) => line.getAttribute("aria-label"))).toEqual([
        "Subagent stopped: Linter · 30s",
        "Subagent stopped: Reviewer · stopped by you · 30s",
        "Subagent stopped: Tester · interrupted by Send now · 30s",
      ]);
    } finally {
      await done();
    }
  });

  test("Restart sends the subagent to the chat's restart; a finished one or one without its prompt has none", async () => {
    const restarted: Subagent[] = [];
    const { root, done } = await draw(
      lineOf([
        agent("Reviewer", { state: "cancelled", endedAt: at(40), prompt: "Review src/app.ts", kind: "Explore" }),
        agent("Tester", { state: "completed", endedAt: at(41), prompt: "Run the tests" }),
        agent("Linter", { state: "failed", endedAt: at(42) }),
      ]),
      (each) => void restarted.push(each),
    );
    try {
      const buttons = [...root.querySelectorAll<HTMLButtonElement>(".cv-subagent-restart")];
      expect(buttons).toHaveLength(1);
      expect(buttons[0]!.getAttribute("aria-label")).toBe("Restart");
      expect(buttons[0]!.closest(".cv-subagent-done-row")?.textContent).toContain("Reviewer");
      await act(async () => buttons[0]!.click());
      expect(restarted.map((each) => each.id)).toEqual(["Reviewer"]);
    } finally {
      await done();
    }
  });

  test("without a restart (a disconnected chat) no line offers it", async () => {
    const { root, done } = await draw(
      lineOf([agent("Reviewer", { state: "cancelled", endedAt: at(40), prompt: "Review src/app.ts" })]),
    );
    try {
      expect(root.querySelector(".cv-subagent-restart")).toBeNull();
    } finally {
      await done();
    }
  });
});

describe("the tray", () => {
  test("lists running subagents (nested ones under their parent) and running commands, newest first", () => {
    const agents = [
      agent("Tester", { startedAt: at(12) }),
      agent("Reviewer", { startedAt: at(10) }),
      agent("Scout", { parent: "Reviewer", startedAt: at(14) }),
      agent("Linter", { state: "completed", endedAt: at(20) }),
    ];
    const commands = [command("bg1", { command: "bun run dev" }), command("bg2", { state: "completed" })];
    const chats: StartedSession[] = [
      { subsession: true, sessionId: "c1", title: "Port the history page", state: "running" },
      { subsession: true, sessionId: "c2", title: "Draft the notes", state: "idle" },
    ];
    expect(
      trayItems(agents, commands, chats, true).map((item) => [item.id, item.kind === "agent" ? item.depth : -1]),
    ).toEqual([
      ["Tester", 0],
      ["Reviewer", 0],
      ["Scout", 1],
      ["bg1", -1],
      ["c1", -1],
    ]);
    // Between turns only background subagents still run; a foreground one left "running" pins nothing.
    const between = trayItems([...agents, agent("Watcher", { background: true })], commands, chats, false);
    expect(between.map((item) => item.id)).toEqual(["Watcher", "c1"]);
  });

  // Leo, 2026-10-31: "why is this still so ass in latest nightly"; earlier "eg a lot of these
  // subtitles are bad" (design/chat-transcript.md "Subagent row anatomy"). And 2026-11-07: "when I
  // click into it and it's only the one sub-agent, like the fact that it immediately brings me over to
  // the sub-agent instead of expanding it is, like, ooh". One item heads the hat as several do: folded,
  // the header is its line (its mark, name, what it does and its time); the first click expands.
  test("one running subagent heads the hat folded: its mark, name and time; a click expands, its line opens it", async () => {
    const now = Date.now();
    const items = trayItems(
      [
        agent("Explore the daemon", {
          startedAt: now - 80_000,
          action: "Bash",
          actionKind: "execute",
          kind: "general-purpose",
        }),
      ],
      [],
      NONE,
      true,
    );
    const opened: string[] = [];
    const { root, done } = await render(
      createElement(SubagentTray, {
        items,
        working: true,
        waiting: new Set<string>(),
        onOpen: (id: string) => opened.push(id),
      }),
    );
    try {
      const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      expect(head.getAttribute("aria-expanded")).toBe("false");
      expect(head.hasAttribute("data-lone")).toBe(true);
      expect(root.querySelectorAll(".acpmux-agent-line").length).toBe(0);
      // Folded, the header reads as the item's own line: its one mark, its name, its time.
      expect(head.querySelectorAll(".acpmux-running-tray__stack-mark").length).toBe(1);
      expect(head.querySelector(".acpmux-running-tray__title")?.textContent).toBe("Explore the daemon");
      // The step reads as its kind of work, one word held in a slot of fixed width (HatStepSlot.tsx).
      expect(head.querySelector(".acpmux-running-tray__latest [data-on]")?.textContent).toBe("Running");
      expect(head.querySelector(".acpmux-running-tray__time[data-lone]")?.textContent).toMatch(/^1m 2\ds$/);
      // The first click expands the hat in place; it never navigates.
      await act(async () => head.click());
      expect(opened).toEqual([]);
      expect(head.getAttribute("aria-expanded")).toBe("true");
      expect(head.querySelector(".acpmux-running-tray__title")?.textContent).toBe("1 subagent");
      const lines = [...root.querySelectorAll(RUNNING_TRAY_LINE)];
      expect(lines.length).toBe(1);
      const text = (selector: string) => lines[0]!.querySelector(selector)?.textContent;
      expect(text(".acpmux-summary-agent__name")).toBe("Explore the daemon");
      // No type subtitle; a running line with its time draws no Running word (Leo, 2026-11-03), and
      // screen readers still hear it.
      expect(lines[0]!.querySelector(".acpmux-summary-agent__kind")).toBeNull();
      expect(lines[0]!.querySelector(".acpmux-summary-agent__state")).toBeNull();
      expect(text(".acpmux-agent-line__sr")).toBe("Running");
      const tooltip = lines[0]!.querySelector<HTMLElement>(".acpmux-agent-line__button")!.title;
      expect(tooltip).toContain("general-purpose");
      // A bare shell step is neither "Bash" (Leo, 2026-11-05) nor a running word (Leo, 2026-11-23).
      expect(tooltip).not.toContain("Bash");
      expect(tooltip).not.toContain("Running");
      expect(text(".acpmux-agent-line__time")).toMatch(/^1m 2\ds$/);
      expect(lines[0]!.querySelector(".acpmux-lineage__icon")?.getAttribute("data-state")).toBe("running");
      const link = lines[0]!.querySelector<HTMLButtonElement>(".acpmux-agent-line__button")!;
      expect(link.type).toBe("button");
      expect(link.hasAttribute("aria-expanded")).toBe(false);
      await act(async () => link.click());
      expect(opened).toEqual(["Explore the daemon"]);
      expect(lines[0]!.closest("li")!.querySelector("[data-line-detail]")).toBeNull();
    } finally {
      await done();
    }
  });

  test("a running card keeps its DOM node when the subagent completes", async () => {
    const running = agent("Reviewer", { startedAt: Date.now() });
    const { root, show, done } = await render(
      createElement(SubagentTray, {
        items: [{ kind: "agent", id: running.id, agent: running, depth: 0 }],
        finished: [],
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
      { open: true },
    );
    try {
      const before = root.querySelector<HTMLElement>(".acpmux-agent-line")!;
      const completed = { ...running, state: "completed" as const, endedAt: Date.now() };
      await show(
        createElement(SubagentTray, {
          items: [],
          finished: [{ kind: "agent", id: completed.id, agent: completed, depth: 0 }],
          working: true,
          waiting: new Set<string>(),
          onOpen: () => {},
        }),
      );
      const after = root.querySelector<HTMLElement>(".acpmux-agent-line")!;
      expect(after).toBe(before);
      expect(after.dataset.status).toBe("done");
      // The hat the person opened stays open as its one item ends, and the line ends in its done mark.
      expect(root.querySelector(".acpmux-running-tray__head")?.getAttribute("aria-expanded")).toBe("true");
      expect(after.querySelector("[data-hat-done]")).not.toBeNull();
    } finally {
      await done();
    }
  });

  test("the default header (`kinds`, #48542) draws each kind's mark and count, never the stack", async () => {
    const now = Date.now();
    const few = trayItems(
      [agent("A", { startedAt: now - 5000 }), agent("B", { startedAt: now - 4000 })],
      [command("bg1", { command: "bun run dev", startedAt: now - 3000 })],
      NONE,
      true,
    );
    const shown = await render(
      createElement(SubagentTray, { items: few, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      expect(head.getAttribute("aria-expanded")).toBe("false");
      const kinds = head.querySelector(".acpmux-running-tray__kinds");
      // One part per kind, the subagents then the server, in one line of counts; the stack of the lines'
      // marks is the other arms' header, not this one's.
      expect(kinds?.textContent).toBe("2 subagents · 1 server");
      expect(head.querySelectorAll(".acpmux-running-tray__kind").length).toBe(2);
      expect(head.querySelector("[data-tray-stack]")).toBeNull();
    } finally {
      await shown.done();
    }
  });

  test("several get a header and start folded to it, however few (cmux#28875)", async () => {
    pinFoldHead("counts");
    const now = Date.now();
    const few = trayItems(
      [agent("A", { startedAt: now - 5000 }), agent("B", { startedAt: now - 4000 })],
      [command("bg1", { command: "bun run dev", startedAt: now - 3000 })],
      NONE,
      true,
    );
    // The chat has a harness with no mark of its own: the hat draws no glyph while the harness is
    // unknown (#62299), so each line's mark is the subagent fallback in its tone.
    const { SubagentHarnessContext } = await import("../src/agent-session/acpmux/subagents/subagentGroupModel");
    const shown = await render(
      createElement(
        SubagentHarnessContext.Provider,
        { value: "fixture-harness" },
        createElement(SubagentTray, { items: few, working: true, waiting: new Set<string>(), onOpen: () => {} }),
      ),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      // Folded to its one line: no line under the header until it is opened.
      expect(head.getAttribute("aria-expanded")).toBe("false");
      expect(shown.root.querySelectorAll(".acpmux-agent-line").length).toBe(0);
      await act(async () => head.click());
      expect(head.getAttribute("aria-expanded")).toBe("true");
      // It stacks its lines' own marks, each subagent's sparkle in its tone, as the sidebar's status row
      // does (Leo, 2026-11-04: "the top of the bar not having anything is weird"); never the 3/4 ring
      // (Leo, 2026-11-01), never the spinner (#27103) and never the chat bubble.
      const stack = head.querySelector(".acpmux-running-tray__stack")!;
      expect(stack.querySelectorAll('[data-icon="task.ai"]').length).toBe(2);
      expect(stack.querySelectorAll("[data-agent-tone]").length).toBe(2);
      expect(head.querySelector(`svg[data-icon="app.sample.runningagents"]`)).toBeNull();
      expect(head.querySelector('svg[data-icon="agent.session"]')).toBeNull();
      expect(head.querySelector('[role="progressbar"]')).toBeNull();
      expect(head.querySelector(".acpmux-running-tray__title")?.textContent).toBe("2 subagents · 1 server");
      expect(shown.root.querySelectorAll(".acpmux-agent-line").length).toBe(3);
      // Each line keeps its own time; a several-item header draws none, only its reserved track
      // (trayHeadClock.experiment.ts; Leo, 2026-11-22: "what the fuck are you timing man").
      expect(shown.root.querySelectorAll(".acpmux-agent-line__time").length).toBe(3);
      expect(head.querySelector(".acpmux-running-tray__time")?.textContent ?? "").toBe("");
      await act(async () => head.click());
      expect(shown.root.querySelectorAll(".acpmux-agent-line").length).toBe(0);
    } finally {
      await shown.done();
    }
    const many = trayItems(
      Array.from({ length: 4 }, (_, index) => agent(`Agent ${index}`, { startedAt: now - index })),
      [],
      NONE,
      true,
    );
    const folded = await render(
      createElement(SubagentTray, { items: many, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = folded.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      expect(head.getAttribute("aria-expanded")).toBe("false");
      expect(folded.root.querySelectorAll(".acpmux-agent-line").length).toBe(0);
      await act(async () => head.click());
      expect(folded.root.querySelectorAll(".acpmux-agent-line").length).toBe(4);
    } finally {
      await folded.done();
    }
  });

  test("a chat's open or fold holds when the person switches away and back; another chat starts folded", async () => {
    resetTrayOpenMemory();
    const now = Date.now();
    const items = trayItems(
      // Between turns: a background subagent and two commands with their own processes.
      [agent("A", { background: true, startedAt: now - 5000 })],
      [
        command("s/1", { command: "bun run dev", processId: "s/1", startedAt: now - 3000 }),
        command("s/2", { processId: "s/2", startedAt: now - 2000 }),
      ],
      NONE,
      false,
    );
    // App.tsx keys the tray by chat, so a switch remounts it.
    const tray = (chat: string) =>
      createElement(SubagentTray, {
        key: chat,
        chat,
        items,
        working: false,
        waiting: new Set<string>(),
        onOpen: () => {},
      });
    const { root, show, done } = await render(tray("chat-1"));
    const head = () => root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
    try {
      expect(head().getAttribute("aria-expanded")).toBe("false");
      await act(async () => head().click());
      // Open, the header counts (folded, it names what runs: subagent-tray-names.test.tsx).
      expect(head().querySelector(".acpmux-running-tray__title")?.textContent).toBe(
        "1 subagent · 1 server · 1 command",
      );
      expect(root.querySelectorAll(".acpmux-agent-line").length).toBe(3);
      await show(tray("chat-2"));
      expect(head().getAttribute("aria-expanded")).toBe("false");
      expect(root.querySelectorAll(".acpmux-agent-line").length).toBe(0);
      await show(tray("chat-1"));
      expect(head().getAttribute("aria-expanded")).toBe("true");
      expect(root.querySelectorAll(".acpmux-agent-line").length).toBe(3);
      // Folding it again holds too.
      await act(async () => head().click());
      await show(tray("chat-2"));
      await show(tray("chat-1"));
      expect(head().getAttribute("aria-expanded")).toBe("false");
    } finally {
      await done();
      resetTrayOpenMemory();
    }
  });

  for (const motion of ["on", "off"] as const)
    test(`a second item joining a hat the person opened keeps it open, its header and focus on the line (motion ${motion})`, async () => {
      // One item already heads the hat (Leo, 2026-11-07), so a second joining changes only the header's
      // words: the person's open holds, and with motion off nothing re-mounts under the focused line.
      if (motion === "off") dom.window.document.documentElement.dataset.agentMotion = "off";
      const now = Date.now();
      const tray = (agents: Subagent[]) =>
        createElement(SubagentTray, {
          items: trayItems(agents, [], NONE, true),
          working: true,
          waiting: new Set<string>(),
          onOpen: () => {},
        });
      const first = agent("Reviewer", { startedAt: now - 5000 });
      const { root, show, done } = await render(tray([first]), { open: true });
      try {
        const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
        expect(head.getAttribute("aria-expanded")).toBe("true");
        const line = root.querySelector<HTMLButtonElement>(".acpmux-agent-line__button")!;
        line.focus();
        expect(focusedName()).toBe(
          "button.acpmux-summary-row.acpmux-summary-link.acpmux-summary-agent.acpmux-agent-line__button",
        );
        await show(tray([first, agent("Tester", { startedAt: now - 1000 })]));
        expect(root.querySelector(".acpmux-running-tray__head")).toBe(head);
        expect(head.getAttribute("aria-expanded")).toBe("true");
        expect(root.querySelectorAll(".acpmux-agent-line").length).toBe(2);
        expect(dom.window.document.activeElement).toBe(line);
      } finally {
        await done();
        delete dom.window.document.documentElement.dataset.agentMotion;
      }
    });

  test("focus the person moved out of the list stays where they put it when the list folds", async () => {
    const now = Date.now();
    const outside = dom.window.document.createElement("button");
    dom.window.document.body.append(outside);
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: trayItems([agent("Reviewer", { startedAt: now - 5000 })], [], NONE, true),
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
      { open: true },
    );
    try {
      root.querySelector<HTMLButtonElement>(".acpmux-agent-line__button")!.focus();
      outside.focus();
      // The person folds it by its header with the pointer; a click on a button does not take focus in
      // WebKit, so focus is still where they put it, and the fold must not pull it to the header.
      const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      await act(async () => head.click());
      expect(head.getAttribute("aria-expanded")).toBe("false");
      expect(dom.window.document.activeElement === outside).toBe(true);
    } finally {
      await done();
      outside.remove();
    }
  });

  test("300 sibling agents keep their order without repeated group copies", () => {
    const agents = Array.from({ length: 300 }, (_, index) => agent(`Agent ${index}`, { startedAt: at(index) }));
    const rows = nestAgents(agents);
    expect(rows).toHaveLength(300);
    expect(rows.map((row) => row.agent.id)).toEqual(agents.map((item) => item.id));
    expect(rows.every((row) => row.depth === 0)).toBe(true);
    // Malformed parent loops still draw their members once, as the existing pill/tray promises.
    const cycle = nestAgents([agent("a", { parent: "b" }), agent("b", { parent: "a" })]);
    expect(cycle.map((row) => row.agent.id)).toEqual(["a", "b"]);
  });

  test("300 collapsed agents do not construct hidden row elements until opened", async () => {
    const now = Date.now();
    const agents = Array.from({ length: 300 }, (_, index) => agent(`Agent ${index}`, { startedAt: now - index }));
    const items = trayItems(agents, [], NONE, true);
    let nameReads = 0;
    // Header totals and elapsed time need the running state; the folded header names only the faces
    // that fit its row (HatFaces.tsx faceLayout: at most FACE_CAP wide at FACE_MIN_STEP apart, #49824).
    // More reads than that prove the component constructed hidden AgentLine elements.
    const { FACE_CAP } = await import("../src/agent-session/acpmux/subagents/HatFaces");
    const { faceLayout } = await import("../src/agent-session/acpmux/subagents/hatFacesModel");
    const faceCap = faceLayout(300, 0, FACE_CAP).shown;
    for (const item of items) {
      if (item.kind !== "agent") continue;
      const name = item.agent.name;
      Object.defineProperty(item.agent, "name", {
        get: () => {
          nameReads++;
          return name;
        },
      });
    }
    const { root, show, done } = await render(
      createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      expect(head.getAttribute("aria-expanded")).toBe("false");
      expect(root.querySelectorAll(".acpmux-agent-line")).toHaveLength(0);
      const headReads = nameReads;
      expect(headReads).toBeLessThanOrEqual(faceCap + 10);
      // A header rerender while collapsed must also skip all row construction.
      await show(createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }));
      expect(nameReads).toBe(headReads);
      await act(async () => head.click());
      expect(root.querySelectorAll(".acpmux-agent-line")).toHaveLength(300);
      expect(nameReads).toBeGreaterThanOrEqual(300);
    } finally {
      await done();
    }
  });

  test("tray rows reserve the time, status and stop tracks when values are missing", async () => {
    const running = agent("Reviewer", { startedAt: Date.now() - 5_000 });
    const chat: StartedSession = { subsession: true, sessionId: "child", title: "Started chat", state: "running" };
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: trayItems([running], [], [chat], true),
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
        onOpenSession: () => {},
        stop: async () => {},
      }),
      { open: true },
    );
    try {
      const tray = root.querySelector<HTMLElement>(".acpmux-running-tray")!;
      expect(tray.querySelector(".acpmux-running-tray__head .acpmux-running-tray__time")).not.toBeNull();
      expect(tray.querySelector(".acpmux-running-tray__head .acpmux-running-tray__status")).not.toBeNull();
      const lines = [...tray.querySelectorAll<HTMLElement>(".acpmux-agent-line")];
      expect(lines).toHaveLength(2);
      expect(lines.every((line) => line.querySelector(".acpmux-agent-line__time"))).toBe(true);
      expect(lines.every((line) => line.querySelector(".acpmux-agent-line__stop-track"))).toBe(true);
      expect(lines.every((line) => line.querySelector(".acpmux-agent-line__stop-slot"))).toBe(true);
      expect(
        lines.find((line) => line.textContent?.includes("Started chat"))?.querySelector(".acpmux-agent-line__time")
          ?.textContent,
      ).toBe("");
      expect(
        lines.find((line) => line.textContent?.includes("Reviewer"))?.querySelector(".cv-subagent__stop"),
      ).not.toBeNull();
    } finally {
      await done();
    }
  });

  // Leo, 2026-11-03: "do we really need a running symbol vs just having the time and a square stop
  // button?" A running line with its time draws no spinner and no Running word: its own mark, its
  // task, its time and a filled square Stop that stops that agent. The done line ends in its done mark,
  // a check and its time, the word for screen readers only (Leo, 2026-11-07, on "Done · 8m 12s": "I just
  // feel like there's something off about this"; DoneMark.tsx).
  test("a running line shows only its time and a square Stop, which stops it; a done line ends in its check", async () => {
    const now = Date.now();
    const live = agent("Reviewer", { startedAt: now - 39 * 60_000 });
    const ended = agent("Linter", { state: "completed", startedAt: now - 90_000, endedAt: now - 54_000 });
    const stopped: string[] = [];
    const opened: string[] = [];
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: trayItems([live], [], NONE, true),
        finished: finishedTrayItems([ended], NONE),
        working: true,
        waiting: new Set<string>(),
        onOpen: (id: string) => opened.push(id),
        stop: async (id: string) => {
          stopped.push(id);
        },
      }),
      { open: true },
    );
    try {
      const lines = [...root.querySelectorAll<HTMLElement>(RUNNING_TRAY_LINE)];
      const running = lines.find((line) => line.dataset.status === "running")!;
      const finished = lines.find((line) => line.dataset.status === "done")!;
      expect(running.hasAttribute("data-timed")).toBe(true);
      expect(running.querySelector(".cv-spinner, [data-spinner]")).toBeNull();
      expect(running.querySelector(".acpmux-summary-agent__state")).toBeNull();
      expect(running.querySelector(".acpmux-agent-line__sep")).toBeNull();
      expect(running.querySelector(".acpmux-agent-line__time")?.textContent).toMatch(/^39m( \d+s)?$/);
      const stop = running.querySelector<HTMLButtonElement>(".acpmux-agent-line__stop-slot > .cv-subagent__stop")!;
      expect(stop).not.toBeNull();
      // The filled square (the icon's solid style: a fill under its rim), not the outline alone.
      expect(stop.querySelectorAll('svg[data-icon="action.stop"] path').length).toBe(2);
      await act(async () => stop.click());
      expect(stopped).toEqual(["Reviewer"]);
      expect(opened).toEqual([]);
      expect(finished.hasAttribute("data-timed")).toBe(false);
      const mark = finished.querySelector<HTMLElement>(".acpmux-done-mark[data-hat-done]")!;
      expect(mark.dataset.look).toBe("check");
      // The check sits in Stop's slot, after the time (Leo, 2026-11-07), not in the mark before it.
      expect(mark.querySelector('svg[data-icon="status.check"]')).toBeNull();
      expect(
        finished.querySelector('.acpmux-agent-line__stop-track > [data-done-check] svg[data-icon="status.check"]'),
      ).not.toBeNull();
      expect(mark.querySelector(".acpmux-agent-line__sr")?.textContent).toBe("Done");
      // The time stays in the line's own time column, as every line's does (the layout lanes measure it).
      expect(mark.querySelector(".acpmux-done-mark__time")).toBeNull();
      expect(finished.querySelector(".acpmux-agent-line__time")?.textContent).toBe("36s");
      expect(finished.querySelector(".acpmux-summary-agent__state")).toBeNull();
      expect(finished.querySelector(".acpmux-agent-line__sep")).toBeNull();
    } finally {
      await done();
    }
  });

  test("a subagent waiting on the person says so", async () => {
    const items = trayItems([agent("Reviewer", { startedAt: Date.now() })], [], NONE, true);
    const { root, done } = await render(
      createElement(SubagentTray, { items, working: true, waiting: new Set(["Reviewer"]), onOpen: () => {} }),
      { open: true },
    );
    try {
      expect(root.querySelector(".acpmux-summary-agent__state")?.textContent).toBe("Waiting");
      expect(root.querySelector(".acpmux-agent-line")?.getAttribute("data-status")).toBe("waiting");
    } finally {
      await done();
    }
  });

  test("between turns a command only the transcript knows is not in the tray; the registry's is", () => {
    // A peer's chat: acpmux cannot list its registry, and the dev server's end never arrived.
    const transcript = [{ id: "call-dev", command: "bun run dev", state: "running" as const, startedAt: at(5) }];
    const peer = backgroundCommands([], transcript, false, at(60));
    expect(trayItems([], peer, NONE, true).map((item) => item.id)).toEqual(["call-dev"]);
    expect(trayItems([], peer, NONE, false)).toEqual([]);
    // The registry lists a watcher it runs: it shows between turns too, by its process.
    const processes = [
      { id: "s/1", toolCallId: "call-watch", command: "cargo watch", startedAt: at(6), state: "running" },
      { id: "s/2", toolCallId: "call-make", command: "make", startedAt: at(7), state: "exited" },
    ];
    const local = backgroundCommands(processes, transcript, false, at(60));
    expect(trayItems([], local, NONE, false).map((item) => item.id)).toEqual(["s/1"]);
  });

  test("between turns the header counts what runs; a line opens it, a process stops", async () => {
    const now = Date.now();
    const registry = command("s/1", {
      command: "cargo watch",
      processId: "s/1",
      toolCallId: "call-watch",
      startedAt: now,
    });
    const items = trayItems(
      [agent("Watcher", { background: true, startedAt: now })],
      [registry],
      [{ subsession: true, sessionId: "c1", title: "Port the history page", state: "running" }],
      false,
    );
    const opened: string[] = [];
    const stopped: string[] = [];
    const { root, done } = await render(
      createElement(SubagentTray, {
        items,
        working: false,
        waiting: new Set<string>(),
        onOpen: (id: string) => opened.push(`agent:${id}`),
        onOpenCommand: (entry: BackgroundCommand) => opened.push(`command:${entry.id}`),
        onOpenSession: (id: string) => opened.push(`chat:${id}`),
        stopProcess: async (id: string) => void stopped.push(id),
      }),
      { open: true },
    );
    try {
      // A session the agent started reads as a session (trayHeadKinds.ts).
      expect(root.querySelector(".acpmux-running-tray__title")?.textContent).toBe("1 subagent · 1 session · 1 command");
      const lines = [...root.querySelectorAll<HTMLElement>(".acpmux-agent-line")];
      expect(lines.map((line) => line.querySelector(".acpmux-summary-agent__name")?.textContent)).toEqual([
        "Watcher",
        "cargo watch",
        "Port the history page",
      ]);
      // Agent rows open directly; commands and started sessions retain their detail controls.
      for (const line of lines) await act(async () => line.querySelector<HTMLButtonElement>("button")!.click());
      expect(opened).toEqual(["agent:Watcher"]);
      for (const line of lines.slice(1))
        await act(async () =>
          // A command's detail is the chat's Shell block (#53464), whose own Wrap and Copy come first.
          (
            line.closest("li")!.querySelector<HTMLButtonElement>("[data-line-detail] .acpmux-running-tray__terminal") ??
            line.closest("li")!.querySelector<HTMLButtonElement>("[data-line-detail] button")!
          ).click(),
        );
      expect(opened).toEqual(["agent:Watcher", "command:s/1", "chat:c1"]);
      await act(async () => lines[1]!.querySelector<HTMLButtonElement>(".acpmux-session-info-stop")!.click());
      expect(stopped).toEqual(["s/1"]);
    } finally {
      await done();
    }
  });

  test("the transcript draws no Running in background row", async () => {
    const rows = [
      row("u1", "user", 0, { text: "Start the dev server" }),
      row("a1", "assistant", 5, { text: "It runs." }),
      row("backgroundWork", "backgroundWork", 5),
    ];
    const { root, done } = await render(
      createElement(VirtualTranscript, { rows, onToggleActivity: () => {}, expanded: new Set<string>() }),
    );
    try {
      expect(root.querySelector(".cv-bgwork")).toBeNull();
      expect(root.textContent).not.toContain("Running in background");
    } finally {
      await done();
    }
  });

  test("a hidden pane's tray clock rests and catches up when the pane shows", async () => {
    // The clock's timeout is recorded instead of run, and the time moves by hand: no real waits.
    const timeouts = new Set<number>();
    const realSet = globalThis.setTimeout;
    const realClear = globalThis.clearTimeout;
    let ids = 0;
    // Only the tray clock's one-second timeout is recorded; the page's frame loop (jsdom's
    // requestAnimationFrame, which the shared page-reveal gate uses) keeps its real timers.
    globalThis.setTimeout = ((handler: () => void, ms?: number) => {
      if (ms !== 1000) return realSet(handler, ms);
      ids += 1;
      timeouts.add(ids);
      return ids;
    }) as unknown as typeof setTimeout;
    globalThis.clearTimeout = ((id?: unknown) => {
      if (typeof id === "number" && timeouts.has(id)) timeouts.delete(id);
      else realClear(id as Parameters<typeof clearTimeout>[0]);
    }) as typeof clearTimeout;
    let visibility = "visible";
    Object.defineProperty(dom.window.document, "visibilityState", { configurable: true, get: () => visibility });
    const shown = (state: string) =>
      act(async () => {
        visibility = state;
        dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
    setSystemTime(new Date(at(100)));
    const items = trayItems([agent("Reviewer", { startedAt: at(90) })], [], NONE, true);
    const { root, done } = await render(
      createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
      { open: true },
    );
    const time = () => root.querySelector(".acpmux-agent-line__time")?.textContent;
    try {
      expect(time()).toBe("10s");
      expect(timeouts.size).toBe(1);
      await shown("hidden");
      expect(timeouts.size).toBe(0);
      setSystemTime(new Date(at(130)));
      expect(time()).toBe("10s");
      await shown("visible");
      expect(time()).toBe("40s");
      expect(timeouts.size).toBe(1);
    } finally {
      await done();
      try {
        expect(timeouts.size).toBe(0);
      } finally {
        globalThis.setTimeout = realSet;
        globalThis.clearTimeout = realClear;
        setSystemTime();
        visibility = "visible";
      }
    }
  });

  test("the summary card's Subagents list draws the tray's own line", async () => {
    const { root, done } = await render(
      createElement(SubagentStatusList, {
        agents: [agent("Reviewer", { startedAt: Date.now() })],
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
    );
    try {
      const line = root.querySelector(".acpmux-summary-agents .acpmux-agent-line");
      expect(line).not.toBeNull();
      expect(line!.querySelector(".acpmux-summary-agent__name")?.textContent).toBe("Reviewer");
      expect(line!.querySelector(".acpmux-summary-agent__state")?.textContent).toBe("Running");
    } finally {
      await done();
    }
  });
});

// Leo 2026-10-21 on the running strip above the composer: ""padding" this one tho i think is
// mostly a matter of like... well why is that even highlighted in the first place? you can click
// on it to go somewhere? is that a command or a subagent?" A line says what it is first, ends in a
// chevron when a click opens something, keeps the whole shell line as its tooltip, and has one stop
// control, which stops only that command (the composer's Stop cancels the turn, which a background
// command outlives). How it looks at rest and on hover: running-strip.test.ts.
describe("a tray line says what it is and what a click does", () => {
  const raw = "cd /Users/you/fun/cmux-wt/chromium-transparency && RED=cb8f4178; GREEN=1 bun test";

  test("a command leads with its kind's mark, never the word Command; its tooltip is the whole shell line, its chevron opens it, one stop", async () => {
    const items = trayItems(
      [],
      [command("s/1", { command: raw, processId: "s/1", toolCallId: "call-1", startedAt: Date.now() })],
      NONE,
      true,
    );
    const opened: string[] = [];
    const stopped: string[] = [];
    const { root, done } = await render(
      createElement(SubagentTray, {
        items,
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
        onOpenCommand: (entry: BackgroundCommand) => opened.push(entry.id),
        stopProcess: async (id: string) => void stopped.push(id),
      }),
      { open: true },
    );
    try {
      const line = root.querySelector<HTMLElement>(".acpmux-agent-line")!;
      const button = line.querySelector<HTMLButtonElement>(".acpmux-agent-line__button")!;
      // Its mark is the kind the header counts it under (trayCommandKinds.ts), in place of the word.
      expect(line.querySelector(".acpmux-agent-line__kind")).toBeNull();
      expect(button.querySelector(".acpmux-summary-text")?.textContent?.startsWith("Command")).toBe(false);
      expect(button.getAttribute("title")).toBe(raw);
      expect(button.querySelector(".acpmux-agent-line__chevron")).not.toBeNull();
      // It expands to its tail in place; the tail's button opens its terminal.
      await act(async () => button.click());
      expect(opened).toEqual([]);
      await act(async () =>
        line
          .closest("li")!
          .querySelector<HTMLButtonElement>("[data-line-detail] .acpmux-running-tray__terminal")!
          .click(),
      );
      expect(opened).toEqual(["s/1"]);
      // One stop control on the line, and it says exactly what it stops.
      const stops = [...root.querySelectorAll<HTMLButtonElement>("button")].filter((each) =>
        /stop/i.test(`${each.getAttribute("aria-label") ?? ""} ${each.getAttribute("title") ?? ""}`),
      );
      expect(stops.length).toBe(1);
      expect(stops[0]!.getAttribute("title")).toBe("Stop only this command");
      await act(async () => stops[0]!.click());
      expect(stopped).toEqual(["s/1"]);
    } finally {
      await done();
    }
  });

  // Leo, 2026-10-29: "why are you saying sub-agent so many fucking times? Like, you can just add
  // the icon when it's in here."
  // and 2026-10-31, on a line with a chat bubble and a fork glyph before its title: "why is this
  // still so ass in latest nightly", then "the leading icons — just the stupid fork one".
  test("a subagent leads with one glyph, its own mark, running or ended", async () => {
    const now = Date.now();
    const running = agent("Reviewer", { startedAt: now, action: "Read src/app.ts", tokens: 236_600, toolUses: 112 });
    const ended = agent("Linter", {
      state: "completed",
      kind: "general-purpose",
      startedAt: now - 90_000,
      endedAt: now - 6000,
    });
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: trayItems([running], [], NONE, true),
        finished: finishedTrayItems([ended], NONE),
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
    );
    try {
      const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head");
      if (head && head.getAttribute("aria-expanded") !== "true") await act(async () => head.click());
      const lines = [...root.querySelectorAll<HTMLElement>(RUNNING_TRAY_LIST_LINE)];
      expect(lines).toHaveLength(2);
      for (const line of lines) {
        // One glyph: no word and no second icon before the name.
        expect(line.querySelector(".acpmux-agent-line__kind")).toBeNull();
        expect(line.querySelector(".acpmux-agent-line__kind-icon")).toBeNull();
        const button = line.querySelector<HTMLElement>(".acpmux-agent-line__button")!;
        const beforeName = [...button.querySelector(".acpmux-summary-text")!.children].findIndex((child) =>
          child.classList.contains("acpmux-summary-agent__name"),
        );
        expect(beforeName).toBe(0);
        expect(button.querySelectorAll(".acpmux-lineage__icon svg").length).toBe(1);
        expect(line.querySelector(".acpmux-summary-agent__kind")).toBeNull();
        expect(line.querySelector(".acpmux-agent-line__chevron")).not.toBeNull();
      }
      const [live, finished] = lines;
      // A running line with its time draws no running symbol: its own mark leads (Leo, 2026-11-03:
      // "do we really need a running symbol vs just having the time and a square stop button?").
      expect(live!.querySelector(".cv-spinner, [data-spinner]")).toBeNull();
      // No tokens or tool uses on the line (Leo, 2026-10-31: "we can remove the symbols and the
      // tokens"); the ended line keeps its state, in its done mark (DoneMark.tsx).
      expect(live!.querySelector(".acpmux-agent-line__stats, .acpmux-agent-line__progress")).toBeNull();
      expect(finished!.querySelector("[data-hat-done] .acpmux-agent-line__sr")?.textContent).toBe("Done");
      // The button's accessible name carries the quiet state, since an aria-label overrides its text.
      expect(finished!.querySelector(".acpmux-agent-line__button")!.getAttribute("aria-label")).toContain("Done");
      expect(live!.querySelector(".acpmux-agent-line__button")!.getAttribute("aria-label")).toContain("Running");
      expect(finished!.querySelector<HTMLElement>(".acpmux-agent-line__button")!.title).toContain("general-purpose");
      expect(root.querySelector(".acpmux-running-tray")!.hasAttribute("data-settled")).toBe(false);
    } finally {
      await done();
    }
  });

  test("a lone ended line is settled on the composer's glass; a headed settled tray keeps its own surface", async () => {
    const now = Date.now();
    const ended = agent("Linter", { state: "completed", startedAt: now - 90_000, endedAt: now - 6000 });
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: [],
        finished: finishedTrayItems([ended], NONE),
        working: false,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
    );
    try {
      const tray = root.querySelector(".acpmux-running-tray")!;
      expect(tray.hasAttribute("data-settled")).toBe(true);
      // It draws the settled surface, joined to the composer, so the transcript never shows through
      // it (Leo, 2026-11-02: "this running thing now looks mildly awkward").
      expect(tray.hasAttribute("data-card")).toBe(true);
    } finally {
      await done();
    }
    // Several ended: headed, and never the chat's own glass (Leo, 2026-11-01: "you can't just have it
    // be the exact same glass as the background").
    const more = agent("Fuzzer", { state: "completed", startedAt: now - 80_000, endedAt: now - 5000 });
    const headed = await render(
      createElement(SubagentTray, {
        items: [],
        finished: finishedTrayItems([ended, more], NONE),
        working: false,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
    );
    try {
      const tray = headed.root.querySelector(".acpmux-running-tray")!;
      expect(tray.hasAttribute("data-settled")).toBe(true);
      expect(tray.hasAttribute("data-card")).toBe(true);
      expect(tray.getAttribute("data-surface")).toBe("tint");
    } finally {
      await headed.done();
    }
  });

  test("a line with nothing to open is disabled and has no chevron", async () => {
    const items = trayItems([], [command("call-1", { command: raw, startedAt: Date.now() })], NONE, true);
    const { root, done } = await render(
      createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
      { open: true },
    );
    try {
      const button = root.querySelector<HTMLButtonElement>(".acpmux-agent-line__button")!;
      expect(button.disabled).toBe(true);
      expect(button.querySelector(".acpmux-agent-line__chevron")).toBeNull();
      expect(root.querySelector(".acpmux-agent-line__kind")).toBeNull();
    } finally {
      await done();
    }
  });
});

// Leo 2026-10-21 on the tray: "2 subagents running · 2 commands · 32 sessions" over a list of five
// lines, one subagent already finished, a raw "cd ~/Projects/..." command: "Is stuff actually
// running? THIS IS LYING." and "SHOULDN'T THIS SAY SUBAGENTS?"
describe("the tray tells the truth", () => {
  const liveLines = (root: HTMLElement) => [
    ...root.querySelectorAll<HTMLElement>(".acpmux-running-tray__list > li:not([data-finished]) .acpmux-agent-line"),
  ];
  const names = (lines: HTMLElement[]) =>
    lines.map((line) => line.querySelector(".acpmux-summary-agent__name")?.textContent);

  test("the head counts only what runs or waits, and finished work keeps bounded status cards", async () => {
    const now = Date.now();
    const agents = [
      agent("Reviewer", { startedAt: now - 9000 }),
      agent("Tester", { startedAt: now - 8000 }),
      agent("Linter", { state: "completed", startedAt: now - 7000, endedAt: now - 6000 }),
      agent("Fuzzer", { state: "failed", startedAt: now - 6500, endedAt: now - 5000 }),
    ];
    const commands = [
      command("bg1", { command: "cd ~/Projects/cmux && bun run dev", description: "Start the dev server" }),
      command("bg2", { command: "make", state: "completed" }),
    ];
    const chats: StartedSession[] = [
      { subsession: true, sessionId: "c1", title: "Port the history page", state: "running", doing: "Run the tests" },
      { subsession: true, sessionId: "c2", title: "Draft the notes", state: "waiting" },
      { subsession: true, sessionId: "c3", title: "Fix the dock", state: "idle" },
      { subsession: true, sessionId: "c4", title: "Retry the upload", state: "failed" },
    ];
    const items = trayItems(agents, commands, chats, true);
    const finished = finishedTrayItems(agents, chats);
    expect(items.map((item) => item.id)).toEqual(["Tester", "Reviewer", "bg1", "c1", "c2"]);
    // What ended last comes first: the few the tray shows are the latest.
    // (c3 and c4 have no creation time: they keep their order, after any chat that has one.)
    expect(finished.map((item) => item.id)).toEqual(["Fuzzer", "Linter", "c3", "c4"]);
    const { root, done } = await render(
      createElement(SubagentTray, { items, finished, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      // Two harness subagents, two chats it started (one waiting) and one command: five rows.
      // A chat that waits on the person is counted as waiting, never as running; a chat it started is
      // a session. What ended counts after what runs, its failures apart in the danger colour.
      if (head.getAttribute("aria-expanded") !== "true") await act(async () => head.click());
      // The header is each kind's mark and count (trayFoldHead.experiment.ts `kinds`, #48542): what
      // failed is its own kind, last, in the failed tone.
      expect(head.querySelector(".acpmux-running-tray__title")?.textContent).toBe(
        "2 subagents · 1 session · 1 waiting · 1 server · 2 done · 2 failed",
      );
      expect(head.querySelector('[data-kind="failed"]')?.getAttribute("data-tone")).toBe("failed");
      const lines = liveLines(root);
      expect(lines.length).toBe(5);
      // The chat waiting on the person leads (trayAttention.ts), so the list's height cap never
      // clips it; the rest keep the tray's order.
      expect(names(lines)).toEqual([
        "Draft the notes",
        "Tester",
        "Reviewer",
        "Start the dev server",
        "Port the history page",
      ]);
      // A chat says what it does now in its tooltip, never as a subtitle; one waiting on the person says so.
      expect(lines[4]!.querySelector(".acpmux-summary-agent__kind")).toBeNull();
      expect(lines[4]!.querySelector<HTMLElement>(".acpmux-agent-line__button")!.title).toBe("Run the tests");
      expect(lines[0]!.querySelector(".acpmux-summary-agent__state")?.textContent).toBe("Waiting");
      // Finished work is visible as lines without changing the running count, every one of them in the
      // list that scrolls: no View all (Leo, 2026-11-01: "why is there even a view all 5 button it's
      // useless just let it be scroll-downable").
      expect(root.querySelector(".acpmux-running-tray__finished")).toBeNull();
      const ended = [...root.querySelectorAll<HTMLElement>("li[data-finished] .acpmux-agent-line")];
      // What failed leads with what waits; the rest of what ended keeps its order.
      expect(names(ended)).toEqual(["Fuzzer", "Retry the upload", "Linter", "Fix the dock"]);
      // Ended rows keep their status words in the same track.
      expect(
        ended.map((line) => line.querySelector(".acpmux-summary-agent__state, .acpmux-agent-line__sr")?.textContent),
      ).toEqual(["Failed", "Failed", "Done", "Done"]);
      expect(liveLines(root).length).toBe(5);
    } finally {
      await done();
    }
  });

  test("between turns it says subagents and sessions, never agents", async () => {
    const now = Date.now();
    const items = trayItems(
      [agent("Watcher", { background: true, startedAt: now }), agent("Scout", { background: true, startedAt: now })],
      [command("s/1", { command: "cargo watch", processId: "s/1", startedAt: now })],
      [{ subsession: true, sessionId: "c1", title: "Port the history page", state: "running" }],
      false,
    );
    const { root, done } = await render(
      createElement(SubagentTray, { items, working: false, waiting: new Set<string>(), onOpen: () => {} }),
      { open: true },
    );
    try {
      expect(root.querySelector(".acpmux-running-tray__title")?.textContent).toBe(
        "2 subagents · 1 session · 1 command",
      );
      expect(root.querySelector(".acpmux-running-tray__finished")).toBeNull();
    } finally {
      await done();
    }
  });

  test("a subagent that ended is done at once: a late progress report does not run it again", () => {
    let seq = 0;
    const fold = new SubagentFold();
    const feed = (update: Record<string, unknown>, acpmux: Record<string, unknown>) => {
      seq += 1;
      fold.reduce(
        { seq, at: seq * 1000, msg: { method: "session/update", params: { update, _meta: { acpmux } } } },
        update,
      );
    };
    feed(
      { sessionUpdate: "subagent_spawned" },
      { subagents: [{ id: "a", parent: null, name: "Audit", state: "running" }] },
    );
    feed({ sessionUpdate: "subagent_state_update" }, { subagents: [{ id: "a", state: "completed" }] });
    // Claude's last task_progress can trail its end.
    feed({ sessionUpdate: "subagent_progress" }, { subagents: [{ id: "a", state: "running", tokens: 900 }] });
    const audit = fold.all().find((one) => one.id === "a")!;
    expect(audit.state).toBe("completed");
    expect(trayItems(fold.all(), [], NONE, true)).toEqual([]);
    expect(finishedTrayItems(fold.all(), NONE).map((item) => item.id)).toEqual(["a"]);
  });

  test("a row says what it does now: an older call's update does not take its line back", () => {
    let seq = 0;
    const fold = new SubagentFold();
    const feed = (update: Record<string, unknown>, acpmux: Record<string, unknown>) => {
      seq += 1;
      fold.reduce(
        { seq, at: seq * 1000, msg: { method: "session/update", params: { update, _meta: { acpmux } } } },
        update,
      );
    };
    feed(
      { sessionUpdate: "subagent_spawned" },
      { subagents: [{ id: "a", parent: null, name: "Audit", state: "running" }] },
    );
    feed(
      { sessionUpdate: "tool_call", toolCallId: "t1", title: "Read fetch.ts", status: "in_progress" },
      { subagent: "a" },
    );
    feed(
      { sessionUpdate: "tool_call", toolCallId: "t2", title: "Run the tests", status: "in_progress" },
      { subagent: "a" },
    );
    feed(
      { sessionUpdate: "tool_call_update", toolCallId: "t1", title: "Read fetch.ts", status: "completed" },
      { subagent: "a" },
    );
    expect(fold.all().find((one) => one.id === "a")!.action).toBe("Run the tests");
    // A call met first through its update is the newest one.
    feed(
      { sessionUpdate: "tool_call_update", toolCallId: "t3", title: "Grep retries", status: "in_progress" },
      { subagent: "a" },
    );
    expect(fold.all().find((one) => one.id === "a")!.action).toBe("Grep retries");
    expect(fold.all().find((one) => one.id === "a")!.actionShell).toBeUndefined();
    // A shell call (ACP kind execute) marks its title as a command; a progress summary clears it.
    feed(
      { sessionUpdate: "tool_call", toolCallId: "t4", title: "git status", kind: "execute", status: "in_progress" },
      { subagent: "a" },
    );
    expect(fold.all().find((one) => one.id === "a")!.actionShell).toBe(true);
    // A new call met through an update that omits its kind is not the shell call before it.
    feed(
      { sessionUpdate: "tool_call_update", toolCallId: "t5", title: "read_file", status: "in_progress" },
      { subagent: "a" },
    );
    expect(fold.all().find((one) => one.id === "a")!.actionShell).toBeUndefined();
    // Its own later update (no kind) keeps the shell call's provenance.
    feed(
      { sessionUpdate: "tool_call", toolCallId: "t6", title: "ls", kind: "execute", status: "pending" },
      { subagent: "a" },
    );
    feed(
      { sessionUpdate: "tool_call_update", toolCallId: "t6", title: "ls -la", status: "in_progress" },
      { subagent: "a" },
    );
    expect(fold.all().find((one) => one.id === "a")!.actionShell).toBe(true);
    feed({ sessionUpdate: "subagent_state_update" }, { subagents: [{ id: "a", action: "find the bug" }] });
    const after = fold.all().find((one) => one.id === "a")!;
    expect([after.action, after.actionShell]).toEqual(["find the bug", undefined]);
  });

  test("a shell substitution gets a readable work title and keeps the raw command in its tooltip", async () => {
    const raw =
      "SHA=$(git rev-parse HEAD); cmux-ci run --class light --key glyph-parity-${SHA:0:12} --ref $SHA --script scripts/check-glyphs.sh";
    const entry = command("checks", { command: raw });
    expect(commandLabel(entry)).toBe("git rev-parse HEAD · cmux-ci run");
    expect(commandLabel({ ...entry, description: "Check the glyphs on the fleet" })).toBe(
      "Check the glyphs on the fleet",
    );
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: trayItems([], [entry], NONE, true),
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
      { open: true },
    );
    try {
      // With no rule for cmux-ci (it is in the opt-in preset), the tray names its program, its
      // setup's substitution before it (commandRules.ts).
      expect(names(liveLines(root))).toEqual(["git rev-parse HEAD · cmux-ci run"]);
      expect(liveLines(root)[0]!.querySelector("button")?.getAttribute("title")).toBe(raw);
      // The compact activity line now exposes the raw command; the title remains the readable
      // parsed work name and the tooltip retains the full command for inspection.
      expect(root.textContent).toContain("SHA=$(git rev-parse HEAD); cmux-ci run --class light");
    } finally {
      await done();
    }
  });

  test("substitutions stay whole and their executed work never disappears as setup", () => {
    const labels = [
      ["A=$(touch marker); bun test", "touch marker · bun test"],
      ['A="$(git rev-parse HEAD)"; bun test', "git rev-parse HEAD · bun test"],
      ["A=`git rev-parse HEAD`; bun test", "git rev-parse HEAD · bun test"],
      // printf, like echo and sleep, is a command's grammar, not its work (commandWorkLabel.ts QUIET, #48542).
      ['A=$(printf "%s" "$(git rev-parse HEAD)"); bun test', "git rev-parse HEAD · bun test"],
      ['printf "%s" "$(git rev-parse HEAD)"', "git rev-parse HEAD"],
      ["sleep $((60 * 5))", "sleep $((60 * 5))"],
      ["export A=$(git rev-parse HEAD); bun test", "git rev-parse HEAD · bun test"],
      ["cd /tmp && A=$(git rev-parse HEAD); /opt/bin/cmux-ci run --ref $A", "git rev-parse HEAD · cmux-ci run"],
      ["A='$(not executed)'; bun test", "bun test"],
      ["echo '$(not executed)'", "echo '$(not executed)'"],
    ];
    for (const [raw, label] of labels) expect(commandLabel(command("case", { command: raw! }))).toBe(label);
  });

  test("a command shows its description, else the command without its cd and env prefixes", async () => {
    const tool = (id: string, input: Record<string, unknown>) => ({
      id,
      title: String(input.command),
      kind: "execute",
      status: "in_progress",
      inputSummary: JSON.stringify({ ...input, run_in_background: true }),
      startedAt: at(5),
    });
    const rows = [
      row("t1", "activity", 5, {
        items: [
          {
            tool: tool("call-1", { command: "cd ~/Projects/cmux && bun run dev", description: "Start the dev server" }),
          },
          { tool: tool("call-2", { command: "cd ~/Projects/cmux/webviews && export CI=1 && FOO=bar nice bun test" }) },
        ],
      } as Partial<Row>),
    ];
    const commands = backgroundCommands([], runningBackgroundTasks(rows), false, at(60));
    expect(commands.map(commandLabel)).toEqual(["Start the dev server", "nice bun test"]);
    // The registry's process takes the description of the call that started it.
    const registry = backgroundCommands(
      [
        {
          id: "s/1",
          toolCallId: "call-1",
          command: "cd ~/Projects/cmux && bun run dev",
          startedAt: at(5),
          state: "running",
        },
      ],
      runningBackgroundTasks(rows),
      true,
    );
    expect(registry.map(commandLabel)).toEqual(["Start the dev server"]);
    expect(commandLabel(command("x", { command: "PORT=3000 bun run dev" }))).toBe("bun run dev");
    expect(commandLabel(command("y", { command: "cd /tmp; ls -la" }))).toBe("ls -la");
    expect(commandLabel(command("z", { command: "cd ~/Projects" }))).toBe("cd ~/Projects");
    expect(commandLabel(command("w", { command: "X=1 && echo $X" }))).toBe("echo $X");
    expect(commandLabel(command("v", { command: "env -u FOO bar" }))).toBe("env -u FOO bar");
    // A long run of assignments that never reaches a command reads in one pass, not exponentially.
    const long = `export ${Array.from({ length: 30 }, (_, index) => `A${index}="v"`).join(" ")} | x`;
    const started = performance.now();
    expect(commandLabel(command("u", { command: long }))).toBe(long);
    expect(performance.now() - started).toBeLessThan(50);
    const items = trayItems([], commands, NONE, true);
    const { root, done } = await render(
      createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
      { open: true },
    );
    try {
      // The tray names a command without a description in words (session-info/commandRules.ts).
      expect(names(liveLines(root))).toEqual(["Start the dev server", "Running tests"]);
      // The whole command stays one hover away.
      expect(liveLines(root)[0]!.querySelector("button")?.getAttribute("title")).toBe(
        "cd ~/Projects/cmux && bun run dev",
      );
    } finally {
      await done();
    }
  });
});

describe('the tray\'s header stays (Leo 2026-10-25: "sometimes it disappears")', () => {
  const panel = (running: number, ended: number) => {
    const now = Date.now();
    const agents = [
      ...Array.from({ length: running }, (_, index) => agent(`Run ${index}`, { startedAt: now - 60_000 + index })),
      ...Array.from({ length: ended }, (_, index) =>
        agent(`Done ${index}`, { state: "completed", startedAt: now - 90_000, endedAt: now - 80_000 + index }),
      ),
    ];
    return { items: trayItems(agents, [], NONE, true), finished: finishedTrayItems(agents, NONE) };
  };

  test("with 118 agents the header is pinned outside the list that scrolls, which holds every line", async () => {
    const { items, finished } = panel(2, 116);
    const { root, done } = await render(
      createElement(SubagentTray, { items, finished, working: true, waiting: new Set<string>(), onOpen: () => {} }),
      { open: true },
    );
    try {
      const tray = root.querySelector<HTMLElement>(".acpmux-running-tray")!;
      const list = tray.querySelector<HTMLElement>(".acpmux-running-tray__list")!;
      // The tray is the header, then the fold (trayMotion.tsx) with the list in it: the pinned header
      // is outside the scroller, and nothing (no View all) follows the list. The rim's resize band
      // (trayResize.ts) sits over the hat's top edge, out of the column's flow.
      expect([...tray.children].map((child) => child.className)).toEqual([
        expect.stringContaining("acpmux-running-tray__head"),
        "acpmux-running-tray__fold",
        "acpmux-running-tray__rim",
      ]);
      expect([...tray.children[1]!.children].map((child) => child.className)).toEqual(["acpmux-running-tray__list"]);
      expect(list.querySelectorAll("li").length).toBe(118);
      // Scrolling the list to its end leaves the header mounted, first, and the same node.
      const head = tray.querySelector<HTMLElement>(".acpmux-running-tray__head")!;
      list.scrollTop = 118 * 28;
      await act(async () => void list.dispatchEvent(new dom.window.Event("scroll")));
      expect(tray.firstElementChild).toBe(head);
      expect(head.isConnected).toBe(true);
      expect(head.getAttribute("aria-expanded")).toBe("true");
      // Running first, newest on top, then what ended last.
      const names = [...list.querySelectorAll(".acpmux-summary-agent__name")].map((node) => node.textContent);
      expect(names.slice(0, 3)).toEqual(["Run 1", "Run 0", "Done 115"]);
      expect(names.at(-1)).toBe("Done 0");
    } finally {
      await done();
    }
  });

  test("one of two running ending keeps the same header node, its collapse and its focus", async () => {
    const now = Date.now();
    const runs = [agent("Run 0", { startedAt: now - 9000 }), agent("Run 1", { startedAt: now - 8000 })];
    const tray = (agents: Subagent[]) =>
      createElement(SubagentTray, {
        items: trayItems(agents, [], NONE, true),
        finished: finishedTrayItems(agents, NONE),
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      });
    const { root, show, done } = await render(tray(runs));
    try {
      const head = root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      await act(async () => head.click());
      expect(head.querySelector(".acpmux-running-tray__title")?.textContent).toBe("2 subagents");
      head.focus();
      // Run 1 ends past the header's dwell (hatStep.ts PHASE_DWELL_MS), so its words change at once:
      // one runs, one ended. The header stays, the same node, focused and open.
      setSystemTime(new Date(Date.now() + PHASE_DWELL_MS + 1));
      await show(tray([runs[0]!, { ...runs[1]!, state: "completed", endedAt: now }]));
      expect(root.querySelector(".acpmux-running-tray__head")).toBe(head);
      expect(dom.window.document.activeElement).toBe(head);
      expect(head.getAttribute("aria-expanded")).toBe("true");
      expect(head.getAttribute("aria-controls")).toBe(root.querySelector(".acpmux-running-tray__list")!.id);
      // The one that ended counts after what runs (trayHeadKinds.ts).
      expect(head.querySelector(".acpmux-running-tray__title")?.textContent).toBe("1 subagent · 1 subagent done");
      await act(async () => head.click());
      expect(root.querySelectorAll(".acpmux-agent-line").length).toBe(0);
      expect(root.querySelector(".acpmux-running-tray__head")).toBe(head);
    } finally {
      setSystemTime();
      await done();
    }
    // Nothing runs, the ended lines stay: the header says what ended, never an empty title.
    const ended = panel(0, 2);
    const idle = await render(
      createElement(SubagentTray, {
        items: ended.items,
        finished: ended.finished,
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
    );
    try {
      expect(idle.root.querySelector(".acpmux-running-tray__title")?.textContent).toBe("2 subagents done");
    } finally {
      await idle.done();
    }
  });

  test("only a tool call's title becomes a command; plan prose stays as written", async () => {
    const { toolDetail, doingDetail, isCommandTitle } =
      await import("../src/agent-session/acpmux/subagents/trayDetail");
    const t = (key: string) => key;
    // ACP titles other calls in capitalized words; a shell call's title is the command as typed.
    for (const title of ["Read AgentCard.tsx", "Run cargo test -p acpmux", "Edit 2 files", "Grep retries"])
      expect(isCommandTitle(title)).toBe(false);
    for (const command of [
      "git status",
      "ls",
      "cat -n README.md",
      "make test -j4",
      "./x.sh",
      "FOO=1 bun test",
      "~/bin/x",
    ])
      expect(isCommandTitle(command)).toBe(true);
    // Without shell provenance a lowercase title needs a known program or shell structure.
    for (const prose of ["find the issue", "make a plan", "go ahead", "cat README.md"])
      expect(isCommandTitle(prose)).toBe(false);
    // A shell call's own title (ACP execute) is its command whatever it starts with.
    expect(isCommandTitle("cat README.md", true)).toBe(true);
    expect(isCommandTitle("terraform plan", true)).toBe(true);
    expect(toolDetail(t as never, "cd repo && terraform plan")).toBe("terraform plan");
    expect(toolDetail(t as never, "Read AgentCard.tsx")).toBe("Read AgentCard.tsx");
    // A plan step is prose, whatever it starts with, and is never split: only the tool part changes.
    const step = 'find the bug in `SubagentTray.tsx` · make sure --help says "a · b"';
    expect(doingDetail(t as never, step, undefined)).toBe(step);
    expect(doingDetail(t as never, `${step} · git status`, "git status")).toBe(`${step} · git status`);
    const quoted = 'echo "a \\" · git status"';
    expect(doingDetail(t as never, quoted, quoted)).toBe(quoted);
    expect(doingDetail(t as never, "Check the card · Read AgentCard.tsx", "Read AgentCard.tsx")).toBe(
      "Check the card · Read AgentCard.tsx",
    );
    // An ended agent keeps its kind in its tooltip, never a "Running …" of its last call.
    const now = Date.now();
    const ended = agent("Linter", {
      state: "completed",
      kind: "Explore",
      action: "git status",
      startedAt: now - 9000,
      endedAt: now - 1000,
    });
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: [],
        finished: finishedTrayItems([ended], NONE),
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
      { open: true },
    );
    try {
      const tooltip = root.querySelector<HTMLElement>(".acpmux-agent-line__button")!.title;
      expect(tooltip).toContain("Explore");
      expect(tooltip).not.toContain("git status");
      expect(root.querySelector(".acpmux-summary-agent__kind")).toBeNull();
    } finally {
      await done();
    }
  });

  test("what ended last leads: a late nested child lifts its parent; a chat with no time goes last", () => {
    const agents = [
      agent("old", { state: "completed", startedAt: at(0), endedAt: at(10) }),
      agent("parent", { state: "completed", startedAt: at(0), endedAt: at(5) }),
      agent("child", { parent: "parent", state: "completed", startedAt: at(1), endedAt: at(30) }),
      agent("mid", { state: "completed", startedAt: at(0), endedAt: at(20) }),
    ];
    const chats: StartedSession[] = [
      { subsession: true, sessionId: "untimed", title: "Untimed", state: "idle" },
      { subsession: true, sessionId: "first", title: "First", state: "idle", createdAt: at(1) },
      { subsession: true, sessionId: "second", title: "Second", state: "idle", createdAt: at(2) },
    ];
    expect(finishedTrayItems(agents, chats).map((item) => item.id)).toEqual([
      "parent",
      "child",
      "mid",
      "old",
      "second",
      "first",
      "untimed",
    ]);
  });

  test("a line says what the agent does in words, never a raw shell line", async () => {
    const chats: StartedSession[] = [
      {
        sessionId: "c1",
        subsession: true,
        title: "fanout-infra",
        state: "running",
        doing: "cd /Users/you/Projects/checkouts/ws/broker && sed -i '' 's/a/b/' broker.ts",
        doingTool: "cd /Users/you/Projects/checkouts/ws/broker && sed -i '' 's/a/b/' broker.ts",
      },
      {
        sessionId: "c2",
        subsession: true,
        title: "card",
        state: "running",
        doing: "Check the card · Read AgentCard.tsx",
        doingTool: "Read AgentCard.tsx",
      },
    ];
    const items = trayItems(
      [
        agent("Reviewer", {
          startedAt: Date.now(),
          action: "FOO=1 bun test test/subagent-tray.test.tsx",
          actionShell: true,
        }),
        // A progress summary is words, lowercase or not: never "Running find the bug".
        agent("Planner", { startedAt: Date.now() - 1, action: "find the bug in the fold" }),
      ],
      [],
      chats,
      true,
    );
    const { root, done } = await render(
      createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      // Four lines start folded: open them.
      await act(async () => root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!.click());
      // Four running, none waiting: the open header counts them all as running, the two chats the
      // agent started as sessions (trayHeadKinds.ts).
      expect(root.querySelector(".acpmux-running-tray__title")?.textContent).toBe("2 subagents · 2 sessions");
      // What it does is the tooltip's, in words; the line has no subtitle.
      expect(root.querySelector(".acpmux-summary-agent__kind")).toBeNull();
      const tips = [...root.querySelectorAll<HTMLElement>(".acpmux-agent-line__button")].map((node) => node.title);
      expect(tips[0]).toContain("bun test test/subagent-tray.test.tsx");
      expect(tips[0]).not.toContain("FOO=1");
      expect(tips[1]).toContain("find the bug in the fold");
      // The whole doing line is still the chat line's tooltip.
      const chat = [...root.querySelectorAll<HTMLElement>(".acpmux-agent-line__button")][2]!;
      expect(chat.title).toContain("cd /Users/you/Projects/checkouts/ws/broker");
    } finally {
      await done();
    }
  });
});

describe("a failed sub-session's line", () => {
  test("says why its chat failed, as acpmux recorded it on the chat's own session row", async () => {
    const { SubagentDoneLine } = await import("../src/agent-session/acpmux/subagents/SubagentDoneLine");
    const { SubsessionContext, SubsessionStore } = await import("../src/agent-session/acpmux/subagents/subsessions");
    const store = new SubsessionStore();
    store.set([{ sessionId: "child", startedBy: "parent", lane: "failed", laneError: "model overloaded" }]);
    const failed = agent("Overview", { state: "failed", endedAt: at(40), child: "child" });
    const { root, done } = await render(
      createElement(
        SubsessionContext.Provider,
        { value: { store, open: () => {} } },
        createElement(SubagentDoneLine, {
          row: row(`${SUBAGENT_DONE}:Overview`, SUBAGENT_DONE, 40, { subagents: [failed] }),
        }),
      ),
    );
    try {
      expect(root.querySelector(".cv-subagent-done")?.getAttribute("aria-label")).toBe(
        "Subagent failed: Overview · 30s · model overloaded",
      );
    } finally {
      await done();
    }
  });
});

describe("workflow progress in the default tray and Session Info", () => {
  const waiting = new Set<string>();
  for (const surface of ["tray", "inspector"] as const) {
    test(`${surface} updates counts and warnings without replacing another row`, async () => {
      const { SubagentsSection } = await import("../src/agent-session/acpmux/session-info/SubagentsSection");
      const workflow = agent("Review modules", { kind: "workflow", action: "Review" });
      const other = agent("Unrelated agent");
      const draw = (current: Subagent) =>
        surface === "tray"
          ? createElement(SubagentTray, {
              items: trayItems([current, other], [], NONE, true),
              working: true,
              waiting,
              onOpen: () => {},
            })
          : createElement(SubagentsSection, { agents: [current, other], waiting, onOpen: () => {} });
      const view = await render(draw(workflow), { open: true });
      try {
        expect(view.root.querySelector(".acpmux-agent-line__progress, .acpmux-agent-line__stats")).toBeNull();
        const buttons = () => [...view.root.querySelectorAll(".acpmux-agent-line__button")];
        const unrelated = buttons().find((button) => button.textContent?.includes("Unrelated agent"));
        expect(unrelated).toBeDefined();
        await view.show(
          draw({ ...workflow, agents: { done: 37, started: 101, failed: 2, queued: 4 }, tokens: 1_200_000 }),
        );
        if (surface === "inspector") {
          // Session Info's lines are lean (AgentLine `lean`): the counts are the hover card's, and an
          // update still replaces no other row.
          expect(view.root.querySelector(".acpmux-agent-line__progress, .acpmux-agent-line__stats")).toBeNull();
          expect(buttons().find((button) => button.textContent?.includes("Unrelated agent"))).toBe(unrelated);
          return;
        }
        expect(view.root.querySelectorAll(".acpmux-agent-line__progress")).toHaveLength(1);
        // Every subagent list omits usage; the dedicated Context section retains it.
        expect(view.root.querySelector(".acpmux-agent-line__progress, .acpmux-agent-line__stats")?.textContent).toBe(
          "37/101 agents · 2 failed · 4 queued",
        );
        expect(buttons().find((button) => button.textContent?.includes("Unrelated agent"))).toBe(unrelated);
        await view.show(draw({ ...workflow, agents: { done: 40, started: 101 }, tokens: 1_300_000 }));
        expect(view.root.querySelector(".acpmux-agent-line__progress, .acpmux-agent-line__stats")?.textContent).toBe(
          "40/101 agents",
        );
        expect(buttons().find((button) => button.textContent?.includes("Unrelated agent"))).toBe(unrelated);
      } finally {
        await view.done();
      }
    });
  }

  test("missing and zero progress do not fabricate counts or warnings", async () => {
    const { subagentProgress } = await import("../src/agent-session/acpmux/subagents/subagentProgress");
    const { translatorFor } = await import("../src/agent-session/acpmux/i18n");
    const t = translatorFor("en");
    expect(subagentProgress(t, "en", agent("Workflow", { kind: "workflow" }))).toEqual([]);
    expect(
      subagentProgress(
        t,
        "en",
        agent("Workflow", {
          agents: { done: 0, started: 0, failed: 0, queued: 0 },
          tokens: 0,
        }),
      ),
    ).toEqual([]);
  });
});

// Leo, 2026-11-03, on a lane a coordinator dispatched showing in its tray with a spinner: "me just
// clicking this and the fact that it automatically sends me there is kinda shittry", "like why is
// this even in the "running" in the firstr place?". The tray lists the chat's own work only: its
// subagents and the sub-sessions its agent started with start_session (acpmux `startedBy`). A lane
// `sessions new` placed carries a lineage parent (`spawnedBy`) and the `mux.parent` tag but no
// `startedBy`; it is its own chat in the sidebar. A sub-session's line opens it beside the chat
// (`onOpenSession`, the app's `chat.offer.open`), never in this pane.
const { startedSessions } = await import("../src/agent-session/acpmux/started/startedSessions");
describe("the tray lists only the chat's own work", () => {
  const entries = [
    {
      sessionId: "own",
      title: "Review the fold",
      spawnedBy: "parent",
      startedBy: "parent",
      status: "running",
      indicator: "working",
    },
    {
      sessionId: "lane",
      title: "mac-studio-ultras",
      spawnedBy: "parent",
      status: "running",
      indicator: "working",
      lane: "working",
      tags: { "mux.parent": "parent" },
    },
    { sessionId: "lane-done", title: "nightly-lane", spawnedBy: "parent", status: "idle", indicator: "done" },
  ] as never[];

  test("a dispatched lane is no tray line, running or ended; the chat's own sub-session is", () => {
    const sessions = startedSessions(entries, "parent", { doing: true });
    expect(sessions.map((session) => [session.sessionId, session.subsession ?? false])).toEqual([
      ["own", true],
      ["lane", false],
      ["lane-done", false],
    ]);
    expect(trayItems([agent("Auditor", { startedAt: Date.now() })], [], sessions, true).map((item) => item.id)).toEqual(
      ["Auditor", "own"],
    );
    expect(finishedTrayItems([], sessions).map((item) => item.id)).toEqual([]);
  });

  test("a sub-session's line opens it beside the chat, never in this pane", async () => {
    const sessions = startedSessions(entries, "parent", { doing: true });
    const opened: string[] = [];
    const { root, done } = await render(
      createElement(SubagentTray, {
        items: trayItems([], [], sessions, true),
        working: true,
        waiting: new Set<string>(),
        onOpen: (id: string) => opened.push(`here:${id}`),
        onOpenSession: (id: string) => opened.push(`beside:${id}`),
      }),
      { open: true },
    );
    try {
      // Opening the hat by its header went nowhere; only the line opens the sub-session.
      expect(opened).toEqual([]);
      const lines = [...root.querySelectorAll<HTMLElement>(".acpmux-agent-line")];
      expect(lines.map((line) => line.querySelector(".acpmux-summary-agent__name")?.textContent)).toEqual([
        "Review the fold",
      ]);
      // Its click expands it in place (Leo, 2026-11-07); its detail's Open chat opens it beside.
      await act(async () => lines[0]!.querySelector<HTMLButtonElement>("button")!.click());
      expect(opened).toEqual([]);
      await act(async () =>
        lines[0]!.closest("li")!.querySelector<HTMLButtonElement>("[data-line-detail] button")!.click(),
      );
      expect(opened).toEqual(["beside:own"]);
    } finally {
      await done();
    }
  });
});

// A subagent keeps its harness logo even when it shares the parent chat's family.
describe("subagents show their harness logos", () => {
  // Sender Badge: None draws each row's icon as before the sender badge (SenderIcon.tsx); these
  // tests pin that look.
  beforeAll(async () => {
    const { configureSenderIconLook, SENDER_ICON_BADGE_KEY } =
      await import("../src/agent-session/acpmux/subagents/senderIconLook");
    configureSenderIconLook({ [SENDER_ICON_BADGE_KEY]: "none" });
  });
  afterAll(async () => {
    const { configureSenderIconLook } = await import("../src/agent-session/acpmux/subagents/senderIconLook");
    configureSenderIconLook({});
  });
  test("same-family and inherited harnesses keep their logos alongside another family", async () => {
    pinFoldHead("counts");
    const { SubagentHarnessContext } = await import("../src/agent-session/acpmux/subagents/subagentGroupModel");
    const items = trayItems(
      [
        agent("Reviewer", { startedAt: at(10) }),
        agent("Tester", { startedAt: at(11), harness: "claude-code" }),
        agent("Porter", { startedAt: at(12), harness: "codex" }),
      ],
      [],
      NONE,
      true,
    );
    const { root, done } = await render(
      createElement(
        SubagentHarnessContext.Provider,
        { value: "claude" },
        createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
      ),
      { open: true },
    );
    try {
      const icons = [...root.querySelectorAll(".acpmux-agent-line .acpmux-lineage__icon")];
      expect(icons.length).toBe(3);
      expect(icons.every((icon) => icon.querySelector(".agent-mark"))).toBe(true);
      expect(icons.some((icon) => icon.querySelector('[data-icon="task.ai"]'))).toBe(false);
      const stack = root.querySelector(".acpmux-running-tray__stack")!;
      expect(stack.querySelectorAll(".acpmux-running-tray__stack-mark").length).toBe(3);
      expect(stack.querySelectorAll(".agent-mark").length).toBe(3);
    } finally {
      await done();
    }
  });
});

test("many live and finished commands share one terminal header mark without hiding agents", async () => {
  pinFoldHead("counts");
  const { SubagentHarnessContext } = await import("../src/agent-session/acpmux/subagents/subagentGroupModel");
  const commands = Array.from({ length: 7 }, (_, index) => command(`wait-${index}`, { command: "sleep 300" }));
  const agents = [agent("Reviewer", { harness: "claude" })];
  const items = trayItems(agents, commands, NONE, true);
  const finished = [{ kind: "command" as const, id: "done", command: command("done", { state: "completed" }) }];
  const shown = await render(
    createElement(
      SubagentHarnessContext.Provider,
      { value: "claude" },
      createElement(SubagentTray, { items, finished, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    ),
    { open: true },
  );
  try {
    const stack = shown.root.querySelector(".acpmux-running-tray__stack")!;
    expect(stack.querySelectorAll('[data-icon="terminal"]')).toHaveLength(1);
    expect(stack.querySelectorAll(".agent-mark")).toHaveLength(1);
    expect(shown.root.querySelectorAll(".acpmux-agent-line")).toHaveLength(9);
    await shown.show(
      createElement(SubagentTray, {
        items: trayItems([], commands, NONE, true),
        onOpen: () => {},
        finished,
        working: true,
        waiting: new Set<string>(),
      }),
    );
    expect(shown.root.querySelectorAll('.acpmux-running-tray__stack [data-icon="terminal"]')).toHaveLength(1);
    const olderAgents = Array.from({ length: 6 }, (_, index) =>
      agent(`Reviewer ${index}`, { harness: "claude", startedAt: at(0) }),
    );
    await shown.show(
      createElement(SubagentTray, {
        items: trayItems(olderAgents, commands, NONE, true),
        finished,
        working: true,
        waiting: new Set<string>(),
        onOpen: () => {},
      }),
    );
    expect(shown.root.querySelectorAll('.acpmux-running-tray__stack [data-icon="terminal"]')).toHaveLength(1);
    expect(shown.root.querySelectorAll(".acpmux-running-tray__stack .agent-mark")).toHaveLength(3);
  } finally {
    await shown.done();
  }
});

// The rim's drag (trayResize.ts) ends where its press does. With pointer capture the page hears most
// releases, but one let go where it never does (the window lost focus mid-drag, the button came up
// over another window) ends on the window's own blur or the next move with no button down: the
// drag lands where it reached (hatDragEnd), and later moves size nothing.
describe("the rim's drag ends on a release the page never hears", () => {
  for (const release of ["the window's blur", "a move with no button down"] as const)
    test(`${release} ends the drag at the height it reached`, async () => {
      const { setHatHeight } = await import("../src/agent-session/acpmux/subagents/trayResize");
      setHatHeight(undefined, true);
      const items = trayItems([agent("Reviewer"), agent("Tester")], [], NONE, true);
      const { root, done } = await render(
        createElement(SubagentTray, { items, working: true, waiting: new Set<string>(), onOpen: () => {} }),
        { open: true },
      );
      const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
      const capture = proto.setPointerCapture;
      proto.setPointerCapture = () => {};
      // The rim measures the list with the page's own getComputedStyle.
      const hadStyle = "getComputedStyle" in scope;
      const style = scope.getComputedStyle;
      scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
      try {
        const tray = root.querySelector<HTMLElement>(".acpmux-running-tray")!;
        const rim = tray.querySelector<HTMLElement>(".acpmux-running-tray__rim")!;
        const height = () => tray.style.getPropertyValue("--acpmux-tray-list-height");
        const pointer = (target: EventTarget, type: string, clientY: number, buttons: number) =>
          target.dispatchEvent(new dom.window.MouseEvent(type, { bubbles: true, button: 0, buttons, clientY }));
        await act(async () => {
          pointer(rim, "pointerdown", 500, 1);
          pointer(rim, "pointermove", 400, 1);
        });
        expect(height()).not.toBe("");
        expect(tray.hasAttribute("data-dragging")).toBe(true);
        await act(async () => {
          if (release === "the window's blur") dom.window.dispatchEvent(new dom.window.FocusEvent("blur"));
          else pointer(dom.window.document.body, "pointermove", 400, 0);
        });
        expect(tray.hasAttribute("data-dragging")).toBe(false);
        const landed = height();
        expect(landed).not.toBe("");
        // Over the rim again with a button down from elsewhere: no drag follows it.
        await act(async () => void pointer(rim, "pointermove", 300, 1));
        expect(height()).toBe(landed);
        expect(tray.hasAttribute("data-dragging")).toBe(false);
      } finally {
        proto.setPointerCapture = capture;
        if (hadStyle) scope.getComputedStyle = style;
        else delete scope.getComputedStyle;
        setHatHeight(undefined, true);
        await done();
      }
    });
});

// The `tally` arm, the default (trayFoldHead.experiment.ts; Leo, 2026-11-23: "just listing the # of each
// type of ongoing thing would be better. symbol for subagents, potentially per harness, then whatever
// other commands with their own symbols"; ""running" doesn't need text").
describe("the tally header", () => {
  test("each kind is its mark and its number, subagents per harness, no words", async () => {
    pinFoldHead("tally");
    const now = Date.now();
    const few = trayItems(
      [
        agent("A", { startedAt: now - 5000, harness: "claude" }),
        agent("B", { startedAt: now - 4000, harness: "claude" }),
        agent("C", { startedAt: now - 3500, harness: "codex" }),
      ],
      [command("bg1", { command: "bun run dev", startedAt: now - 3000 })],
      NONE,
      true,
    );
    const shown = await render(
      createElement(SubagentTray, { items: few, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      const kinds = [...head.querySelectorAll<HTMLElement>(".acpmux-running-tray__kind")];
      expect(kinds.map((kind) => [kind.dataset.kind, kind.textContent])).toEqual([
        ["agents:codex", "1"],
        ["agents:claude", "2"],
        ["servers", "1"],
      ]);
      // A reader still hears what each number counts; nothing says running.
      expect(kinds.map((kind) => kind.getAttribute("aria-label"))).toEqual(["1 subagent", "2 subagents", "1 server"]);
      expect(head.textContent).not.toMatch(/running/i);
      expect(head.querySelector(".acpmux-running-tray__kind-sep")).toBeNull();
      expect(head.querySelector("[data-tray-faces], .acpmux-hat-faces")).toBeNull();
    } finally {
      await shown.done();
    }
  });

  test("a lone running subagent is counted too: no step words swap in", async () => {
    pinFoldHead("tally");
    const one = trayItems(
      [agent("Solo", { startedAt: Date.now() - 5000, action: "Running a command" })],
      [],
      NONE,
      true,
    );
    const shown = await render(
      createElement(SubagentTray, { items: one, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      expect(head.hasAttribute("data-lone")).toBe(false);
      expect(head.querySelector(".acpmux-running-tray__latest")).toBeNull();
      expect(head.querySelector(".acpmux-running-tray__kinds")?.textContent).toBe("1");
      expect(head.textContent).not.toContain("Running a command");
    } finally {
      await shown.done();
    }
  });

  test("ended work counts only when it failed, in the danger tone", async () => {
    pinFoldHead("tally");
    const now = Date.now();
    const items = trayItems([agent("Live", { startedAt: now - 5000 })], [], NONE, true);
    const finished = finishedTrayItems(
      [
        agent("Fine", { state: "completed", startedAt: now - 9000, endedAt: now - 8000 }),
        agent("Broke", { state: "failed", startedAt: now - 9000, endedAt: now - 7000 }),
      ],
      NONE,
    );
    const shown = await render(
      createElement(SubagentTray, { items, finished, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      const kinds = [...head.querySelectorAll<HTMLElement>(".acpmux-running-tray__kind")];
      expect(kinds.map((kind) => [kind.dataset.kind, kind.dataset.tone ?? "", kind.textContent])).toEqual([
        ["agents:", "", "1"],
        ["failed", "failed", "1"],
      ]);
    } finally {
      await shown.done();
    }
  });
});

// The `summary` arm, the default (trayFoldHead.experiment.ts, HeadSummary.tsx; Leo, 2026-11-23: "this 2
// is too bare. it being alone, it's just bad. ... x subagents running y commands running etc with full
// text when you have space and it gradually shrinks when there is none").
describe("the summary header", () => {
  const proto = dom.window.HTMLElement.prototype;
  /// Lays the probe out as a browser would, 7 px a character and 12 px a mark, in a line `line` px wide.
  function layOut(line: number): () => void {
    Object.defineProperty(proto, "getBoundingClientRect", {
      configurable: true,
      value(this: HTMLElement) {
        const text = this.dataset.text ?? this.querySelector<HTMLElement>("[data-text]")?.dataset.text ?? "";
        const mark = this.dataset.form ? 12 + 4 : 0;
        const gap = this.dataset.probe === "gap" ? 12 : 0;
        const width = text.length * 7 + mark + gap;
        return { x: 0, y: 0, top: 0, left: 0, right: width, bottom: 10, width, height: 10, toJSON: () => ({}) };
      },
    });
    Object.defineProperty(proto, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-running-tray__summary-line") ? line : 0;
      },
    });
    return () => {
      delete (proto as { getBoundingClientRect?: unknown }).getBoundingClientRect;
      delete (proto as { clientWidth?: unknown }).clientWidth;
    };
  }
  const three = () => {
    const now = Date.now();
    return trayItems(
      [
        agent("A", { startedAt: now - 5000, harness: "claude", task: "Review the tray columns" }),
        agent("B", { startedAt: now - 4000, harness: "claude" }),
      ],
      [command("bg1", { command: "bun run dev", startedAt: now - 3000 })],
      NONE,
      true,
    );
  };
  const kindsOf = (head: HTMLElement) =>
    [...head.querySelectorAll<HTMLElement>(".acpmux-running-tray__summary-line > * > .acpmux-running-tray__kind")].map(
      (kind) => [kind.dataset.kind, kind.dataset.form, kind.textContent],
    );

  test("with room, every kind in words; a reader hears the long form", async () => {
    pinFoldHead("summary");
    const shown = await render(
      createElement(SubagentTray, { items: three(), working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      const title = head.querySelector<HTMLElement>(".acpmux-running-tray__summary")!;
      expect(title.dataset.summary).toBe("long");
      // The probe's words are CSS content: the header's text is only what it draws.
      expect(title.textContent).toBe("2 subagents running · 1 server running");
      expect(kindsOf(head)).toEqual([
        ["agents:claude", "long", "2 subagents running"],
        ["servers", "long", "1 server running"],
      ]);
      expect(
        [...head.querySelectorAll<HTMLElement>(".acpmux-running-tray__summary-line > * > [aria-label]")].map((kind) =>
          kind.getAttribute("aria-label"),
        ),
      ).toEqual(["2 subagents running", "1 server running"]);
    } finally {
      await shown.done();
    }
  });

  test("a lone subagent reads its task, never a bare 1", async () => {
    pinFoldHead("summary");
    const one = trayItems(
      [agent("Solo", { startedAt: Date.now() - 5000, task: "Bisect the fold test" })],
      [],
      NONE,
      true,
    );
    const shown = await render(
      createElement(SubagentTray, { items: one, working: true, waiting: new Set<string>(), onOpen: () => {} }),
    );
    try {
      const head = shown.root.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
      const title = head.querySelector<HTMLElement>(".acpmux-running-tray__summary")!;
      expect(title.dataset.summary).toBe("named");
      expect(title.textContent).toBe("Bisect the fold test");
      expect(head.querySelector(".acpmux-running-tray__summary-line [aria-label]")?.getAttribute("aria-label")).toBe(
        "1 subagent running · Bisect the fold test",
      );
    } finally {
      await shown.done();
    }
  });

  for (const [width, form, text] of [
    [400, "long", "2 subagents running · 1 server running"],
    // "2 subagents · 1 server": 11 + 8 characters, two marks and a separator.
    [200, "short", "2 subagents · 1 server"],
    [80, "count", "21"],
    // The two counts need 58 px; one count, a gap and "+99" 56.
    [57, "count", "2+1"],
  ] as const) {
    test(`at ${width} px the whole line takes the ${form} step`, async () => {
      pinFoldHead("summary");
      const restore = layOut(width);
      const shown = await render(
        createElement(SubagentTray, { items: three(), working: true, waiting: new Set<string>(), onOpen: () => {} }),
      );
      try {
        const title = shown.root.querySelector<HTMLElement>(".acpmux-running-tray__summary")!;
        expect(title.dataset.summary).toBe(form);
        expect(title.textContent).toBe(text);
        if (width === 57) {
          const more = title.querySelector<HTMLElement>(".acpmux-running-tray__summary-more")!;
          expect(more.getAttribute("aria-label")).toBe("1 server running");
        }
      } finally {
        await shown.done();
        restore();
      }
    });
  }
});
