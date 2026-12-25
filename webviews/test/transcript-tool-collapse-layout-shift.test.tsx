// l10n-allow-file: test fixture prompts, answers, and tool calls, not shipped UI.
// Regression tests proving 0.00 px layout shift on the clicked header and all rows above it when
// expanding or collapsing tool calls, thinking blocks, and Worked/Working groups across:
//   1. Live streaming sent turn with Working for + expanded tool call + queued follow-up steer
//   2. Live running turn without sendTopRoom (reopened running chat / tall running turn)
//   3. Sent turn crossing the sendTopRoom === 0 <-> > 0 boundary on collapse
//   4. Short transcript (top-aligned AND foot-seated with unloaded older turns)
//   5. Long virtualized transcript scrolled mid-way (tool call, thinking block, Worked for)
//   6. Long virtualized transcript pinned at bottom (expand -> collapse round trip)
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

type ObservedEntry = { target: Element; cb: ResizeObserverCallback };
const observedEntries: ObservedEntry[] = [];

class MockResizeObserver {
  private cb: ResizeObserverCallback;
  private targets = new Set<Element>();
  constructor(cb: ResizeObserverCallback) {
    this.cb = cb;
  }
  observe(target: Element) {
    if (this.targets.has(target)) return;
    this.targets.add(target);
    observedEntries.push({ target, cb: this.cb });
  }
  unobserve(target: Element) {
    this.targets.delete(target);
    for (let i = observedEntries.length - 1; i >= 0; i -= 1) {
      if (observedEntries[i]!.target === target && observedEntries[i]!.cb === this.cb) {
        observedEntries.splice(i, 1);
      }
    }
  }
  disconnect() {
    for (const target of this.targets) this.unobserve(target);
  }
}
(dom.window as unknown as { ResizeObserver: typeof MockResizeObserver }).ResizeObserver = MockResizeObserver;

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
  PointerEvent: dom.window.MouseEvent,
  CustomEvent: dom.window.CustomEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: MockResizeObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEW_HEIGHT = 720;
const VIEW_WIDTH = 760;
const COLLAPSED_ROW_HEIGHT = 36;
const EXPANDED_TOOL_HEIGHT = 260;
const HUGE_TOOL_HEIGHT = 560;
const EXPANDED_THOUGHT_HEIGHT = 180;

Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
  configurable: true,
  get: () => VIEW_WIDTH,
});
installJsdomScroller(dom.window as never, () => VIEW_HEIGHT);

const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;

const heightOfRow = (row: HTMLElement): number => {
  const openFold = row.querySelector<HTMLElement>('.cv-fold[data-open="true"]');
  if (openFold) {
    if (row.querySelector('[data-tool-id="huge-tool"]')) return COLLAPSED_ROW_HEIGHT + HUGE_TOOL_HEIGHT;
    if (row.querySelector('.cv-thought__toggle[aria-expanded="true"]')) {
      return COLLAPSED_ROW_HEIGHT + EXPANDED_THOUGHT_HEIGHT;
    }
    return COLLAPSED_ROW_HEIGHT + EXPANDED_TOOL_HEIGHT;
  }
  return COLLAPSED_ROW_HEIGHT;
};

Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
  configurable: true,
  get(this: HTMLElement) {
    if (this.classList.contains("acpmux-row")) return heightOfRow(this);
    if (this.classList.contains("acpmux-scroll")) return VIEW_HEIGHT;
    if (this.classList.contains("acpmux-spacer")) return Math.max(VIEW_HEIGHT, px(this.style.height));
    return 0;
  },
});

const origGetBoundingClientRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement): DOMRect {
  if (this.classList.contains("acpmux-scroll")) {
    return {
      top: 0,
      bottom: VIEW_HEIGHT,
      height: VIEW_HEIGHT,
      left: 0,
      right: VIEW_WIDTH,
      width: VIEW_WIDTH,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    } as DOMRect;
  }
  const row = this.closest<HTMLElement>(".acpmux-row");
  if (row) {
    const view = row.closest<HTMLElement>(".acpmux-scroll");
    const thread = row.closest<HTMLElement>(".acpmux-thread");
    const match = /translateY\((-?\d+(?:\.\d+)?)px\)/.exec(row.style.transform);
    const placedTop = px(row.style.top) + px(row.style.marginTop) + (match ? Number.parseFloat(match[1]!) : 0);
    const h = row === this ? heightOfRow(row) : 28;
    const top = placedTop + px(thread?.style.top) - (view?.scrollTop ?? 0);
    return {
      top,
      bottom: top + h,
      height: h,
      left: 0,
      right: VIEW_WIDTH,
      width: VIEW_WIDTH,
      x: 0,
      y: top,
      toJSON: () => ({}),
    } as DOMRect;
  }
  return origGetBoundingClientRect.call(this);
};

function notifyResizes(target?: Element) {
  const entries = [...observedEntries];
  for (const entry of entries) {
    if (target && entry.target !== target) continue;
    const h = entry.target instanceof dom.window.HTMLElement ? entry.target.offsetHeight : 0;
    entry.cb(
      [
        {
          target: entry.target,
          contentRect: {
            width: VIEW_WIDTH,
            height: h,
            top: 0,
            left: 0,
            bottom: h,
            right: VIEW_WIDTH,
          } as DOMRectReadOnly,
          borderBoxSize: [{ inlineSize: VIEW_WIDTH, blockSize: h }],
          contentBoxSize: [{ inlineSize: VIEW_WIDTH, blockSize: h }],
          devicePixelContentBoxSize: [{ inlineSize: VIEW_WIDTH, blockSize: h }],
        } as unknown as ResizeObserverEntry,
      ],
      {} as ResizeObserver,
    );
  }
}

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { turnView, WORKED } = await import("../src/agent-session/acpmux/conversation/turns");
const { setChatDisplay, SEND_SCROLLS_TO_TOP_KEY } = await import("../src/agent-session/acpmux/chatDisplay");

afterEach(() => {
  observedEntries.length = 0;
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: false });
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

let nextAt = 1_000;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (nextAt += 1_000),
  ...extra,
});

const historyTurns = (count: number): AcpmuxRow[] =>
  Array.from({ length: count }, (_, i) => [
    row(`u-${i}`, "user", { text: `Question ${i} with context` }),
    row(`act-${i}`, "activity", {
      items: [
        {
          kind: "tool",
          text: "",
          tool: {
            id: `t-${i}`,
            kind: "command",
            title: `Run check-${i}`,
            command: `bun test file-${i}.ts`,
            output: "pass\n".repeat(12),
            status: "completed",
          },
        },
      ],
    }),
    row(`a-${i}`, "assistant", { text: `Answer ${i} explaining the details clearly.` }),
    row(`end-${i}`, "turnSummary", { status: "completed", toolCount: 1, durationMs: 1_200 }),
  ]).flat();

