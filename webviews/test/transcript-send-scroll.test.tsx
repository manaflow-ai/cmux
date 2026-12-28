// Regression tests for sending messages and scrolling down in TanStackTranscript:
// - Sending while already at the live edge stays pinned as the prompt and streaming reply grow > 64px.
// - Sending while scrolled up scrolls down to latest cleanly (never leaves a stuck smooth-scroll guard)
//   and stays pinned as the reply streams; with scrollToBottomOnSend=false it stays parked.
// - With Settings `agentPane.display.sendScrollsToTop` on, sending reserves a pure geometric viewport floor
//   under the new prompt (with prior history above it) that stays rock-steady across scroll up/down,
//   streaming growth, tool folds, and chat switches. Off (the default), no floor: the sent prompt and the
//   running turn sit at the bottom with earlier chat above them, never at the top of the pane.
// - End / Cmd+Down on document.body jump to latest, and wheeling down at the bottom re-engages follow.
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller, scrollerEnd } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

type TestResizeObserver = {
  observed: Set<Element>;
  trigger(entries: ResizeObserverEntry[]): void;
};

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
    private cb: (entries?: ResizeObserverEntry[]) => void;
    observed = new Set<Element>();
    constructor(cb: (entries?: ResizeObserverEntry[]) => void) {
      const callback = (entries: ResizeObserverEntry[] = []) => cb(entries);
      this.cb = callback;
      resizeCallbacks.push(callback);
      resizeObservers.add(this);
    }
    observe(node: Element) {
      this.observed.add(node);
    }
    unobserve(node: Element) {
      this.observed.delete(node);
    }
    disconnect() {
      const idx = resizeCallbacks.indexOf(this.cb);
      if (idx >= 0) resizeCallbacks.splice(idx, 1);
      resizeObservers.delete(this);
      this.observed.clear();
    }
    trigger(entries: ResizeObserverEntry[]) {
      this.cb(entries);
    }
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
Object.defineProperty(dom.window, "ResizeObserver", {
  configurable: true,
  value: replacements.ResizeObserver,
});

let viewportHeight = 600;
let viewportWidth = 760;
const resizeCallbacks: Array<(entries?: ResizeObserverEntry[]) => void> = [];
const resizeObservers = new Set<TestResizeObserver>();
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
  configurable: true,
  get: () => viewportWidth,
});
installJsdomScroller(dom.window as never, () => viewportHeight);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { setComposerSettings } = await import("../src/agent-session/acpmux/composerSettings");
const { setChatDisplay, SEND_SCROLLS_TO_TOP_KEY } = await import("../src/agent-session/acpmux/chatDisplay");

afterEach(() => {
  viewportHeight = 600;
  viewportWidth = 760;
  resizeCallbacks.length = 0;
  resizeObservers.clear();
  setComposerSettings({ scrollToBottomOnSend: true });
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: false });
});

const fireRowResize = async (node: HTMLElement, height: number) => {
  Object.defineProperty(node, "getBoundingClientRect", {
    configurable: true,
    value: () => new dom.window.DOMRect(0, 0, viewportWidth, height),
  });
  const entry = {
    target: node,
    borderBoxSize: [{ blockSize: height, inlineSize: viewportWidth }],
  } as unknown as ResizeObserverEntry;
  await act(async () => {
    for (const observer of [...resizeObservers]) {
      if (observer.observed.has(node)) observer.trigger([entry]);
    }
  });
};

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

