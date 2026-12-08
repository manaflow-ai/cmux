// l10n-allow-file: synthetic relay fixtures, not shipped UI.
// cmux#77313: `chat.switchModel` in paneSnapshot.ts reserves gesture tickets before `forkTo`,
// forwards `effort` in `acp.session.fork`, skips redundant `session/set_config_option` when the
// forked session already reports the requested effort, and falls back to `session/set_config_option`
// with the reserved gesture ticket targeting the forked session when an older daemon leaves the
// fork on the parent/default effort.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;
let restoreAnswer: (() => void) | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    location: dom.window.location,
    navigator: dom.window.navigator,
    ...proseMirrorGlobals(dom.window as unknown as Window & typeof globalThis),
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
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  restoreAnswer?.();
  restoreAnswer = undefined;
  delete (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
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

async function until(check: () => boolean, label: string) {
  for (let i = 0; i < 120; i++) {
    if (check()) return;
    await act(async () => {
      await new Promise((done) => setTimeout(done, 10));
    });
  }
  throw new Error(`timed out waiting for ${label}`);
}

async function mountSwitchHarness(forkInitialEffort: string) {
  const { MockAcpmuxSocket } = await import("../src/agent-session/acpmux/mock");
  type Answer = (method: string, params: Record<string, any>) => Promise<any>;
  const proto = MockAcpmuxSocket.prototype as unknown as { answer: Answer };
  const origAnswer = proto.answer;
  restoreAnswer = () => {
    proto.answer = origAnswer;
  };

  const events: { kind: string; detail: Record<string, unknown> }[] = [];
  let ticketSeq = 0;
  let forkedId = "";

  proto.answer = async function (method, params) {
    if (method === "acp.session.fork") {
      events.push({ kind: "rpc:fork", detail: { ...params } });
      const res = await origAnswer.call(this, method, params);
      forkedId = String(res.sessionId);
      return res;
    }
    if (method === "_acpmux/attach" && forkedId && params.sessionId === forkedId) {
      const res = await origAnswer.call(this, method, params);
      // Report Antigravity's `thinking_level` option on the forked session.
      return {
        ...res,
        session: {
          ...res.session,
          harness: "antigravity",
          model: "gemini-4-neon",
          configOptions: [
            {
              id: "thinking_level",
              name: "Reasoning",
              category: "thought_level",
              currentValue: forkInitialEffort,
              options: ["low", "medium", "high", "xhigh"].map((value) => ({ value, name: value })),
            },
          ],
        },
      };
    }
    if (method === "session/set_config_option") {
      events.push({ kind: "rpc:set_config", detail: { ...params } });
      return {
        configOptions: [
          {
            id: "thinking_level",
            name: "Reasoning",
            category: "thought_level",
            currentValue: String(params.value),
            options: ["low", "medium", "high", "xhigh"].map((value) => ({ value, name: value })),
          },
        ],
      };
    }
    if (method === "session/prompt") {
      events.push({ kind: "rpc:prompt", detail: { sessionId: params.sessionId } });
      return { stopReason: "end_turn" };
    }
    return origAnswer.call(this, method, params);
  };

  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string; params?: Record<string, unknown> }) => {
            if (message.method === "transport.gesture") {
              ticketSeq += 1;
              const ticket = `gesture-ticket-${ticketSeq}`;
              events.push({ kind: "native:gesture", detail: { ticket, intent: message.params?.intent } });
              return Promise.resolve({ ok: true, value: { ticket } });
            }
            if (message.method === "ready") {
              return Promise.resolve({
                ok: true,
                value: {
                  protocolVersion: 1,
                  transport: "mock",
                  newSession: false,
                  machineName: "Mac",
                },
              });
            }
            return Promise.resolve({ ok: true, value: undefined });
          },
        },
      },
    },
  });

  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  root = createRoot(host);
  await act(async () => root!.render(<AcpmuxApp />));
  await until(
    () => typeof (dom.window as any).cmuxAcpmuxActions?.["chat.switchModel"] === "function",
    "chat.switchModel registration",
  );
  const switchModel = (dom.window as any).cmuxAcpmuxActions["chat.switchModel"] as (
    params: Record<string, unknown>,
  ) => Promise<string>;
  return { switchModel, events, getForkedId: () => forkedId };
}

test("chat.switchModel reserves effort gesture ticket before forkTo and applies fallback set_config to the forked session when daemon leaves effort at medium", async () => {
  const { switchModel, events, getForkedId } = await mountSwitchHarness("medium");
  let forked = "";
  await act(async () => {
    forked = await switchModel({
      harness: "antigravity",
      model: "gemini-4-neon",
      effort: "xhigh",
      text: "continue with extra high",
    });
  });
  expect(forked).toBe(getForkedId());

  const gestureIdx = events.findIndex((e) => e.kind === "native:gesture");
  const forkIdx = events.findIndex((e) => e.kind === "rpc:fork");
  const setConfigIdx = events.findIndex((e) => e.kind === "rpc:set_config");
  const promptIdx = events.findIndex((e) => e.kind === "rpc:prompt");

  expect(gestureIdx).toBeGreaterThanOrEqual(0);
  expect(forkIdx).toBeGreaterThan(gestureIdx);
  expect(setConfigIdx).toBeGreaterThan(forkIdx);
  expect(promptIdx).toBeGreaterThan(setConfigIdx);

  expect(events[gestureIdx]!.detail).toEqual({
    ticket: "gesture-ticket-1",
    intent: { method: "session/set_config_option", params: { configId: "effort", value: "xhigh" } },
  });
  expect(events[forkIdx]!.detail).toMatchObject({
    live: true,
    harness: "antigravity",
    model: "gemini-4-neon",
    effort: "xhigh",
  });
  expect(events[setConfigIdx]!.detail).toEqual({
    sessionId: forked,
    configId: "effort",
    value: "xhigh",
    _meta: { cmuxGesture: "gesture-ticket-1" },
  });
});

test("chat.switchModel skips redundant session/set_config_option when forked session already reports picked thinking_level", async () => {
  const { switchModel, events, getForkedId } = await mountSwitchHarness("xhigh");
  let forked = "";
  await act(async () => {
    forked = await switchModel({
      harness: "antigravity",
      model: "gemini-4-neon",
      effort: "xhigh",
      text: "already at extra high",
    });
  });
  expect(forked).toBe(getForkedId());
  expect(events.some((e) => e.kind === "rpc:fork" && e.detail.effort === "xhigh")).toBe(true);
  expect(events.filter((e) => e.kind === "rpc:set_config")).toEqual([]);
  expect(events.some((e) => e.kind === "rpc:prompt" && e.detail.sessionId === forked)).toBe(true);
});