/** Watches every intermediate DOM commit on `.acpmux-spacer` and measures max drift of tracked nodes. */
function trackShiftsDuring(el: HTMLElement, nodes: HTMLElement[]) {
  const baseline = nodes.map((n) => n.getBoundingClientRect().top);
  const beforeScrollTop = el.scrollTop;
  let maxDrift = 0;
  let minScrollTop = el.scrollTop;
  let maxScrollTop = el.scrollTop;
  let spacerMin = px(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!.style.height);
  let spacerMax = spacerMin;
  const sample = () => {
    const st = el.scrollTop;
    if (st < minScrollTop) minScrollTop = st;
    if (st > maxScrollTop) maxScrollTop = st;
    const sh = px(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!.style.height);
    if (sh < spacerMin) spacerMin = sh;
    if (sh > spacerMax) spacerMax = sh;
    for (let i = 0; i < nodes.length; i += 1) {
      const n = nodes[i]!;
      if (!n.isConnected) continue;
      const drift = Math.abs(n.getBoundingClientRect().top - baseline[i]!);
      if (drift > maxDrift) maxDrift = drift;
    }
  };
  const spacer = el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!;
  const mo = new dom.window.MutationObserver(() => sample());
  mo.observe(spacer, { attributes: true, attributeFilter: ["style"] });
  // Also synchronously sample whenever spacer.style.height is written by React (before microtask MO)!
  const styleProto = Object.getPrototypeOf(spacer.style);
  const heightDesc = Object.getOwnPropertyDescriptor(styleProto, "height");
  let restored = false;
  if (heightDesc?.set && heightDesc.get) {
    Object.defineProperty(spacer.style, "height", {
      configurable: true,
      get: () => heightDesc.get!.call(spacer.style),
      set: (value: string) => {
        heightDesc.set!.call(spacer.style, value);
        sample();
      },
    });
  }
  return {
    sample,
    finish() {
      sample();
      mo.disconnect();
      if (!restored && heightDesc) {
        restored = true;
        delete (spacer.style as unknown as Record<string, unknown>).height;
      }
      return {
        maxDrift,
        minScrollTop,
        maxScrollTop,
        spacerMin,
        spacerMax,
        beforeScrollTop,
        afterScrollTop: el.scrollTop,
        finalDrifts: nodes.map((n, i) => Math.abs(n.getBoundingClientRect().top - baseline[i]!)),
      };
    },
  };
}