test("sendScrollsToTop off (default): a send while working holds no floor, so the prompt never sits at the top", async () => {
  const base = turnsOf(12);
  let rows = turnView(base, new Set());
  let sends = 0;
  let working = false;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const rowTop = (id: string) => {
    const node = dom.window.document.querySelector<HTMLElement>(`[data-row-id="${id}"]`)!;
    return Number.parseFloat(node.style.top) || 0;
  };
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          working={working}
          sessionId="send-top-off"
          rows={rows}
          sends={sends}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: false });
    await render();
    const beforeHeight = scroller().scrollHeight;

    sends += 1;
    working = true;
    rows = turnView([...base, row("user-13", "user", "Short question")], new Set(), { working: true });
    await render();
    // The prompt and the live line add their own height, never a viewport of blank room under them.
    expect(scroller().scrollHeight).toBeLessThan(beforeHeight + 250);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));
    // The view's top is earlier chat, not the new prompt: the prompt sits well below the view's top.
    expect(rowTop("user-13") - scroller().scrollTop).toBeGreaterThan(viewportHeight / 3);

    // Turned on, the same send holds the floor (the opt-in still works).
    setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true });
    await render();
    expect(scroller().scrollHeight).toBeGreaterThan(beforeHeight + 250);
  } finally {
    await act(async () => root.unmount());
  }
});

test("pure last-turn floor (sendScrollsToTop on): send reserves viewport room, survives scroll up/down and folds, and leaves unsent chats unpadded", async () => {
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true });
  const base = turnsOf(12);
  let sessionId = "send-top-room";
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
          sessionId={sessionId}
          rows={rows}
          sends={sends}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    // Opening an existing unsent chat adds zero artificial tail room.
    await render();
    const beforeHeight = scroller().scrollHeight;

    // Sending a prompt reserves viewport floor room so the prompt sits near the top.
    sends += 1;
    rows = turnView([...base, row("user-13", "user", "Short question")], new Set());
    await render();
    const anchoredHeight = scroller().scrollHeight;
    expect(anchoredHeight).toBeGreaterThan(beforeHeight + 250);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));

    // Scrolling up a tiny bit and back down never collapses the floor or teleports scrollTop.
    const startTop = scroller().scrollTop;
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, bubbles: true }));
      scroller().scrollTop = startTop - 40;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    expect(scroller().scrollHeight).toBe(anchoredHeight);
    expect(scroller().scrollTop).toBe(startTop - 40);

    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 40, bubbles: true }));
      scroller().scrollTop = startTop;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(true);
    expect(scroller().scrollHeight).toBe(anchoredHeight);
    expect(scroller().scrollTop).toBe(startTop);

    // As the reply grows, tail room shrinks 1:1 so total height stays bounded.
    const reply = Array.from({ length: 10 }, (_, i) => `Reply line ${i + 1}.`).join("\n\n");
    rows = turnView([...base, row("user-13", "user", "Short question"), row("a-13", "assistant", reply)], new Set());
    await render();
    expect(scroller().scrollHeight).toBeLessThanOrEqual(anchoredHeight + 40);

    // When the turn finishes / folds to a short final reply, tail room absorbs the shrink (no shift).
    rows = turnView([...base, row("user-13", "user", "Short question"), row("a-13", "assistant", "Done.")], new Set());
    await render();
    expect(Math.abs(scroller().scrollHeight - anchoredHeight)).toBeLessThanOrEqual(4);

    // Switching to another unsent chat adds no artificial room; switching back preserves the floor.
    sessionId = "other-unsent-chat";
    rows = turnView(base, new Set());
    await render();
    expect(scroller().scrollHeight).toBe(beforeHeight);

    sessionId = "send-top-room";
    rows = turnView([...base, row("user-13", "user", "Short question"), row("a-13", "assistant", "Done.")], new Set());
    await render();
    expect(Math.abs(scroller().scrollHeight - anchoredHeight)).toBeLessThanOrEqual(4);
  } finally {
    await act(async () => root.unmount());
  }
});

