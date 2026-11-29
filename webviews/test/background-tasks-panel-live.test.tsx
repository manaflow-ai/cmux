// l10n-allow-file: test fixture names, not shipped UI.
// The Background tasks panel (backgroundTasks/BackgroundTasksPanel.tsx): a group whose own agent
// ended still runs while a nested agent of it does (spinner, live time, open at first), and a
// transcript opened before acpmux streamed any of its rows mounts one window of the rows that
// arrive, not every row.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { BackgroundGroup } from "../src/agent-session/acpmux/backgroundTasks/backgroundTasks";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { backgroundGroups } = await importWithDom(
  () => import("../src/agent-session/acpmux/backgroundTasks/backgroundTasks"),
);
const { SUBAGENTS } = await importWithDom(() => import("../src/agent-session/acpmux/subagents/subagentFold"));
const { BackgroundTasksPanel } = await importWithDom(
  () => import("../src/agent-session/acpmux/backgroundTasks/BackgroundTasksPanel"),
);
const { SubagentTranscript } = await importWithDom(
  () => import("../src/agent-session/acpmux/backgroundTasks/SubagentTranscript"),
);
const { NestedAgents, WINDOW } = await importWithDom(
  () => import("../src/agent-session/acpmux/backgroundTasks/subagentTranscriptModel"),
);

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    CSS: { escape: (value: string) => value },
    MutationObserver: dom.window.MutationObserver,
    localStorage: dom.window.localStorage,
    StorageEvent: dom.window.StorageEvent,
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const rows = (n: number): AcpmuxRow[] =>
  Array.from({ length: n }, (_, index) => ({ id: `r${index}`, version: 1, at: index, kind: "assistant", text: "x" }));

test("a group whose agent ended runs while its nested agent does", async () => {
  const container = installDom();
  const group: BackgroundGroup = {
    id: "agent:a",
    kind: "agent",
    name: "Parent agent",
    state: "done",
    startedAt: 1_000,
    endedAt: 2_000,
    running: [{ id: "b", kind: "agent", title: "Nested agent", state: "running", startedAt: 1_500, agentId: "b" }],
    finished: [],
    total: 1,
    failed: 0,
    agentId: "a",
  };
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel groups={[group]} onClearFinished={() => {}} onExpand={() => {}} onClose={() => {}} />,
    ),
  );
  const block = container.querySelector<HTMLElement>('[data-group="agent:a"]')!;
  expect(block.querySelector<HTMLElement>(".acpmux-bg__row")?.dataset.state).toBe("running");
  // What runs draws no running symbol, only its time (Leo, 2026-11-03: "do we really need a running
  // symbol vs just having the time and a square stop button?").
  expect(block.querySelector(".cv-spinner")).toBeNull();
  expect(block.querySelector(".acpmux-bg__row .acpmux-bg__time")?.textContent).not.toBe("");
  // Its nested agent is one of its tasks, listed in its transcript, not counted on its row.
  expect(block.querySelector(".acpmux-bg__row")?.textContent).not.toContain("task");
});

test("an agent's row keeps what its transcript cannot open: a nested workflow's agents and its commands", async () => {
  const container = installDom();
  const group: BackgroundGroup = {
    id: "agent:a",
    kind: "agent",
    name: "Parent agent",
    state: "done",
    startedAt: 1_000,
    endedAt: 9_000,
    running: [],
    finished: [
      { id: "tool", kind: "tool", title: "Read a file", state: "done", startedAt: 1_100, endedAt: 1_200, agentId: "a" },
      {
        id: "wf-agent",
        kind: "agent",
        title: "Review the diff",
        state: "done",
        startedAt: 2_000,
        endedAt: 3_000,
        workflow: { pane: "wf-pane", agent: {} as never },
      },
      {
        id: "cmd",
        kind: "command",
        title: "Run the tests",
        state: "done",
        startedAt: 4_000,
        endedAt: 5_000,
        command: "bun test",
      },
    ],
    total: 3,
    failed: 0,
    agentId: "a",
  };
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel
        groups={[group]}
        workflow={{ sessionId: "chat", chat: "This chat", connection: "connected", read: () => new Promise(() => {}) }}
        onClearFinished={() => {}}
        onExpand={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  await act(async () =>
    container.querySelector<HTMLElement>('[data-section="finished"] .acpmux-bg__section-head')!.click(),
  );
  const kids = container.querySelector('[data-group="agent:a"] .acpmux-bg__kids')!;
  expect(kids).not.toBeNull();
  // The workflow's agent and the command stay reachable; the tool call is in the agent's transcript.
  expect(kids.textContent).toContain("Review the diff");
  expect(kids.textContent).toContain("Run the tests");
  expect(kids.textContent).not.toContain("Read a file");
  const workflowAgent = [...kids.querySelectorAll<HTMLButtonElement>(".acpmux-bg__row-open")].find((button) =>
    button.textContent?.includes("Review the diff"),
  );
  expect(workflowAgent?.disabled).toBe(false);
});

test("a transcript opened before its rows arrive mounts one window of them", async () => {
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={[]} running />));
  await act(async () => root!.render(<SubagentTranscript rows={rows(500)} running />));
  expect(container.querySelectorAll("[data-row-id]").length).toBe(WINDOW);
});