test("Scenario 1 (live sent turn + Working for + queued follow-up): expand/collapse Run update_steps has 0.00px shift on every commit", async () => {
  // The sent turn's floor is the opt-in `agentPane.display.sendScrollsToTop` (off by default).
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true });
  const base = historyTurns(10);
  let sends = 0;
  let expanded = new Set<string>();
  let rows = turnView(base, expanded);
  let jumpShown = false;
  let jumpEverFlashed = false;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;

  const render = (working: boolean) =>
    act(async () => {
      root.render(
        <VirtualTranscript
          streams
          working={working}
          jumpButton
          sessionId="live-sent-turn-queued-steer"
          rows={rows}
          sends={sends}
          expanded={expanded}
          onToggleActivity={(id) => {
            const next = new Set(expanded);
            if (next.has(id)) next.delete(id);
            else next.add(id);
            expanded = next;
          }}
          onJumpShownChange={(shown) => {
            jumpShown = shown;
            if (shown) jumpEverFlashed = true;
          }}
        />,
      );
    });

  try {
    await render(false);
    await act(async () => notifyResizes());

    // User sends a new prompt and expands Working for (with a thought, Run update_steps, a command, and a queued follow-up steer).
    sends += 1;
    expanded = new Set([`${WORKED}-u-live`]);
    const liveRows: AcpmuxRow[] = [
      ...base,
      row("u-live", "user", { text: "just code stuff up here locally and whatever and then make prs!" }),
      row("thought-live", "thought", {
        text: "Local workflow directives confirm direct repository contributions.",
      }),
      row("tool-steps", "activity", {
        items: [
          {
            kind: "tool",
            text: "",
            tool: {
              id: "update-steps-1",
              kind: "command",
              title: "Run update_steps",
              command: "update_steps",
              output: JSON.stringify({ steps: [{ status: "done", title: "Trace shifts" }] }, null, 2),
              status: "completed",
            },
          },
        ],
      }),
      row("note-mid", "assistant", { text: "Checking worktree status." }),
      // Queued follow-up steer below the running work (matching the screen recording)
      row("u-queued", "user", { text: "actually go get helpers doing stuff!!!", steer: "waiting" }),
    ];
    rows = turnView(liveRows, expanded, { working: true });
    await render(true);
    await act(async () => notifyResizes());

    const el = scroller();
    const userRow = el.querySelector<HTMLElement>('[data-row-id="u-live"]')!;
    const toolBtn = el.querySelector<HTMLButtonElement>('button[data-tool-id="update-steps-1"]')!;
    const toolRow = toolBtn.closest<HTMLElement>(".acpmux-row")!;
    expect(userRow).toBeTruthy();
    expect(toolBtn).toBeTruthy();

    jumpEverFlashed = false;

    // Expand Run update_steps (+260px)
    const expandTracker = trackShiftsDuring(el, [userRow, toolBtn]);
    await act(async () => {
      toolBtn.click();
    });
    await act(async () => {
      notifyResizes(toolRow);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    const expandRes = expandTracker.finish();
    expect(toolBtn.getAttribute("aria-expanded")).toBe("true");
    expect(expandRes.maxDrift).toBe(0);
    expect(expandRes.finalDrifts).toEqual([0, 0]);
    expect(jumpEverFlashed).toBe(false);
    expect(jumpShown).toBe(false);

    // Collapse Run update_steps (-260px) — reproduces the violent ~260px 1-frame slam!
    const collapseTracker = trackShiftsDuring(el, [userRow, toolBtn]);
    await act(async () => {
      toolBtn.click();
    });
    await act(async () => {
      notifyResizes(toolRow);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    const collapseRes = collapseTracker.finish();
    expect(toolBtn.getAttribute("aria-expanded")).toBe("false");
    expect(collapseRes.maxDrift).toBe(0);
    expect(collapseRes.finalDrifts).toEqual([0, 0]);
    expect(collapseRes.minScrollTop).toBe(collapseRes.beforeScrollTop);
    expect(collapseRes.afterScrollTop).toBe(collapseRes.beforeScrollTop);
    expect(jumpEverFlashed).toBe(false);
    expect(jumpShown).toBe(false);

    // Also expand and collapse the Thinking block above Run update_steps in the same live sent turn: 0.00px shift!
    const thoughtBtn = el.querySelector<HTMLButtonElement>("button.cv-thought__toggle");
    if (thoughtBtn) {
      const thoughtRow = thoughtBtn.closest<HTMLElement>(".acpmux-row")!;
      const tExp = trackShiftsDuring(el, [userRow, thoughtBtn]);
      await act(async () => thoughtBtn.click());
      await act(async () => {
        notifyResizes(thoughtRow);
        notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
      });
      expect(tExp.finish().maxDrift).toBe(0);

      const tCol = trackShiftsDuring(el, [userRow, thoughtBtn]);
      await act(async () => thoughtBtn.click());
      await act(async () => {
        notifyResizes(thoughtRow);
        notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
      });
      expect(tCol.finish().maxDrift).toBe(0);
      expect(jumpEverFlashed).toBe(false);
    }
  } finally {
    await act(async () => root.unmount());
  }
});

test("Scenario 2 (live running turn without sendTopRoom): collapsing an expanded tool call holds 0.00px shift while working and releases when turn finishes", async () => {
  const base = historyTurns(10);
  const liveRows: AcpmuxRow[] = [
    ...base,
    row("u-reopened", "user", { text: "Continue checking logs" }),
    row("tool-reopened", "activity", {
      items: [
        {
          kind: "tool",
          text: "",
          tool: {
            id: "reopened-tool-1",
            kind: "command",
            title: "Run test suite",
            command: "bun test",
            output: "line 1\nline 2\nline 3",
            status: "completed",
          },
        },
      ],
    }),
  ];
  const expanded = new Set([`${WORKED}-u-reopened`]);
  let rows = turnView(liveRows, expanded, { working: true });
  let working = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;

  const render = () =>
    act(async () => {
      root.render(
        <VirtualTranscript
          streams
          working={working}
          sessionId="live-no-sendtop"
          rows={rows}
          sends={0}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });

  try {
    await render();
    await act(async () => notifyResizes());

    const el = scroller();
    const userRow = el.querySelector<HTMLElement>('[data-row-id="u-reopened"]')!;
    const toolBtn = el.querySelector<HTMLButtonElement>('button[data-tool-id="reopened-tool-1"]')!;
    const toolRow = toolBtn.closest<HTMLElement>(".acpmux-row")!;

    // Expand tool call, then scroll to bottom (simulating already-expanded tool call at live bottom)
    await act(async () => toolBtn.click());
    await act(async () => notifyResizes(toolRow));
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 400, bubbles: true }));
      el.scrollTop = scrollerEnd(el);
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    const expandedEnd = scrollerEnd(el);
    expect(el.scrollTop).toBe(expandedEnd);

    // Collapse tool call while working === true: clicked header and rows above MUST NOT shift!
    const collapseTracker = trackShiftsDuring(el, [userRow, toolBtn]);
    await act(async () => toolBtn.click());
    await act(async () => {
      notifyResizes(toolRow);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    const collapseRes = collapseTracker.finish();
    expect(toolBtn.getAttribute("aria-expanded")).toBe("false");
    expect(collapseRes.maxDrift).toBe(0);
    expect(collapseRes.finalDrifts).toEqual([0, 0]);

    // When the turn finishes (working = false), temporary tail room releases cleanly (no permanent blank space).
    working = false;
    rows = turnView([...liveRows, row("a-done", "assistant", { text: "All done." })], new Set(), { working: false });
    await render();
    await act(async () => notifyResizes());
    expect(scrollerEnd(el)).toBeLessThan(expandedEnd);
  } finally {
    await act(async () => root.unmount());
  }
});

test("Scenario 3 (sent turn crossing sendTopRoom 0 <-> >0 boundary): collapsing a tall tool call while following at bottom has 0.00px shift", async () => {
  // The sent turn's floor is the opt-in `agentPane.display.sendScrollsToTop` (off by default).
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true });
  const base = historyTurns(10);
  let sends = 0;
  let expanded = new Set<string>();
  let rows = turnView(base, expanded);
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;

  const render = (working: boolean) =>
    act(async () => {
      root.render(
        <VirtualTranscript
          streams
          working={working}
          sessionId="sent-turn-boundary"
          rows={rows}
          sends={sends}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });

  try {
    await render(false);
    await act(async () => notifyResizes());

    sends += 1;
    expanded = new Set([`${WORKED}-u-boundary`]);
    rows = turnView(
      [
        ...base,
        row("u-boundary", "user", { text: "Inspect big output" }),
        row("tool-huge", "activity", {
          items: [
            {
              kind: "tool",
              text: "",
              tool: {
                id: "huge-tool",
                kind: "command",
                title: "Dump huge log",
                command: "cat big.log",
                output: "line\n".repeat(40),
                status: "completed",
              },
            },
          ],
        }),
      ],
      expanded,
      { working: true },
    );
    await render(true);
    await act(async () => notifyResizes());

    const el = scroller();
    const userRow = el.querySelector<HTMLElement>('[data-row-id="u-boundary"]')!;
    const toolBtn = el.querySelector<HTMLButtonElement>('button[data-tool-id="huge-tool"]')!;
    const toolRow = toolBtn.closest<HTMLElement>(".acpmux-row")!;

    // Expand huge tool call (+560px) so turnHeight > visibleHeight and sendTopRoom drops to 0.
    await act(async () => toolBtn.click());
    await act(async () => notifyResizes(toolRow));

    // Scroll down to bottom so following re-engages while sendTopRoom === 0.
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 300, bubbles: true }));
      el.scrollTop = scrollerEnd(el);
      el.dispatchEvent(new dom.window.Event("scroll"));
    });

    // Now collapse huge tool call (-560px): turnHeight drops back below visibleHeight so sendTopRoom jumps 0 -> >0!
    // virtual-core wasAtEnd must NOT yank scrollTop down before sendTopRoom recomputes!
    const collapseTracker = trackShiftsDuring(el, [userRow, toolBtn]);
    await act(async () => toolBtn.click());
    await act(async () => {
      notifyResizes(toolRow);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    const collapseRes = collapseTracker.finish();
    expect(toolBtn.getAttribute("aria-expanded")).toBe("false");
    expect(collapseRes.maxDrift).toBe(0);
    expect(collapseRes.finalDrifts).toEqual([0, 0]);
  } finally {
    await act(async () => root.unmount());
  }
});

