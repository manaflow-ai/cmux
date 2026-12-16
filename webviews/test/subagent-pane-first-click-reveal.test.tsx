// l10n-allow-file: synthetic parent and subagent test fixtures, not shipped UI.
//
// Regression tests for a first-click subagent pane rendering its parent chat transcript and
// Composer Hat instead of the subagent view:
//   1. `earlyOpen` completes `ready` before `pane.js` mounts `cmuxAcpmuxBridge`, and a late
//      `rekey` delivers `revealTurn` before the bridge exists (`window.__cmuxPendingRevealTurn`).
//   2. `pageHost.ts` receives an object `revealTurn` event (`{ turn, tone, session }`) before
//      mount or while the page transiently shows a fallback chat; it must pin `paneSubagentHome`
//      to the named session and never drop back to the parent chat or parent Composer Hat.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { act } from "react";
import type { Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

const PARENT_CHAT = "0190a000-0000-7000-8000-000000000101";
const FALLBACK_CHAT = "0190a000-0000-7000-8000-000000000202";
const SUBAGENT_ID = `${PARENT_CHAT}/toolu_ci_watch`;
const START = Date.UTC(2026, 11, 16, 8, 0, 0);

const PARENT_PROMPT = "Audit the nightly pipeline end to end.";
const PARENT_REPLY = "Spawned the CI watcher subagent in the background.";
const CHILD_TRANSCRIPT = "Found the flaky Swift test timeout in CmuxNextAgentPaneTests.";
const FALLBACK_REPLY = "Unrelated fallback chat reply.";

type Recorded = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: unknown };

function textUpdate(sessionId: string, text: string, owner?: string) {
  return {
    method: "session/update",
    params: {
      sessionId,
      update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
      ...(owner ? { _meta: { acpmux: { subagent: owner } } } : {}),
    },
  };
}

function buildParentHistory(): Recorded[] {
  const entries: Array<[string, string, unknown]> = [
    ["mux", "user_message", { text: PARENT_PROMPT, promptId: "p-parent", turnId: "turn-parent" }],
    ["mux", "turn_started", { promptId: "p-parent", turnId: "turn-parent" }],
    ["in", "agent_message_chunk", textUpdate(PARENT_CHAT, PARENT_REPLY)],
    [
      "in",
      "subagent_spawned",
      {
        method: "session/update",
        params: {
          sessionId: PARENT_CHAT,
          update: { sessionUpdate: "subagent_spawned", subagentSessionId: SUBAGENT_ID },
          _meta: {
            acpmux: {
              subagents: [
                {
                  id: SUBAGENT_ID,
                  parent: null,
                  name: "ci-watcher",
                  task: "Watch Swift test failures",
                  state: "running",
                  background: true,
                  action: "Reading swift test logs",
                },
              ],
            },
          },
        },
      },
    ],
    ["in", "agent_message_chunk", textUpdate(PARENT_CHAT, CHILD_TRANSCRIPT, SUBAGENT_ID)],
  ];
  return entries.map(([dir, kind, msg], index) => ({
    sessionId: PARENT_CHAT,
    seq: index + 1,
    at: START + (index + 1) * 1000,
    dir,
    kind,
    msg,
  }));
}

function buildFallbackHistory(): Recorded[] {
  const entries: Array<[string, string, unknown]> = [
    ["mux", "user_message", { text: "Unrelated fallback prompt.", promptId: "p-fb", turnId: "turn-fb" }],
    ["mux", "turn_started", { promptId: "p-fb", turnId: "turn-fb" }],
    ["in", "agent_message_chunk", textUpdate(FALLBACK_CHAT, FALLBACK_REPLY)],
    ["mux", "turn_result", { status: "completed", turnId: "turn-fb" }],
  ];
  return entries.map(([dir, kind, msg], index) => ({
    sessionId: FALLBACK_CHAT,
    seq: index + 1,
    at: START + (index + 1) * 1000,
    dir,
    kind,
    msg,
  }));
}