test("a transcript that follows its newest row keeps its mounted rows bounded as rows stream in", async () => {
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(60)} running />));
  await act(async () => root!.render(<SubagentTranscript rows={rows(400)} running />));
  expect(container.querySelectorAll("[data-row-id]").length).toBeLessThanOrEqual(2 * WINDOW);
});

test("a finished command with no known end shows no time that keeps counting", async () => {
  const container = installDom();
  const group: BackgroundGroup = {
    id: "commands",
    kind: "commands",
    name: "This chat",
    state: "done",
    startedAt: 1_000,
    running: [],
    finished: [{ id: "c", kind: "command", title: "bun test", state: "done", startedAt: 1_000 }],
    total: 1,
    failed: 0,
  };
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel groups={[group]} onClearFinished={() => {}} onExpand={() => {}} onClose={() => {}} />,
    ),
  );
  // Finished starts folded, as Claude Desktop's panel opens (Leo, 2026-11-07): open it first.
  const finished = container.querySelector<HTMLElement>('[data-section="finished"] .acpmux-bg__section-head')!;
  await act(async () => finished.click());
  const times = [...container.querySelectorAll(".acpmux-bg__time")].map((node) => node.textContent ?? "");
  expect(times.length).toBeGreaterThan(0);
  expect(times.every((text) => text === "")).toBe(true);
});

