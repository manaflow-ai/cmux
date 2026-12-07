// Regression tests for sending messages and scrolling down in TanStackTranscript:
// - Sending while already at the live edge stays pinned as the prompt and streaming reply grow > 64px.
// - Sending while scrolled up scrolls down to latest cleanly (never leaves a stuck smooth-scroll guard)
//   and stays pinned as the reply streams; with scrollToBottomOnSend=false it stays parked.
// - Default sendScrollsToTop=false adds zero artificial tail room; opt-in sendScrollsToTop=true reserves
//   tail room under the newly sent prompt and shrinks it as the reply grows.
// - End / Cmd+Down on document.body jump to latest, and wheeling down at the bottom re-engages follow.
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller, scrollerEnd } from "./support/jsdomScroller";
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

const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { setComposerSettings } = await import("../src/agent-session/acpmux/composerSettings");
const { setChatDisplay, SEND_SCROLLS_TO_TOP_KEY } = await import("../src/agent-session/acpmux/chatDisplay");

afterEach(() => {
  setComposerSettings({ scrollToBottomOnSend: true });
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: false });
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turnsOf = (count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`user-${index + 1}`, "user", `Question ${index + 1}`),
    row(`a-${index + 1}`, "assistant", `Answer ${index + 1}.\n\nSecond paragraph for realistic turn height.`),
    { ...row(`end-${index + 1}`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

test("sending while at the bottom keeps following through prompt arrival and tall streamed growth", async () => {
  const base = turnsOf(14);
  let rows = turnView(base, new Set());
  let sends = 0;
  const followLog: boolean[] = [];
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="send-at-bottom"
          rows={rows}
          sends={sends}
          onFollowingChange={(value) => followLog.push(value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    const initialEnd = scrollerEnd(scroller());
    expect(scroller().scrollTop).toBe(initialEnd);

    // Step 1: sends increments before the prompt row lands.
    sends += 1;
    await render();
    expect(followLog.at(-1)).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));

    // Step 2: prompt row + a tall streamed assistant reply arrive (> 64px growth).
    const tallReply = Array.from(
      { length: 12 },
      (_, i) => `Streamed paragraph ${i + 1} with enough prose to wrap.`,
    ).join("\n\n");
    rows = turnView([...base, row("user-15", "user", "New question"), row("a-15", "assistant", tallReply)], new Set());
    await render();
    expect(scrollerEnd(scroller())).toBeGreaterThan(initialEnd + 100);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));
    expect(followLog.at(-1)).toBe(true);
  } finally {
    await act(async () => root.unmount());
  }
});

test("sending while scrolled up scrolls down to latest and stays pinned on streaming, unless disabled", async () => {
  const base = turnsOf(18);
  let rows = turnView(base, new Set());
  let sends = 0;
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="send-scrolled-up"
          rows={rows}
          sends={sends}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    // Scroll well up from the latest message.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      scroller().scrollTop = 200;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    expect(scroller().scrollTop).toBe(200);

    // Default scrollToBottomOnSend=true: sending jumps to latest and follows streamed growth.
    sends += 1;
    rows = turnView([...base, row("user-19", "user", "Follow up")], new Set());
    await render();
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));

    rows = turnView(
      [
        ...base,
        row("user-19", "user", "Follow up"),
        row("a-19", "assistant", "First streamed chunk.\n\nMore lines.\n\nEven more."),
      ],
      new Set(),
    );
    await render();
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));

    // Scroll back up and disable scrollToBottomOnSend: sending leaves the reader parked.
    await act(async () => {
      setComposerSettings({ scrollToBottomOnSend: false });
      scroller().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "PageUp", bubbles: true }));
      scroller().scrollTop = 240;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    sends += 1;
    rows = turnView(
      [
        ...base,
        row("user-19", "user", "Follow up"),
        row("a-19", "assistant", "Done"),
        row("user-20", "user", "Stay parked"),
      ],
      new Set(),
    );
    await render();
    expect(following).toBe(false);
    expect(scroller().scrollTop).toBe(240);
  } finally {
    await act(async () => root.unmount());
  }
});

test("default sendScrollsToTop=false adds no tail room; opt-in sendScrollsToTop=true reserves room that shrinks", async () => {
  const base = turnsOf(12);
  let rows = turnView(base, new Set());
  let sends = 0;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="send-top-room"
          rows={rows}
          sends={sends}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    const beforeHeight = scroller().scrollHeight;
    sends += 1;
    rows = turnView([...base, row("user-13", "user", "Short question")], new Set());
    await render();
    const defaultHeight = scroller().scrollHeight;
    // Only the prompt row height was added, not a full viewport of empty tail room.
    expect(defaultHeight - beforeHeight).toBeLessThan(200);

    // Enable opt-in sendScrollsToTop: reserves room under the newly sent prompt.
    await act(async () => setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true }));
    await render();
    const anchoredHeight = scroller().scrollHeight;
    expect(anchoredHeight).toBeGreaterThan(defaultHeight + 250);

    // As the reply grows, the extra tail room shrinks so total height stays bounded.
    const reply = Array.from({ length: 10 }, (_, i) => `Reply line ${i + 1}.`).join("\n\n");
    rows = turnView([...base, row("user-13", "user", "Short question"), row("a-13", "assistant", reply)], new Set());
    await render();
    expect(scroller().scrollHeight).toBeLessThanOrEqual(anchoredHeight + 40);
  } finally {
    await act(async () => root.unmount());
  }
});

test("Cmd+Down / End on document.body jump to latest and wheel-down at the bottom re-engages follow", async () => {
  const rows = turnView(turnsOf(16), new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="keys-and-wheel"
          rows={rows}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    const latest = scrollerEnd(scroller());

    // Scroll up and press End on document.body -> jumps to latest and re-engages follow.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      scroller().scrollTop = 100;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    await act(async () => {
      dom.window.document.body.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "End", bubbles: true }));
    });
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(latest);

    // Release follow while staying within REENGAGE_END_THRESHOLD (at bottom), then wheel down with 0 scroll delta.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "PageUp", bubbles: true }));
      scroller().scrollTop = latest - 6;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20, bubbles: true }));
    });
    expect(following).toBe(true);
  } finally {
    await act(async () => root.unmount());
  }
});

test("hidden-tab scroll clamp and DOM shrink-clamp keep following pinned to latest", async () => {
  const rows = turnView(turnsOf(16), new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const doc = dom.window.document;
  const visibilityDescriptor = Object.getOwnPropertyDescriptor(doc, "visibilityState");
  const setVisibility = (value: DocumentVisibilityState) => {
    Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => value });
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
  };
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="hidden-clamp-stay-pinned"
          rows={rows}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    const latest = scrollerEnd(scroller());
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(latest);

    // Hide the tab and simulate Chromium clamping scrollTop upward by 290px while hidden.
    await act(async () => {
      setVisibility("hidden");
      scroller().scrollTop = Math.max(0, latest - 290);
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(true);

    // Returning to the tab re-pins scrollTop to latest without showing Jump to latest.
    await act(async () => {
      setVisibility("visible");
    });
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(latest);
  } finally {
    if (visibilityDescriptor) Object.defineProperty(doc, "visibilityState", visibilityDescriptor);
    else delete (doc as unknown as Record<string, unknown>).visibilityState;
    await act(async () => root.unmount());
  }
});