test("sent turn keeps Thinking connected right under Working for and streaming replies with composited placement", async () => {
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true });
  const base = turnsOf(12);
  let rows = turnView(base, new Set());
  let sends = 0;
  let working = false;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const placedY = (node: HTMLElement) => {
    const match = /translateY\((-?\d+(?:\.\d+)?)px\)/.exec(node.style.transform);
    return (
      (Number.parseFloat(node.style.top) || 0) +
      (Number.parseFloat(node.style.marginTop) || 0) +
      (match ? Number.parseFloat(match[1]!) : 0)
    );
  };
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          working={working}
          sessionId="send-thinking-connected"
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

    // Send a prompt into an active turn: prompt anchors near the top with sendTopRoom > 0 below it.
    sends += 1;
    working = true;
    rows = turnView([...base, row("user-13", "user", "Did we merge the thinking gap fix?")], new Set(), {
      working: true,
    });
    await render();

    // Confirm the sent-turn floor is active (hundreds of px of open viewport room under the turn).
    expect(scroller().scrollHeight).toBeGreaterThan(beforeHeight + 200);

    const thread = dom.window.document.querySelector<HTMLElement>(".acpmux-thread")!;
    expect(thread.hasAttribute("data-pin-live")).toBe(false);

    const worked = dom.window.document.querySelector<HTMLElement>('[data-row-id="worked-user-13"]')!;
    const live = dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!;
    expect(worked).toBeTruthy();
    expect(live).toBeTruthy();

    // Thinking must sit right beneath Working for, not stranded hundreds of px down at the floor foot.
    const workedY = placedY(worked);
    const liveY = placedY(live);
    expect(liveY).toBeGreaterThan(workedY);
    expect(liveY - workedY).toBeLessThanOrEqual(100);

    // Thinking uses composited translateY placement (top: 0px) so downward travel under streaming
    // replies triggers zero Chromium layout-shift (CLS), while regular rows keep normal `top`.
    expect(live.style.top).toBe("0px");
    expect(live.style.transform).toMatch(/^translateY\(-?\d+(?:\.\d+)?px\)$/);
    expect(Number.parseFloat(worked.style.top)).toBeGreaterThan(0);
    expect(worked.style.transform).toBe("");

    // As the reply streams in beneath Working for, Thinking rides right beneath it with zero top shift.
    rows = turnView(
      [
        ...base,
        row("user-13", "user", "Did we merge the thinking gap fix?"),
        {
          ...row("a-13", "assistant", "First paragraph of the reply.\n\nSecond paragraph of the reply."),
          streaming: true,
        },
      ],
      new Set(),
      { working: true },
    );
    await render();

    const reply = dom.window.document.querySelector<HTMLElement>('[data-row-id="a-13"]')!;
    const liveAfter = dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!;
    const replyY = placedY(reply);
    const liveAfterY = placedY(liveAfter);
    expect(liveAfterY).toBeGreaterThan(replyY);
    expect(liveAfterY - replyY).toBeLessThanOrEqual(200);
    expect(liveAfterY).toBeGreaterThan(liveY);
    expect(liveAfter.style.top).toBe("0px");
    expect(liveAfter.style.transform).toMatch(/^translateY\(-?\d+(?:\.\d+)?px\)$/);
  } finally {
    await act(async () => root.unmount());
  }
});