// https://github.com/manaflow-ai/cmux/issues/66754: two running `acpmux pr-wait 66622` rows each opened a
// Shell box with the whole line, `$(git rev-parse HEAD)` included, as their title and body. A
// running command is one line until opened; a substitution line no description names reads as its
// rule; a plain line and a described one keep their own words.
test("running commands are one folded line each, titled without the shell's substitution", async () => {
  const container = installDom();
  const wait = 'acpmux pr-wait 66622 --repo manaflow-ai/cmux --sha "$(git rev-parse HEAD)" --timeout 3600';
  const groups = backgroundGroups({
    rows: [],
    commands: [
      { id: "w", toolCallId: "w", command: wait, state: "running", startedAt: 1_000, processId: "p1" },
      { id: "b", toolCallId: "b", command: "bun test", state: "running", startedAt: 2_000, processId: "p2" },
      {
        id: "d",
        toolCallId: "d",
        command: `cd ~/x && ${wait}`,
        description: "Wait for the rebased head's CI",
        state: "running",
        startedAt: 3_000,
        processId: "p3",
      },
    ],
    sessions: [],
    chatName: "This chat",
  });
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel
        groups={groups}
        readsOutput={false}
        onClearFinished={() => {}}
        onExpand={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  const cards = [...container.querySelectorAll<HTMLElement>(".acpmux-bg__command")];
  expect(cards.map((card) => card.querySelector(".acpmux-bg__label")?.textContent)).toEqual([
    "Waiting on cmux#66622 checks",
    "bun test",
    "Wait for the rebased head's CI",
  ]);
  // Folded: no card draws its command until it is opened.
  expect(cards.every((card) => !card.hasAttribute("data-open"))).toBe(true);
  expect(container.querySelector(".acpmux-bg__command-body")).toBeNull();
  await act(async () => cards[0]!.querySelector<HTMLElement>(".acpmux-bg__row-open")!.click());
  expect(cards[0]!.getAttribute("data-open")).toBe("true");
  // Opened, the command reads as typed.
  expect(cards[0]!.querySelector(".acpmux-bg__command-line")?.textContent).toContain("$(git rev-parse HEAD)");
});

test("a workflow agent opened from the panel draws its transcript, loading first, never a blank pane", async () => {
  const container = installDom();
  const workflow = {
    id: "wf-node",
    parent: null,
    name: "Workflow",
    kind: "workflow",
    state: "running",
    startedAt: 1_000,
    runId: "wf_demo",
    workflowAgents: new Map([
      [1, { index: 1, label: "review", agentId: "review", state: "running", startedAt: 1_100 }],
    ]),
  };
  const groups = backgroundGroups({
    rows: [{ id: "s", version: 1, at: 0, kind: SUBAGENTS, subagents: [workflow as never] }],
    commands: [],
    sessions: [],
    chatName: "This chat",
    sessionId: "chat",
  });
  let resolve!: (value: unknown) => void;
  const reads: unknown[] = [];
  const read = (request: unknown) => {
    reads.push(request);
    return new Promise<unknown>((done) => (resolve = done));
  };
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel
        groups={groups}
        workflow={{ sessionId: "chat", chat: "This chat", connection: "connected", read }}
        onClearFinished={() => {}}
        onExpand={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  const task = [...container.querySelectorAll<HTMLButtonElement>(".acpmux-bg__row-open")].find((button) =>
    button.textContent?.includes("review"),
  );
  expect(task).toBeDefined();
  expect(task!.disabled).toBe(false);
  await act(async () => task!.click());
  const transcript = container.querySelector(".acpmux-bg__transcript")!;
  expect(transcript).not.toBeNull();
  // The click's own frame shows the loading state, not an empty pane.
  expect(transcript.textContent).toContain("Loading");
  expect(reads).toEqual([{ sessionId: "chat", runId: "wf_demo", agentId: "review" }]);
  await act(async () =>
    resolve({
      start: 0,
      end: 1,
      lines: 1,
      truncated: false,
      updates: [{ sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Reviewed the diff" } }],
    }),
  );
  expect(transcript.textContent).toContain("Reviewed the diff");
  expect(transcript.textContent).not.toContain("Loading");
});

test("a workflow named in a subagent's transcript opens no empty transcript", async () => {
  const container = installDom();
  const opened: string[] = [];
  const workflowRow: AcpmuxRow = {
    id: "w",
    version: 1,
    at: 0,
    kind: SUBAGENTS,
    subagents: [{ id: "wf", parent: "a", name: "Workflow", kind: "workflow", state: "running", startedAt: 1 }],
  };
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <NestedAgents.Provider value={{ open: (id) => opened.push(id) }}>
        <SubagentTranscript rows={[workflowRow]} running />
      </NestedAgents.Provider>,
    ),
  );
  const line = container.querySelector<HTMLButtonElement>(".acpmux-bg__row-open")!;
  expect(line.disabled).toBe(true);
  await act(async () => line.click());
  expect(opened).toEqual([]);
});

test("a workflow agent's transcript loads its older history when the reader scrolls to the top", async () => {
  const container = installDom();
  const observers: { fire(): void }[] = [];
  scope.IntersectionObserver = class {
    constructor(private readonly callback: (entries: { isIntersecting: boolean }[]) => void) {}
    observe() {
      observers.push({ fire: () => this.callback([{ isIntersecting: true }]) });
    }
    disconnect() {}
  };
  saved.set("IntersectionObserver", undefined);
  const workflow = {
    id: "wf-node",
    parent: null,
    name: "Workflow",
    kind: "workflow",
    state: "running",
    startedAt: 1_000,
    runId: "wf_demo",
    workflowAgents: new Map([
      [1, { index: 1, label: "review", agentId: "review", state: "running", startedAt: 1_100 }],
    ]),
  };
  const groups = backgroundGroups({
    rows: [{ id: "s", version: 1, at: 0, kind: SUBAGENTS, subagents: [workflow as never] }],
    commands: [],
    sessions: [],
    chatName: "This chat",
    sessionId: "chat",
  });
  const text = (value: string) => ({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: value } });
  const reads: Record<string, unknown>[] = [];
  const read = async (request: Record<string, unknown>) => {
    reads.push(request);
    return request.before === undefined
      ? { start: 200, end: 400, lines: 400, truncated: false, updates: [text("The newest page")] }
      : { start: 0, end: 200, lines: 400, truncated: false, updates: [text("The oldest page")] };
  };
  const pane = 'workflow:["chat","wf_demo","review"]';
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel
        groups={groups}
        initialDrill={{ agentId: pane, workflow: true }}
        workflow={{ sessionId: "chat", chat: "This chat", connection: "connected", read: read as never }}
        onClearFinished={() => {}}
        onExpand={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  const transcript = container.querySelector(".acpmux-bg__transcript")!;
  expect(transcript.textContent).toContain("The newest page");
  expect(observers.length).toBeGreaterThan(0);
  await act(async () => observers.at(-1)!.fire());
  expect(reads.at(-1)).toMatchObject({ before: 200 });
  expect(transcript.textContent).toContain("The oldest page");
});

test("a transcript replaced by fewer rows shows all of them, not only the last", async () => {
  const container = installDom();
  const fresh = (n: number): AcpmuxRow[] =>
    Array.from({ length: n }, (_, index) => ({ id: `n${index}`, version: 2, at: index, kind: "assistant", text: "y" }));
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(500)} running />));
  await act(async () => root!.render(<SubagentTranscript rows={fresh(30)} running />));
  expect(container.querySelectorAll("[data-row-id]").length).toBe(30);
});