const SUMMARIES: Record<string, Record<string, unknown>> = {
  [PARENT_CHAT]: {
    sessionId: PARENT_CHAT,
    cwd: "/home/dev/project",
    title: "Parent session",
    harness: "claude",
    family: "claude",
    status: "running",
    turnCount: 1,
    createdAt: START,
    updatedAt: START + 10_000,
  },
  [FALLBACK_CHAT]: {
    sessionId: FALLBACK_CHAT,
    cwd: "/home/dev/project",
    title: "Fallback session",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 1,
    createdAt: START,
    updatedAt: START + 5_000,
  },
};

const HISTORIES: Record<string, Recorded[]> = {
  [PARENT_CHAT]: buildParentHistory(),
  [FALLBACK_CHAT]: buildFallbackHistory(),
};

class Daemon {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSING = 2;
  static CLOSED = 3;
  static open = new Set<Daemon>();

  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: ((event?: unknown) => void) | null = null;
  onmessage: ((message: { data: string }) => void) | null = null;

  constructor() {
    setTimeout(() => {
      this.readyState = 1;
      Daemon.open.add(this);
      this.onopen?.();
    }, 2);
  }

  send(raw: string): void {
    const message = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
    if (message.id === undefined) return;
    const sid = String(message.params?.sessionId ?? PARENT_CHAT);
    const history = HISTORIES[sid] ?? [];
    const lastSeq = history.at(-1)?.seq ?? 0;
    let result: unknown = {};
    switch (message.method) {
      case "initialize":
        result = { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
        break;
      case "_acpmux/watch":
        result = { sessions: [SUMMARIES[FALLBACK_CHAT], SUMMARIES[PARENT_CHAT]] };
        break;
      case "_acpmux/attach": {
        const from = typeof message.params?.afterSeq === "number" ? message.params.afterSeq : 0;
        result = {
          session: SUMMARIES[sid] ?? SUMMARIES[PARENT_CHAT],
          lastSeq,
          events: history.filter((event) => event.seq > from),
          hasMore: false,
        };
        break;
      }
      case "_acpmux/events": {
        const from = Number(message.params?.afterSeq ?? 0);
        const before = Number(message.params?.beforeSeq ?? Infinity);
        const subagent = typeof message.params?.subagent === "string" ? message.params.subagent : undefined;
        let events = history.filter((event) => event.seq > from && event.seq < before);
        if (subagent) {
          events = events.filter((event) => {
            const params = (event.msg as { params?: any })?.params;
            return params?._meta?.acpmux?.subagent === subagent || params?.update?.subagentSessionId === subagent;
          });
        }
        result = { events, hasMore: false, lastSeq };
        break;
      }
      case "_acpmux/draft_get":
        result = { draft: "" };
        break;
      case "acp.trust.get":
        result = { cwd: "/home/dev/project", level: "trusted", harnesses: { claude: "trusted" } };
        break;
    }
    setTimeout(() => {
      if (this.readyState !== 1) return;
      this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result }) });
    }, 1);
  }

  close(): void {
    Daemon.open.delete(this);
    this.readyState = 3;
  }
}

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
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
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    localStorage: dom.window.localStorage,
    WebSocket: Daemon,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key))
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  Object.assign(dom.window, { matchMedia: replacements.matchMedia, WebSocket: Daemon });
  Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
  Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(dom.window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  for (const socket of [...Daemon.open]) socket.close();
  Daemon.open.clear();
  dom.window.localStorage.clear();
  dom.window.sessionStorage.clear();
  delete (dom.window as unknown as { __cmuxPendingRevealTurn?: unknown }).__cmuxPendingRevealTurn;
  delete (dom.window as unknown as { cmuxAcpmuxBridge?: unknown }).cmuxAcpmuxBridge;
  delete (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
});

afterAll(async () => {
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

async function mountWithSession(sessionId: string) {
  const ready = {
    protocolVersion: 1,
    transport: "acpmux-websocket",
    endpoint: "ws://acpmux.test/",
    token: "t",
    sessionId,
    machineName: "Mac",
  };
  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string }) =>
            Promise.resolve({
              ok: true,
              value: message.method === "ready" ? ready : message.method === "chat.scrollAnchor.get" ? null : undefined,
            }),
        },
      },
    },
  });
  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  root = createRoot(host);
  await act(async () => root!.render(<AcpmuxApp />));
}