test("mounted Working for shrink moves Thinking without leaving a gap", async () => {
  const base = turnsOf(12);
  let rows = turnView([...base, row("user-13", "user", "A prompt with a shorter rendered body")], new Set(), {
    working: true,
  });
  const root = createRoot(dom.window.document.getElementById("root")!);
  const placedY = (node: HTMLElement) => {
    const match = /translateY\((-?\d+(?:\.\d+)?)px\)/.exec(node.style.transform);
    return (
      (Number.parseFloat(node.style.top) || 0) +
      (Number.parseFloat(node.style.marginTop) || 0) +
      (match ? Number.parseFloat(match[1]!) : 0)
    );
  };
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          working
          sessionId="mounted-working-shrink"
          rows={rows}
          sends={1}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );

    const worked = dom.window.document.querySelector<HTMLElement>('[data-row-id="worked-user-13"]')!;
    const live = dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!;
    const before = placedY(live) - placedY(worked);
    expect(before).toBeGreaterThan(0);

    await fireRowResize(worked, 20);

    const workedAfter = dom.window.document.querySelector<HTMLElement>('[data-row-id="worked-user-13"]')!;
    const liveAfter = dom.window.document.querySelector<HTMLElement>('[data-row-id="thinking-live"]')!;
    const after = placedY(liveAfter) - placedY(workedAfter);
    expect(after).toBeLessThan(before);
    expect(after).toBeLessThanOrEqual(100);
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

    // Release follow just above the end, come back to it, then wheel down with 0 scroll delta: following
    // resumes only at the end itself (REACHED_END_TOLERANCE).
    await act(async () => {
      scroller().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "PageUp", bubbles: true }));
      scroller().scrollTop = latest - 6;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20, bubbles: true }));
    });
    expect(following).toBe(false);
    await act(async () => {
      scroller().scrollTop = latest;
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20, bubbles: true }));
    });
    expect(following).toBe(true);
  } finally {
    await act(async () => root.unmount());
  }
});

test("scrolled up, a scroll to the end the reader did not make never turns following back on", async () => {
  const rows = turnView(turnsOf(16), new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="layout-moves-to-end"
          rows={rows}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    const latest = scrollerEnd(scroller());
    await act(async () => {
      scroller().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "PageUp", bubbles: true }));
      scroller().scrollTop = 100;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    // Layout changes (a row resized above the view, the browser's scroll anchoring) move the offset down
    // with no wheel or key from the reader, the last of them to the end.
    for (const top of [300, latest]) {
      await act(async () => {
        scroller().scrollTop = top;
        scroller().dispatchEvent(new dom.window.Event("scroll"));
      });
    }
    expect(following).toBe(false);
    // The reader's own wheel down at the end does turn it back on.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20, bubbles: true }));
    });
    expect(following).toBe(true);
  } finally {
    await act(async () => root.unmount());
  }
});