test("older workflow text merged into the first row keeps what the reader sees in place", async () => {
  const container = installDom();
  const observers: { fire(): void }[] = [];
  scope.IntersectionObserver = class {
    constructor(private readonly callback: (entries: { isIntersecting: boolean }[]) => void) {}
    observe() {
      observers.push({ fire: () => this.callback([{ isIntersecting: true }]) });
    }
    disconnect() {}
  };
  saved.set("IntersectionObserver", undefined);
  let loaded = false;
  const row = (): AcpmuxRow => ({
    id: "r0",
    version: loaded ? 2 : 1,
    at: 0,
    kind: "assistant",
    text: loaded ? "Older text read from the page before. The newest text." : "The newest text.",
  });
  let rerender: () => Promise<void> = async () => {};
  const loadOlder = async () => {
    loaded = true;
    await rerender();
  };
  root = createRoot(container);
  rerender = () =>
    act(async () => root!.render(<SubagentTranscript rows={[row()]} running={false} onLoadOlder={loadOlder} />));
  await rerender();
  const view = container.querySelector<HTMLElement>(".acpmux-bg__transcript")!;
  // One pixel per character of text; scrollTop as a plain value (JSDOM lays nothing out).
  Object.defineProperty(view, "scrollHeight", { get: () => (view.textContent ?? "").length * 10 });
  Object.defineProperty(view, "clientHeight", { value: 40 });
  let top = 0;
  Object.defineProperty(view, "scrollTop", { get: () => top, set: (value: number) => (top = value) });
  top = 20;
  view.dispatchEvent(new window.Event("scroll"));
  const fromBottom = view.scrollHeight - top;
  // The row count stays one: the older text merged into the row the reader was reading.
  await act(async () => observers.at(-1)!.fire());
  await act(async () => {});
  expect(container.querySelectorAll("[data-row-id]").length).toBe(1);
  expect(view.scrollHeight - top).toBe(fromBottom);
});

test("a paused workflow named in a transcript shows no spinner and no stop", async () => {
  const container = installDom();
  const row: AcpmuxRow = {
    id: "w",
    version: 1,
    at: 0,
    kind: SUBAGENTS,
    subagents: [
      { id: "wf", parent: "a", name: "Workflow", kind: "workflow", state: "running", paused: true, startedAt: 1 },
    ],
  };
  const nested = { open: () => {}, stop: () => <button type="button" className="probe-stop" aria-label="Stop" /> };
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <NestedAgents.Provider value={nested}>
        <SubagentTranscript rows={[row]} running={false} />
      </NestedAgents.Provider>,
    ),
  );
  expect(container.querySelector(".cv-spinner")).toBeNull();
  expect(container.querySelector(".probe-stop")).toBeNull();
});

test("turning workflows off while a workflow agent's transcript shows steps back to the list", async () => {
  const container = installDom();
  const props = { groups: [], onClearFinished() {}, onExpand() {}, onClose() {} };
  const pane = 'workflow:["chat","wf_demo","review"]';
  const reads = {
    sessionId: "chat",
    chat: "This chat",
    connection: "connected",
    read: () => new Promise<never>(() => {}),
  };
  root = createRoot(container);
  await act(async () =>
    root!.render(<BackgroundTasksPanel {...props} initialDrill={{ agentId: pane, workflow: true }} workflow={reads} />),
  );
  expect(container.querySelector(".acpmux-bg__transcript")).not.toBeNull();
  await act(async () =>
    root!.render(<BackgroundTasksPanel {...props} initialDrill={{ agentId: pane, workflow: true }} />),
  );
  expect(container.querySelector<HTMLElement>(".acpmux-bg__list")!.hidden).toBe(false);
});

