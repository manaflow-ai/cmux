// l10n-allow-file: test fixture prompts and labels, not shipped UI.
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
  dom.window.localStorage.clear();
  delete (dom.window as unknown as { __cmuxPendingRevealTurn?: unknown }).__cmuxPendingRevealTurn;
  delete (dom.window as unknown as { __cmuxNewTabContext?: unknown }).__cmuxNewTabContext;
  delete (dom.window as unknown as { cmuxAcpmuxBridge?: unknown }).cmuxAcpmuxBridge;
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

async function until(check: () => boolean, what: string, within = 20_000) {
  const deadline = Date.now() + within;
  while (!check() && Date.now() < deadline) await tick();
  expect(check(), what).toBe(true);
}

const PARENT_PROMPT = "Audit the nightly pipeline end to end, in parallel.";
const PARENT_REPLY = "I'll run four agents at once: the cache, signing, publish and the compile.";
const CHILD_REPORT = "The publish step spends 4m 10s re-uploading the DMG it already uploaded.";

async function mountWithReady(ready: Record<string, unknown>) {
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
  const { PARALLEL_AGENTS_SESSION } = await import("../src/agent-session/acpmux/mockFixture");
  const subagentId = `${PARALLEL_AGENTS_SESSION}/toolu_publish`;

  // Simulate `earlyOpen` finishing `ready` without `revealTurn` before `pane.js` mounted,
  // and `rekey` queuing the subagent reveal onto `window.__cmuxPendingRevealTurn`.
  Object.assign(dom.window, {
    __cmuxPendingRevealTurn: { turn: `subagent:${subagentId}`, tone: 3, session: PARALLEL_AGENTS_SESSION },
  });

  await mountWithReady({
    protocolVersion: 1,
    transport: "mock",
    sessionId: PARALLEL_AGENTS_SESSION,
    machineName: "Mac",
  });

  await until(() => (host.textContent ?? "").includes(CHILD_REPORT), "subagent pane renders the subagent transcript");
  // Must render the subagent relay composer, NEVER the parent chat transcript or parent Composer Hat.
  expect(host.querySelector(".acpmux-composer[data-composer-relay]")).not.toBeNull();
  expect(host.querySelector(".acpmux-tray")).toBeNull();
  expect(host.textContent ?? "").not.toContain(PARENT_PROMPT);
  expect(host.textContent ?? "").not.toContain(PARENT_REPLY);
}, 60_000);

test("pageHost revealTurn event object arriving before bridge mount queues and opens the subagent view", async () => {
  const { PARALLEL_AGENTS_SESSION } = await import("../src/agent-session/acpmux/mockFixture");
  const { applyHostEvent } = await import("../src/agent-session/acpmux/pageHost");
  const subagentId = `${PARALLEL_AGENTS_SESSION}/toolu_publish`;

  applyHostEvent({
    kind: "revealTurn",
    value: { turn: `subagent:${subagentId}`, tone: 2, session: PARALLEL_AGENTS_SESSION },
  });

  await mountWithReady({
    protocolVersion: 1,
    transport: "mock",
    sessionId: PARALLEL_AGENTS_SESSION,
    machineName: "Mac",
  });

  await until(
    () => (host.textContent ?? "").includes(CHILD_REPORT),
    "pre-mount host revealTurn event opens the subagent transcript",
  );
  expect(host.querySelector(".acpmux-composer[data-composer-relay]")).not.toBeNull();
  expect(host.querySelector(".acpmux-tray")).toBeNull();
  expect(host.textContent ?? "").not.toContain(PARENT_PROMPT);
}, 60_000);

test("host revealTurn with session survives a fallback chat switch and never renders the parent chat or hat", async () => {
  const { PARALLEL_AGENTS_SESSION, WORKED_SESSION } = await import("../src/agent-session/acpmux/mockFixture");
  const { applyHostEvent } = await import("../src/agent-session/acpmux/pageHost");
  const subagentId = `${PARALLEL_AGENTS_SESSION}/toolu_publish`;

  // Mount initially showing a different fallback chat (`WORKED_SESSION`), as an unbound spare can.
  await mountWithReady({
    protocolVersion: 1,
    transport: "mock",
    sessionId: WORKED_SESSION,
    machineName: "Mac",
  });
  await until(
    () =>
      Boolean(
        (dom.window as unknown as { cmuxAcpmuxActions?: Record<string, unknown> }).cmuxAcpmuxActions?.["chat.adopt"],
      ),
    "mock client mounted on fallback chat",
  );

  // Deliver live host reveal naming the target parent session BEFORE switching to that session.
  await act(async () => {
    applyHostEvent({
      kind: "revealTurn",
      value: { turn: `subagent:${subagentId}`, tone: 4, session: PARALLEL_AGENTS_SESSION },
    });
  });

  // Switch to the real parent session (which has running subagents / Composer Hat in parent view).
  const adopt = (
    dom.window as unknown as {
      cmuxAcpmuxActions: { "chat.adopt"(params: { sessionId: string }): Promise<unknown> };
    }
  ).cmuxAcpmuxActions["chat.adopt"];
  await act(async () => {
    await adopt({ sessionId: PARALLEL_AGENTS_SESSION });
  });

  await until(
    () => (host.textContent ?? "").includes(CHILD_REPORT),
    "subagent view activates once target parent session attaches",
  );
  expect(host.querySelector(".acpmux-composer[data-composer-relay]")).not.toBeNull();
  expect(host.querySelector(".acpmux-tray")).toBeNull();
  expect(host.textContent ?? "").not.toContain(PARENT_PROMPT);
  expect(host.textContent ?? "").not.toContain(PARENT_REPLY);
}, 60_000);