test("scrolled up, the reader's own down input brings following back at the end; a stale one does not", async () => {
  const rows = turnView(turnsOf(16), new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const realNow = performance.now.bind(performance);
  let skew = 0;
  performance.now = () => realNow() + skew;
  const scrollTo = (top: number) =>
    act(async () => {
      scroller().scrollTop = top;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
  const goUp = async () => {
    await act(async () => {
      scroller().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "PageUp", bubbles: true }));
    });
    await scrollTo(100);
    expect(following).toBe(false);
  };
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="reader-down-allows"
          rows={rows}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    const latest = scrollerEnd(scroller());

    // A wheel down that leaves the view above the end, then its scroll reaching the end: following.
    await goUp();
    await act(async () => {
      scroller().scrollTop = latest - 200;
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 120, bubbles: true }));
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    await scrollTo(latest);
    expect(following).toBe(true);

    // A Space (page down) whose scroll reaches the end: following.
    await goUp();
    await act(async () => {
      scroller().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: " ", bubbles: true }));
    });
    await scrollTo(latest);
    expect(following).toBe(true);

    // A wheel down, then a scroll to the end well after the reader's input (a layout change): not following.
    await goUp();
    await act(async () => {
      scroller().scrollTop = 400;
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 120, bubbles: true }));
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    skew += 5_000;
    await scrollTo(latest);
    expect(following).toBe(false);
  } finally {
    performance.now = realNow;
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

test("window resize preserves visible row anchor when scrolled up and stays pinned when following", async () => {
  const longTurns = Array.from({ length: 22 }, (_, index) => [
    row(`user-${index + 1}`, "user", `Question ${index + 1} with enough words to wrap at narrow widths.`),
    row(
      `a-${index + 1}`,
      "assistant",
      `Answer ${index + 1}: ${"Detailed explanation sentence that wraps across multiple lines when the window shrinks. ".repeat(4)}`,
    ),
    { ...row(`end-${index + 1}`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();
  const rows = turnView(longTurns, new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="resize-preserve"
          rows={rows}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  const fireResize = (width: number, height: number) =>
    act(async () => {
      viewportWidth = width;
      viewportHeight = height;
      for (const cb of resizeCallbacks.slice()) cb();
    });
  const rowScreenTop = (id: string) => {
    const node = scroller().querySelector<HTMLElement>(`.acpmux-row[data-row-id="${id}"]`);
    if (!node) return undefined;
    return parseFloat(node.style.top) - scroller().scrollTop;
  };
  try {
    await render();
    // 1. While following at the bottom, shrinking and growing the window stays pinned to the bottom.
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));
    await fireResize(340, 420);
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));
    await fireResize(760, 600);
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));

    // 2. Scroll up to a mid-chat prompt and record its exact viewport offset.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -200, bubbles: true }));
      scroller().scrollTop = 1400;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    const mounted = [...scroller().querySelectorAll<HTMLElement>(".acpmux-row")];
    const targetNode = mounted.find((node) => parseFloat(node.style.top) >= scroller().scrollTop);
    expect(targetNode).toBeDefined();
    const anchorId = targetNode!.dataset.rowId!;
    const beforeScreenY = rowScreenTop(anchorId)!;

    // Shrink both width and height dramatically: the anchored row stays at its viewport offset.
    await fireResize(340, 420);
    expect(following).toBe(false);
    const afterShrinkScreenY = rowScreenTop(anchorId);
    expect(afterShrinkScreenY).toBeDefined();
    expect(Math.abs(afterShrinkScreenY! - beforeScreenY)).toBeLessThanOrEqual(4);

    // Restore original width and height: the anchored row remains in place.
    const errors: string[] = [];
    const origError = console.error;
    console.error = (...args: unknown[]) => errors.push(args.map(String).join(" "));
    try {
      await fireResize(760, 600);
    } finally {
      console.error = origError;
    }
    expect(errors.some((line) => line.includes("flushSync"))).toBe(false);
    expect(following).toBe(false);
    const afterRestoreScreenY = rowScreenTop(anchorId);
    expect(afterRestoreScreenY).toBeDefined();
    expect(Math.abs(afterRestoreScreenY! - beforeScreenY)).toBeLessThanOrEqual(4);

    // 3. Immediately scrolling within the resize settle window cancels restore and never snaps back.
    await fireResize(340, 420);
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -300, bubbles: true }));
      scroller().scrollTop = 320;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(scroller().scrollTop).toBe(320);
    await act(async () => {
      for (const cb of resizeCallbacks.slice()) cb();
    });
    expect(scroller().scrollTop).toBe(320);
  } finally {
    await act(async () => root.unmount());
  }
});