/// IntersectionObservers that a test fires by hand, by the sentinel they watch.
function manualObservers() {
  const watching = new Map<Element, () => void>();
  scope.IntersectionObserver = class {
    constructor(private readonly callback: (entries: { isIntersecting: boolean }[]) => void) {}
    observe(target: Element) {
      watching.set(target, () => this.callback([{ isIntersecting: true }]));
    }
    disconnect() {
      for (const [target, fire] of watching) if (fire === undefined) watching.delete(target);
    }
  };
  saved.set("IntersectionObserver", undefined);
  return (container: HTMLElement, which: "first" | "last") => {
    const sentinels = [...container.querySelectorAll(".acpmux-bg__sentinel")];
    const sentinel = which === "first" ? sentinels[0] : sentinels.at(-1);
    const fire = sentinel && watching.get(sentinel);
    if (!fire) throw new Error(`no ${which} sentinel watched`);
    return act(async () => fire());
  };
}

test("paging up and down from a task opened early in a long transcript keeps the mounted rows bounded", async () => {
  const container = installDom();
  const page = manualObservers();
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(2000)} running={false} anchor="r1000" />));
  for (let step = 0; step < 6; step += 1) {
    await page(container, "first");
    expect(container.querySelectorAll("[data-row-id]").length).toBeLessThanOrEqual(2 * WINDOW);
  }
  for (let step = 0; step < 12; step += 1) {
    await page(container, "last");
    expect(container.querySelectorAll("[data-row-id]").length).toBeLessThanOrEqual(2 * WINDOW);
  }
});

test("a workflow agent's long first page mounts one window, not every row", async () => {
  const container = installDom();
  const text = (value: string) => ({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: value } });
  const prompt = (value: string) => ({ sessionUpdate: "user_message_chunk", content: { type: "text", text: value } });
  let resolve!: (value: unknown) => void;
  const read = () => new Promise<unknown>((done) => (resolve = done));
  const pane = 'workflow:["chat","wf_demo","review"]';
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <BackgroundTasksPanel
        groups={[]}
        initialDrill={{ agentId: pane, workflow: true }}
        workflow={{ sessionId: "chat", chat: "This chat", connection: "connected", read }}
        onClearFinished={() => {}}
        onExpand={() => {}}
        onClose={() => {}}
      />,
    ),
  );
  expect(container.querySelector(".acpmux-bg__transcript")!.textContent).toContain("Loading");
  // Every row ever mounted, those a commit trimmed right after included.
  let most = 0;
  const watch = new window.MutationObserver((records) => {
    for (const record of records)
      for (const node of record.addedNodes)
        if (node instanceof window.HTMLElement)
          most += (node.matches("[data-row-id]") ? 1 : 0) + node.querySelectorAll("[data-row-id]").length;
  });
  watch.observe(container, { childList: true, subtree: true });
  const updates = Array.from({ length: 300 }, (_, index) => [prompt(`Ask ${index}`), text(`Answer ${index}`)]).flat();
  await act(async () => resolve({ start: 0, end: updates.length, lines: updates.length, truncated: false, updates }));
  watch.disconnect();
  expect(container.querySelectorAll("[data-row-id]").length).toBeGreaterThan(0);
  expect(most).toBeLessThanOrEqual(WINDOW);
});

/// Lays the transcript out as a tall view scrolled to its top, so the reader is not at the bottom.
function scrolledUp(container: HTMLElement) {
  const view = container.querySelector<HTMLElement>(".acpmux-bg__transcript")!;
  Object.defineProperty(view, "scrollHeight", { get: () => 100_000 });
  Object.defineProperty(view, "clientHeight", { value: 400 });
  let top = 0;
  Object.defineProperty(view, "scrollTop", { get: () => top, set: (value: number) => (top = value) });
  view.dispatchEvent(new window.Event("scroll"));
}

const mountedIds = (container: HTMLElement) =>
  [...container.querySelectorAll<HTMLElement>("[data-row-id]")].map((row) => row.dataset.rowId!);