test("queued pre-bridge revealTurn drains on cold mount and never draws parent transcript or Composer Hat", async () => {
  // Simulate `earlyOpen` finishing `ready` without `revealTurn` before `pane.js` mounted,
  // and `rekey` queuing the subagent reveal onto `window.__cmuxPendingRevealTurn`.
  Object.assign(dom.window, {
    __cmuxPendingRevealTurn: { turn: `subagent:${SUBAGENT_ID}`, tone: 3, session: PARENT_CHAT },
  });

  await mountWithSession(PARENT_CHAT);

  await until(
    () => (host.textContent ?? "").includes(CHILD_TRANSCRIPT),
    "subagent pane renders the subagent's own transcript",
  );
  // Must render the subagent relay composer, NEVER the parent chat transcript or parent Composer Hat.
  expect(host.querySelector(".acpmux-composer[data-composer-relay]")).not.toBeNull();
  expect(host.querySelector(".acpmux-tray")).toBeNull();
  expect(host.textContent ?? "").not.toContain(PARENT_PROMPT);
  expect(host.textContent ?? "").not.toContain(PARENT_REPLY);
}, 30_000);

test("pageHost revealTurn event object arriving before bridge mount queues and opens the subagent view", async () => {
  const { applyHostEvent } = await import("../src/agent-session/acpmux/pageHost");

  applyHostEvent({
    kind: "revealTurn",
    value: { turn: `subagent:${SUBAGENT_ID}`, tone: 2, session: PARENT_CHAT },
  });

  await mountWithSession(PARENT_CHAT);

  await until(
    () => (host.textContent ?? "").includes(CHILD_TRANSCRIPT),
    "pre-mount host revealTurn event opens the subagent transcript",
  );
  expect(host.querySelector(".acpmux-composer[data-composer-relay]")).not.toBeNull();
  expect(host.querySelector(".acpmux-tray")).toBeNull();
  expect(host.textContent ?? "").not.toContain(PARENT_PROMPT);
  expect(host.textContent ?? "").not.toContain(PARENT_REPLY);
}, 30_000);

test("host revealTurn with session survives a fallback chat switch and never renders the parent chat or hat", async () => {
  const { applyHostEvent } = await import("../src/agent-session/acpmux/pageHost");

  // Mount initially showing a different fallback chat (`FALLBACK_CHAT`), as an unbound spare can.
  await mountWithSession(FALLBACK_CHAT);
  await until(
    () =>
      Boolean(
        (dom.window as unknown as { cmuxAcpmuxActions?: Record<string, unknown> }).cmuxAcpmuxActions?.["chat.adopt"],
      ) && (host.textContent ?? "").includes(FALLBACK_REPLY),
    "client mounted on fallback chat",
  );

  // Deliver live host reveal naming the target parent session BEFORE switching to that session.
  await act(async () => {
    applyHostEvent({
      kind: "revealTurn",
      value: { turn: `subagent:${SUBAGENT_ID}`, tone: 4, session: PARENT_CHAT },
    });
  });

  // Switch to the real parent session (which has a running subagent / Composer Hat in parent view).
  const adopt = (
    dom.window as unknown as {
      cmuxAcpmuxActions: { "chat.adopt"(params: { sessionId: string }): Promise<unknown> };
    }
  ).cmuxAcpmuxActions["chat.adopt"];
  await act(async () => {
    await adopt({ sessionId: PARENT_CHAT });
  });

  await until(
    () => (host.textContent ?? "").includes(CHILD_TRANSCRIPT),
    "subagent view activates once target parent session attaches",
  );
  expect(host.querySelector(".acpmux-composer[data-composer-relay]")).not.toBeNull();
  expect(host.querySelector(".acpmux-tray")).toBeNull();
  expect(host.textContent ?? "").not.toContain(PARENT_PROMPT);
  expect(host.textContent ?? "").not.toContain(PARENT_REPLY);
}, 30_000);