test("pre-ResizeObserver native clamp during tall resize does not overwrite the saved reading anchor", async () => {
  const rows = turnView(turnsOf(16), new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="pre-ro-clamp"
          rows={rows}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    const end600 = scrollerEnd(scroller());
    const parked = Math.max(0, end600 - 120);
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      scroller().scrollTop = parked;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    expect(scroller().scrollTop).toBe(parked);

    // Chromium resizes viewport taller (600 -> 850) and delivers native scroll clamp BEFORE ResizeObserver.
    await act(async () => {
      viewportHeight = 850;
      const clamped = scrollerEnd(scroller());
      expect(clamped).toBeLessThan(parked);
      scroller().scrollTop = clamped;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    await act(async () => {
      for (const cb of resizeCallbacks.slice()) cb();
    });

    // Shrinking back to 600 restores the original parked scroll position instead of staying clamped.
    await act(async () => {
      viewportHeight = 600;
      for (const cb of resizeCallbacks.slice()) cb();
    });
    expect(following).toBe(false);
    expect(Math.abs(scroller().scrollTop - parked)).toBeLessThanOrEqual(4);
  } finally {
    await act(async () => root.unmount());
  }
});

test("useChatVirtualizer keeps streaming tokens O(1) and evicts shed itemSizeCache keys", async () => {
  const { useChatVirtualizer } = await import("../src/ui/useChatVirtualizer");
  const { useRef } = await import("react");
  let keyCalls = 0;
  let estimateCalls = 0;
  let latestApi: ReturnType<typeof useChatVirtualizer>["api"] | undefined;
  let currentIds = Array.from({ length: 1_500 }, (_, i) => `row-${i}`);

  function Harness({ ids, tick }: { ids: string[]; tick: number }) {
    const ref = useRef<HTMLDivElement>(null);
    const version = `s:${ids.length}:${ids[0] ?? ""}:${ids.at(-1) ?? ""}:${ids.length > 1 ? (ids.at(-2) ?? "") : ""}`;
    const v = useChatVirtualizer({
      count: ids.length,
      getScrollElement: () => ref.current,
      estimateSize: () => {
        estimateCalls += 1;
        return 60;
      },
      getItemKey: (index) => {
        keyCalls += 1;
        return ids[index] ?? index;
      },
      itemKeyVersion: version,
      measureElement: () => 64,
      followOnAppend: "auto",
      scrollEndThreshold: 64,
      overscan: 4,
      paddingStart: 0,
      paddingEnd: 0,
      initialRect: { width: 760, height: 600 },
    });
    latestApi = v.api;
    return (
      <div ref={ref} data-tick={tick}>
        <div className="acpmux-spacer" style={{ height: v.totalSize }} />
      </div>
    );
  }

  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<Harness ids={currentIds} tick={0} />));
    keyCalls = 0;
    estimateCalls = 0;

    // 30 streamed token re-renders with identical structural keys must NOT rebuild all 1,500 items.
    for (let tick = 1; tick <= 30; tick += 1) {
      currentIds = [...currentIds];
      await act(async () => root.render(<Harness ids={currentIds} tick={tick} />));
    }
    expect(estimateCalls).toBe(0);
    expect(keyCalls).toBeLessThan(200);

    // Growing and shedding 3,000 rows down to 500 live rows keeps itemSizeCache bounded (no leak).
    let nextId = 1_500;
    for (let round = 0; round < 6; round += 1) {
      const added = Array.from({ length: 500 }, () => `row-${nextId++}`);
      currentIds = [...currentIds, ...added].slice(-500);
      await act(async () => root.render(<Harness ids={currentIds} tick={100 + round} />));
      // Simulate measuring 300 rows per round so itemSizeCache would grow unboundedly without eviction.
      const dummy = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(dummy);
      await act(async () => {
        for (let idx = 0; idx < 300; idx += 1) {
          dummy.setAttribute("data-index", String(idx));
          latestApi!.measureElement(dummy);
        }
      });
      dummy.remove();
    }
    // One more shed commit triggers eviction once cache exceeds max(count * 2, 1024).
    currentIds = [...currentIds.slice(1), `row-${nextId++}`];
    await act(async () => root.render(<Harness ids={currentIds} tick={200} />));
    expect(latestApi!.getCachedSizeCount()).toBeLessThanOrEqual(1_024);
  } finally {
    await act(async () => root.unmount());
  }
});