test("older workflow history read above the mounted rows keeps the rows the reader was on mounted", async () => {
  const container = installDom();
  const page = manualObservers();
  const older = Array.from({ length: 200 }, (_, index) => ({
    id: `o${index}`,
    version: 1,
    at: index,
    kind: "assistant" as const,
    text: "older",
  }));
  let current: AcpmuxRow[] = rows(120);
  let rerender: () => Promise<void> = async () => {};
  const loadOlder = async () => {
    current = [...older, ...current];
    await rerender();
  };
  root = createRoot(container);
  rerender = () =>
    act(async () => root!.render(<SubagentTranscript rows={current} running={false} onLoadOlder={loadOlder} />));
  await rerender();
  scrolledUp(container);
  // Page up to the first row, then read the page before it.
  await page(container, "first");
  const before = mountedIds(container);
  expect(before[0]).toBe("r0");
  await page(container, "first");
  await act(async () => {});
  expect(current.length).toBe(320);
  expect(mountedIds(container)).toEqual(before);
});

test("rows streaming in while the reader is scrolled up keep the mounted rows bounded", async () => {
  const container = installDom();
  const page = manualObservers();
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(60)} running />));
  scrolledUp(container);
  for (const n of [100, 200, 400]) {
    await act(async () => root!.render(<SubagentTranscript rows={rows(n)} running />));
    expect(container.querySelectorAll("[data-row-id]").length).toBeLessThanOrEqual(2 * WINDOW);
  }
  // What the reader was on stays mounted, and paging down reaches the newest row.
  expect(mountedIds(container)[0]).toBe("r0");
  for (let step = 0; step < 8 && !mountedIds(container).includes("r399"); step += 1) {
    await page(container, "last");
    expect(container.querySelectorAll("[data-row-id]").length).toBeLessThanOrEqual(2 * WINDOW);
  }
  expect(mountedIds(container)).toContain("r399");
});

test("a reply that stops streaming without a new version redraws as settled", async () => {
  const container = installDom();
  const reply = (streaming: boolean): AcpmuxRow[] => [
    { id: "r0", version: 1, at: 0, kind: "assistant", text: "| a | b |\n| - | - |\n| 1 | 2 |", streaming },
  ];
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={reply(true)} running />));
  await act(async () => root!.render(<SubagentTranscript rows={reply(false)} running={false} />));
  const fresh = container.ownerDocument.createElement("div");
  const freshRoot = createRoot(fresh);
  await act(async () => freshRoot.render(<SubagentTranscript rows={reply(false)} running={false} />));
  expect(container.querySelector("[data-row-id]")!.innerHTML).toBe(fresh.querySelector("[data-row-id]")!.innerHTML);
  await act(async () => freshRoot.unmount());
});