test("Scenario 4 (short transcript — both top-aligned and foot-seated): expand/collapse tool call & Worked for has 0.00px shift above", async () => {
  const shortSource: AcpmuxRow[] = [
    row("short-u-0", "user", { text: "Quick question" }),
    row("short-act-0", "activity", {
      items: [
        {
          kind: "tool",
          text: "",
          tool: {
            id: "short-t-0",
            kind: "command",
            title: "Run a",
            command: "ls",
            output: "a\nb\nc",
            status: "completed",
          },
        },
      ],
    }),
    row("short-a-0", "assistant", { text: "Done." }),
    row("short-end-0", "turnSummary", { status: "completed", toolCount: 1, durationMs: 500 }),
  ];

  for (const footSeated of [false, true]) {
    let expanded = new Set<string>();
    const root = createRoot(dom.window.document.getElementById("root")!);
    const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const render = () =>
      act(async () => {
        root.render(
          <VirtualTranscript
            streams
            canLoadOlder={footSeated}
            noOlderTurns={!footSeated}
            sessionId={`short-${footSeated ? "foot" : "top"}`}
            rows={turnView(shortSource, expanded)}
            expanded={expanded}
            onToggleActivity={(id) => {
              const next = new Set(expanded);
              if (next.has(id)) next.delete(id);
              else next.add(id);
              expanded = next;
            }}
          />,
        );
      });

    try {
      await render();
      await act(async () => notifyResizes());
      await render();
      await act(async () => notifyResizes());
      const el = scroller();
      const userRow = el.querySelector<HTMLElement>('[data-row-id="short-u-0"]')!;
      const workedId = `${WORKED}-short-u-0`;
      const workedBtn = el.querySelector<HTMLButtonElement>(`[data-row-id="${workedId}"] button.cv-worked`)!;
      expect(userRow).toBeTruthy();
      expect(workedBtn).toBeTruthy();

      const expandTracker = trackShiftsDuring(el, [userRow, workedBtn]);
      await act(async () => workedBtn.click());
      await render();
      await act(async () => notifyResizes());
      const expandRes = expandTracker.finish();
      expect(expandRes.maxDrift).toBe(0);
      expect(expandRes.finalDrifts).toEqual([0, 0]);

      const collapseTracker = trackShiftsDuring(el, [userRow, workedBtn]);
      await act(async () => workedBtn.click());
      await render();
      await act(async () => notifyResizes());
      const collapseRes = collapseTracker.finish();
      expect(collapseRes.maxDrift).toBe(0);
      expect(collapseRes.finalDrifts).toEqual([0, 0]);
    } finally {
      await act(async () => root.unmount());
    }
  }
});