test("in-place mid-list row ID replacement updates virtualizer keys and measurements", async () => {
  const base = turnsOf(12);
  let rows = turnView(base, new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="mid-list-id-swap"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    // Scroll to the middle of the chat so row index 4 is mounted and > 2 rows remain after it.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -300, bubbles: true }));
      scroller().scrollTop = 250;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    const swapped = rows.slice();
    const targetIdx = rows.findIndex((r, i) => i >= 2 && i < rows.length - 3 && r.kind === "assistant");
    expect(targetIdx).toBeGreaterThanOrEqual(2);
    const oldId = swapped[targetIdx]!.id;
    const nextId = swapped[targetIdx + 1]!.id;
    const nextTopBefore = parseFloat(
      scroller().querySelector<HTMLElement>(`.acpmux-row[data-row-id="${nextId}"]`)!.style.top,
    );
    swapped[targetIdx] = {
      ...swapped[targetIdx]!,
      id: `${oldId}-replaced`,
      text: Array.from({ length: 10 }, (_, i) => `Taller replacement paragraph ${i + 1}.`).join("\n\n"),
    };
    rows = swapped;
    await render();
    expect(scroller().querySelector(`.acpmux-row[data-row-id="${oldId}-replaced"]`)).not.toBeNull();
    expect(scroller().querySelector(`.acpmux-row[data-row-id="${oldId}"]`)).toBeNull();
    const nextTopAfter = parseFloat(
      scroller().querySelector<HTMLElement>(`.acpmux-row[data-row-id="${nextId}"]`)!.style.top,
    );
    expect(nextTopAfter).toBeGreaterThan(nextTopBefore + 100);
  } finally {
    await act(async () => root.unmount());
  }
});

test("useChatVirtualizer preserves prepend anchor after measuring top row with versioned itemKeyVersion", async () => {
  const { useChatVirtualizer } = await import("../src/ui/useChatVirtualizer");
  const { useRef } = await import("react");
  let latestApi: ReturnType<typeof useChatVirtualizer>["api"] | undefined;
  let scrollEl: HTMLDivElement | null = null;
  let ids = Array.from({ length: 20 }, (_, i) => `row-${i + 10}`);
  let version = 1;

  function PrependHarness({ items, ver }: { items: string[]; ver: number }) {
    const ref = useRef<HTMLDivElement>(null);
    const v = useChatVirtualizer({
      count: items.length,
      getScrollElement: () => ref.current,
      estimateSize: () => 50,
      getItemKey: (index) => items[index] ?? index,
      itemKeyVersion: ver,
      measureElement: () => 60,
      followOnAppend: false,
      scrollEndThreshold: -1,
      overscan: 2,
      paddingStart: 0,
      paddingEnd: 0,
      initialOffset: 0,
      initialRect: { width: 760, height: 600 },
    });
    latestApi = v.api;
    return (
      <div
        ref={(node) => {
          ref.current = node;
          scrollEl = node;
        }}
      >
        <div className="acpmux-spacer" style={{ height: v.totalSize }} />
      </div>
    );
  }

  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<PrependHarness items={ids} ver={version} />));
    expect(scrollEl!.scrollTop).toBe(0);

    // Measure row 0 (bumps itemSizeCacheVersion) right before prepending 10 older rows.
    const node0 = dom.window.document.createElement("div");
    node0.setAttribute("data-index", "0");
    dom.window.document.body.appendChild(node0);
    await act(async () => latestApi!.measureElement(node0));
    node0.remove();

    ids = [...Array.from({ length: 10 }, (_, i) => `row-${i}`), ...ids];
    version += 1;
    await act(async () => root.render(<PrependHarness items={ids} ver={version} />));
    // Prepending 10 x 50px rows must shift scrollTop by +500px so `row-10` stays anchored at 0.
    expect(scrollEl!.scrollTop).toBe(500);
  } finally {
    await act(async () => root.unmount());
  }
});

