// l10n-allow-file: test fixture replies, not shipped UI.
// Show Chat (a chat of another of the person's Macs that waits for a click): the app refuses each try of
// the pane until the click, so the pane's own wait has grown when the click comes (up to 30 s). The app's
// `askAgain` command makes it ask at once.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "cmux-agent://pane/index.html",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  location: dom.window.location,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  KeyboardEvent: dom.window.KeyboardEvent,
  MouseEvent: dom.window.MouseEvent,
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
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
(dom.window as unknown as { matchMedia: unknown }).matchMedia = replacements.matchMedia;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
const { MockAcpmuxSocket } = await import("../src/agent-session/acpmux/mock");
const { applyHostEvent } = await import("../src/agent-session/acpmux/pageHost");

afterAll(async () => {
  // The pane marked the page as the mock daemon's (App.tsx): later files see a plain page again.
  (await import("../src/agent-session/acpmux/newtab/chatStore")).markMockPage(false);
  await teardownDom(saved, { window: dom.window, scope });
});

const window_ = dom.window as unknown as { webkit: unknown; cmuxAcpmuxActions?: Record<string, unknown> };
const document_ = dom.window.document;

test("askAgain asks at once, not at the end of the pane's own wait", async () => {
  const asks: number[] = [];
  let waits = true;
  window_.webkit = {
    messageHandlers: {
      agentSession: {
        postMessage: (message: { method?: string }) => {
          if (message.method !== "ready") return Promise.resolve({ ok: true, value: null });
          asks.push(Date.now());
          return Promise.resolve(
            waits
              ? { ok: false, error: { code: "agent_session.waits_for_show", message: "waits" } }
              : { ok: true, value: { protocolVersion: 1, transport: "mock", machineName: "Mac", newSession: true } },
          );
        },
      },
    },
  };
  const root = createRoot(document_.getElementById("root")!);
  const until = async (done: () => boolean, what: string) => {
    const deadline = Date.now() + 20_000;
    while (!done()) {
      if (Date.now() > deadline) throw new Error(`never: ${what}`);
      // fixed-wait: one poll tick of a condition wait bounded by the deadline; the pane retries on real timers.
      await act(async () => new Promise((resolve) => setTimeout(resolve, 10)));
    }
  };
  try {
    await act(async () => root.render(<AcpmuxApp />));
    // 250 ms, doubled after each ask and drawn at 50-100%: the wait after the fifth is at least 2 s.
    await until(() => asks.length === 5, "the fifth ask");
    waits = false;
    const clicked = Date.now();
    await act(async () => applyHostEvent({ kind: "command", value: "askAgain" }));
    await until(() => asks.length === 6, "an ask after the click");
    expect(asks[5]! - clicked).toBeLessThan(1_000);
    await until(() => Boolean(MockAcpmuxSocket.live && window_.cmuxAcpmuxActions?.["chat.send"]), "the chat");
    // Connected: another click's command asks nothing.
    await act(async () => applyHostEvent({ kind: "command", value: "askAgain" }));
    expect(asks.length).toBe(6);
  } finally {
    await act(async () => root.unmount());
    document_.getElementById("root")!.replaceChildren();
  }
  // Above the wall caps of `until`: on a loaded machine the first render alone passes bun's 5 s default.
}, 60_000);
