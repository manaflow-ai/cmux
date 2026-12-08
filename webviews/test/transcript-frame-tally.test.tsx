// The always-on frame tally (conversation/frameTally.ts) counts the frames of a chat that draws, whichever list
// draws it. #75544 (2026-12-06) made the TanStack Virtual scroller the default list, and it never told the chat's
// frame budget (conversation/frameBudget.ts) when rows moved: the page sent no `_acpmux/perf` tally, so Leo's
// NIGHTLY and the fleet's replay (webviews/bench/replay-under-load.bench.ts) read 0 frames and goal
// visible-frame-p95-under-load had no value for two days. This mounts the transcript the app mounts, streams rows
// into it, and fails when no frame gap reaches the tally; and checks the TanStack list's reader watch.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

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
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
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
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => 600);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { frameTally } = await import("../src/agent-session/acpmux/conversation/frameTally");
const { tanStackVirtualEnabled } = await import("../src/agent-session/acpmux/list/listFlag");
const { VirtualListAdapter } = await import("../src/agent-session/acpmux/list/virtualAdapter");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turnsOf = (count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`user-${index + 1}`, "user", `Question ${index + 1}`),
    row(`a-${index + 1}`, "assistant", `Answer ${index + 1}.\n\nSecond paragraph.`),
  ]).flat();
/// Frame gaps the page's tally holds and has not sent (it has no client here, so it keeps them all).
const tallied = () => frameTally.held().reduce((sum, [, count]) => sum + count, 0);
const frames = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

test("the default transcript list feeds the frame tally while rows stream in", async () => {
  // The list the app draws by default (listFlag.ts); a change of default runs this against the new one.
  expect(tanStackVirtualEnabled()).toBe(true);
  const root = createRoot(dom.window.document.getElementById("root")!);
  let rows = turnView(turnsOf(4), new Set());
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="frame-tally"
          rows={rows}
          sends={0}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    await act(() => frames(200));
    const before = tallied();
    // A reply streaming in, as the replay's records do: each commit moves the rows.
    for (let chunk = 1; chunk <= 6; chunk += 1) {
      rows = turnView(
        [...turnsOf(4), row("user-5", "user", "New question"), row("a-5", "assistant", "word ".repeat(chunk * 40))],
        new Set(),
      );
      await render();
      await act(() => frames(60));
    }
    expect(tallied()).toBeGreaterThan(before);
  } finally {
    await act(async () => root.unmount());
  }
});

test("the TanStack list's reader watch fires for the reader's input and hand scrolls, not its own writes", () => {
  const adapter = new VirtualListAdapter();
  let calls = 0;
  const release = adapter.watchReader(() => (calls += 1));
  adapter.noteMove(false);
  expect(calls).toBe(0);
  adapter.noteMove(true);
  adapter.noteInput();
  expect(calls).toBe(2);
  release();
  adapter.noteMove(true);
  expect(calls).toBe(2);
});