test("multi-line composer shrink clamp on Enter never scrolls up or drops follow", async () => {
  const base = turnsOf(16);
  let rows = turnView(base, new Set());
  let sends = 0;
  let following = true;
  let dockHeight = 240;
  const dockEl = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(dockEl);
  dockEl.getBoundingClientRect = () =>
    ({
      left: 0,
      top: viewportHeight - dockHeight,
      width: viewportWidth,
      height: dockHeight,
      right: viewportWidth,
      bottom: viewportHeight,
    }) as DOMRect;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="send-composer-shrink"
          rows={rows}
          sends={sends}
          dock={dockEl}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    scroller().getBoundingClientRect = () =>
      ({
        left: 0,
        top: 0,
        width: viewportWidth,
        height: viewportHeight,
        right: viewportWidth,
        bottom: viewportHeight,
      }) as DOMRect;
    await act(async () => {
      for (const cb of resizeCallbacks.slice()) cb();
    });
    expect(following).toBe(true);
    const beforeSendTop = scroller().scrollTop;
    expect(beforeSendTop).toBe(scrollerEnd(scroller()));

    // Enter shrinks the multi-line composer by 150px, Chromium clamps scrollTop downward and emits
    // a scroll event while the newly sent prompt + reply arrive.
    dockHeight = 90;
    sends += 1;
    rows = turnView(
      [...base, row("user-17", "user", "Multi-line prompt sent"), row("a-17", "assistant", "Immediate reply chunk.")],
      new Set(),
    );
    await act(async () => {
      for (const cb of resizeCallbacks.slice()) cb();
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    await render();
    await act(async () => {
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(true);
    expect(scroller().scrollTop).toBe(scrollerEnd(scroller()));
  } finally {
    await act(async () => root.unmount());
    dockEl.remove();
  }
});

test("olderRoomPx clamps upward flings to the first loaded row and editable targets ignore transcript keydown", async () => {
  const rows = turnView(turnsOf(20), new Set());
  let olderAsks = 0;
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="bounds-and-keys"
          rows={rows}
          canLoadOlder
          promptCount={200}
          onLoadOlder={() => {
            olderAsks += 1;
            return Promise.resolve();
          }}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    // Typing/arrow keys inside an editable input inside the scroller (e.g. Find bar) must not unfollow.
    const input = dom.window.document.createElement("input");
    scroller().appendChild(input);
    await act(async () => {
      input.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "ArrowUp", bubbles: true }));
    });
    expect(following).toBe(true);
    input.remove();

    // Fling into older reserve room clamps back to olderRoom and triggers onLoadOlder.
    const spacer = scroller().querySelector<HTMLElement>(".acpmux-spacer")!;
    const room = Number(spacer.dataset.olderRoom);
    expect(room).toBeGreaterThan(0);
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -4000, bubbles: true }));
      scroller().scrollTop = Math.max(0, room - 500);
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(scroller().scrollTop).toBe(room);
    expect(olderAsks).toBeGreaterThan(0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("TanStackTranscript inViewNow returns null while following and only viewport-visible rows when scrolled up", async () => {
  const rows = turnView(turnsOf(20), new Set());
  const inViewRef: { current: (() => readonly string[] | null) | undefined } = { current: undefined };
  const onScreenRef: { current: (() => readonly string[] | null) | undefined } = { current: undefined };
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="in-view-contract"
          rows={rows}
          inViewNow={inViewRef}
          onScreenNow={onScreenRef}
          onFollowingChange={(value) => (following = value)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(following).toBe(true);
    // While following at the bottom, inViewNow MUST return null so turn-end / steer shaping
    // does not treat the reader as scrolled up and hold Worked for open.
    expect(inViewRef.current?.()).toBeNull();
    const bottomScreen = onScreenRef.current?.();
    expect(bottomScreen && bottomScreen.length > 0).toBe(true);

    // Scroll up near the top: inViewNow returns only rows intersecting [scrollTop, scrollTop + clientHeight],
    // excluding off-screen overscan and bottom rows.
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -400, bubbles: true }));
      scroller().scrollTop = 0;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);
    const topView = inViewRef.current?.();
    expect(topView && topView.length > 0).toBe(true);
    expect(topView).toContain("user-1");
    expect(topView).not.toContain("a-20");
    expect(topView).toEqual(onScreenRef.current?.());

    // Returning to the bottom restores following and inViewNow returns null again.
    await act(async () => {
      dom.window.document.body.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "End", bubbles: true }));
    });
    expect(following).toBe(true);
    expect(inViewRef.current?.()).toBeNull();
  } finally {
    await act(async () => root.unmount());
  }
});