test("Scenario 5 (long virtualized transcript scrolled mid-way): expand/collapse tool call & Worked for has 0.00px shift", async () => {
  const base = historyTurns(16);
  let expanded = new Set<string>([`${WORKED}-u-7`]);
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="long-mid-scroll"
          rows={turnView(base, expanded)}
          expanded={expanded}
          onToggleActivity={(id) => {
            const next = new Set(expanded);
            if (next.has(id)) next.delete(id);
            else next.add(id);
            expanded = next;
          }}
        />,
      );
    });

  try {
    await render();
    await act(async () => notifyResizes());
    const el = scroller();

    // Scroll to the middle of the transcript (around turn 7)
    const midTop = Math.round(scrollerEnd(el) * 0.45);
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -400, bubbles: true }));
      el.scrollTop = midTop;
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    await act(async () => notifyResizes());

    const workedId = `${WORKED}-u-7`;
    const userRow = el.querySelector<HTMLElement>('[data-row-id="u-7"]')!;
    const workedBtn = el.querySelector<HTMLButtonElement>(`[data-row-id="${workedId}"] button.cv-worked`)!;
    const toolBtn = el.querySelector<HTMLButtonElement>('button[data-tool-id="t-7"]')!;
    expect(userRow).toBeTruthy();
    expect(toolBtn).toBeTruthy();
    const toolRow = toolBtn.closest<HTMLElement>(".acpmux-row")!;

    // Expand tool call mid-transcript
    const expTracker = trackShiftsDuring(el, [userRow, workedBtn, toolBtn]);
    await act(async () => toolBtn.click());
    await act(async () => notifyResizes(toolRow));
    expect(expTracker.finish().maxDrift).toBe(0);

    // Collapse tool call mid-transcript
    const colTracker = trackShiftsDuring(el, [userRow, workedBtn, toolBtn]);
    await act(async () => toolBtn.click());
    await act(async () => notifyResizes(toolRow));
    expect(colTracker.finish().maxDrift).toBe(0);

    // Collapse Worked for mid-transcript: every painted frame (after React layout effects) has 0.00px drift.
    const beforeUserTop = userRow.getBoundingClientRect().top;
    const beforeWorkedTop = workedBtn.getBoundingClientRect().top;
    await act(async () => workedBtn.click());
    expect(Math.abs(userRow.getBoundingClientRect().top - beforeUserTop)).toBe(0);
    expect(Math.abs(workedBtn.getBoundingClientRect().top - beforeWorkedTop)).toBe(0);
    await render();
    expect(Math.abs(userRow.getBoundingClientRect().top - beforeUserTop)).toBe(0);
    expect(Math.abs(workedBtn.getBoundingClientRect().top - beforeWorkedTop)).toBe(0);
    await act(async () => notifyResizes());
    expect(Math.abs(userRow.getBoundingClientRect().top - beforeUserTop)).toBe(0);
    expect(Math.abs(workedBtn.getBoundingClientRect().top - beforeWorkedTop)).toBe(0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("Scenario 6 (long virtualized transcript pinned at bottom): expand then collapse tool call has 0.00px shift", async () => {
  const base = historyTurns(10);
  const rows = turnView(
    [
      ...base,
      row("u-bot", "user", { text: "Check bottom tool" }),
      row("act-bot", "activity", {
        items: [
          {
            kind: "tool",
            text: "",
            tool: {
              id: "bot-tool-1",
              kind: "command",
              title: "Run check",
              command: "bun run check",
              output: "all ok\n".repeat(12),
              status: "completed",
            },
          },
        ],
      }),
    ],
    new Set(),
  );
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="long-pinned-bottom"
          rows={rows}
          expanded={new Set()}
          onToggleActivity={() => {}}
        />,
      );
    });
    await act(async () => notifyResizes());

    const el = scroller();
    const userRow = el.querySelector<HTMLElement>('[data-row-id="u-bot"]')!;
    const toolBtn = el.querySelector<HTMLButtonElement>('button[data-tool-id="bot-tool-1"]')!;
    const toolRow = toolBtn.closest<HTMLElement>(".acpmux-row")!;

    // Expand tool call while pinned at bottom
    const expTracker = trackShiftsDuring(el, [userRow, toolBtn]);
    await act(async () => toolBtn.click());
    await act(async () => {
      notifyResizes(toolRow);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    expect(expTracker.finish().maxDrift).toBe(0);

    // Collapse tool call immediately after expanding: 0.00px drift
    const colTracker = trackShiftsDuring(el, [userRow, toolBtn]);
    await act(async () => toolBtn.click());
    await act(async () => {
      notifyResizes(toolRow);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    expect(colTracker.finish().maxDrift).toBe(0);
  } finally {
    await act(async () => root.unmount());
  }
});