// Streaming can draw fewer blocks with no row removed: two work rows with one call each are two lines,
// and the second's next call folds them into one run (subagentTranscriptModel.ts transcriptBlocks).
// That is not a transcript cut short, so the window the reader opened on stays where it is.
test("work rows that fold into one run as a call arrives keep an anchored window in place", async () => {
  const container = installDom();
  const call = (id: string) => ({
    kind: "tool" as const,
    text: id,
    tool: { id, title: id, kind: "execute", status: "completed" },
  });
  const tail = (second: boolean): AcpmuxRow[] => [
    { id: "w0", version: 1, at: 500, kind: "activity", items: [call("c0")] },
    {
      id: "w1",
      version: second ? 2 : 1,
      at: 501,
      kind: "activity",
      items: second ? [{ kind: "thought", text: "…" }, call("c1")] : [{ kind: "thought", text: "…" }],
    },
  ];
  root = createRoot(container);
  await act(async () =>
    root!.render(<SubagentTranscript rows={[...rows(500), ...tail(false)]} running anchor="r20" />),
  );
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
  await act(async () => root!.render(<SubagentTranscript rows={[...rows(500), ...tail(true)]} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
});

// A transcript cut short (rows removed) still takes its window again from the rows that are left.
test("a transcript cut short under an anchored window takes the newest window", async () => {
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(500)} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
  await act(async () => root!.render(<SubagentTranscript rows={rows(300)} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r299"]')).not.toBeNull();
  expect(container.querySelectorAll("[data-row-id]").length).toBe(WINDOW);
});

// A row removed while the block count holds (a run of two rows cut to one lone call: one block either
// way) is still a transcript cut short: the window is taken again from the rows that are left.
test("a row removed from a folded run under an anchored window takes the newest window", async () => {
  const container = installDom();
  const call = (id: string) => ({
    kind: "tool" as const,
    text: id,
    tool: { id, title: id, kind: "execute", status: "completed" },
  });
  const w0: AcpmuxRow = { id: "w0", version: 1, at: 500, kind: "activity", items: [call("c0")] };
  const w1: AcpmuxRow = { id: "w1", version: 1, at: 501, kind: "activity", items: [call("c1")] };
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={[...rows(500), w0, w1]} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
  // The same 501 blocks before (500 replies, then the run w0+w1) and after (500 replies, then w0 alone).
  await act(async () => root!.render(<SubagentTranscript rows={[...rows(500), w0]} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r20"]')).toBeNull();
  expect(container.querySelector('[data-row-id="w0"]')).not.toBeNull();
});

// A fold above the window and a reply appended below in one update: the block count holds, but every
// block after the fold moved up by one. The window keeps the rows it mounted (review of #39499).
test("a fold above an anchored window with a reply appended below keeps the window's rows", async () => {
  const container = installDom();
  const call = (id: string) => ({
    kind: "tool" as const,
    text: id,
    tool: { id, title: id, kind: "execute", status: "completed" },
  });
  const w0: AcpmuxRow = { id: "w0", version: 1, at: 0, kind: "activity", items: [call("c0")] };
  const w1 = (folded: boolean): AcpmuxRow => ({
    id: "w1",
    version: folded ? 2 : 1,
    at: 0,
    kind: "activity",
    items: folded ? [{ kind: "thought", text: "…" }, call("c1")] : [{ kind: "thought", text: "…" }],
  });
  const later: AcpmuxRow = { id: "later", version: 1, at: 9_999, kind: "assistant", text: "later" };
  root = createRoot(container);
  // r20 is block 22; its window starts 15 blocks up, at r5.
  await act(async () => root!.render(<SubagentTranscript rows={[w0, w1(false), ...rows(500)]} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r5"]')).not.toBeNull();
  await act(async () =>
    root!.render(<SubagentTranscript rows={[w0, w1(true), ...rows(500), later]} running anchor="r20" />),
  );
  expect(container.querySelector('[data-row-id="r5"]')).not.toBeNull();
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
});

// Rows replaced by as many new ones (a fresh page of the same length): a transcript replaced, so the
// window is taken from the newest rows.
test("a transcript replaced by as many new rows takes the newest window", async () => {
  const container = installDom();
  const fresh = (n: number): AcpmuxRow[] =>
    Array.from({ length: n }, (_, index) => ({ id: `n${index}`, version: 2, at: index, kind: "assistant", text: "y" }));
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(500)} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
  await act(async () => root!.render(<SubagentTranscript rows={fresh(500)} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="n499"]')).not.toBeNull();
  expect(container.querySelector('[data-row-id="n20"]')).toBeNull();
});

// Rows replaced while the reader is scrolled up (a fresh page that still holds the row they are on):
// the window is taken around that row, never the newest one, which sent the reader to the bottom
// (Leo, 2026-11-12: "IT JUST [...] SENDS ME TO THE BOTTOM").
test("a transcript replaced while scrolled up keeps the reader's row mounted", async () => {
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<SubagentTranscript rows={rows(500)} running anchor="r20" />));
  // The reader's row is r20: rows above it end above the view's top, r20's bottom edge is 10 px in.
  Object.defineProperty(dom!.window.HTMLElement.prototype, "getBoundingClientRect", {
    configurable: true,
    value(this: HTMLElement) {
      const id = this.dataset.rowId;
      const bottom = id?.startsWith("r") ? (Number(id.slice(1)) - 20) * 20 + 10 : 0;
      return { top: bottom - 20, bottom, left: 0, right: 0, width: 0, height: 20, x: 0, y: 0 };
    },
  });
  scrolledUp(container);
  await act(async () => new Promise((resolve) => requestAnimationFrame(() => resolve(undefined))));
  // A fresh page: the first five rows gone, five new ones at the end.
  await act(async () => root!.render(<SubagentTranscript rows={rows(505).slice(5)} running anchor="r20" />));
  expect(container.querySelector('[data-row-id="r20"]')).not.toBeNull();
});
