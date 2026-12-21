// l10n-allow-file: test fixture prompts, replies and tool titles, not shipped UI.
// Regression suite for:
// 1. [P0] pacedScroll adopting a diverged live scrollTop without updating scrolledTo.current,
//    causing anchorPass to misclassify unhandledMove and teleport scrollTop back down.
// 2. [P0] Unclamped preserveScrollAnchorTop writing scrollTop into the blank olderReserve spacer
//    when rows near rows[0] collapse (e.g. mid-turn preamble collapsing into Worked for).
// 3. [P0] VirtualTranscript passing scrolling to olderReserve so mid-fling older pages defer
//    downward reserve refinement until scroll rests.
// 4. [P1] Promptless mid-turn preambles (direct.ts, no foldId) folding into Worked for, plus
//    antigravity / agy turn fold style.
import { afterAll, expect, jest, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { installJsdomScroller } from "./support/jsdomScroller";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
let rafQueue: Array<{ id: number; cb: FrameRequestCallback }> = [];
let nextRafId = 1;
const flushRaf = (now = performance.now()) => {
  const pending = rafQueue;
  rafQueue = [];
  for (const item of pending) item.cb(now);
};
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
  requestAnimationFrame: (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    rafQueue.push({ id, cb });
    return id;
  },
  cancelAnimationFrame: (id: number) => {
    rafQueue = rafQueue.filter((item) => item.id !== id);
  },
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
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { turnView, WORKED } = await import("../src/agent-session/acpmux/conversation/turns");
const { turnFoldStyle, TURN_FOLD_STYLES } = await import("../src/agent-session/acpmux/conversation/turnFoldStyle");
const { HOLD_SETTLE_MS, releaseReaderScroll } = await import("../src/agent-session/acpmux/summary/heldWhileScrolling");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  text,
  version: 1,
  at: 1_000,
  ...extra,
});

const makeTurns = (from: number, count: number, longBody = true): AcpmuxRow[] =>
  Array.from({ length: count }, (_, offset) => {
    const index = from + offset;
    const body = longBody
      ? `Answer ${index}.\n\n` + "Detailed paragraph line for realistic height. ".repeat(8)
      : `Answer ${index}.`;
    return [
      row(`t${index}-user`, "user", `Question ${index}`, { at: index * 10_000 }),
      row(`t${index}-answer`, "assistant", body, { at: index * 10_000 + 2_000 }),
      row(`t${index}-end`, "turnSummary", undefined, {
        at: index * 10_000 + 5_000,
        status: "completed",
        durationMs: 3_000,
        turnId: `t${index}`,
      }),
    ];
  }).flat();

test("Bug 1: pacedScroll adopting a diverged upward fling does not teleport scrollTop back down on layout commit", async () => {
  jest.useFakeTimers();
  const rootEl = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(rootEl);
  const root = createRoot(rootEl);
  let now = 10_000;
  const origPerfNow = performance.now.bind(performance);
  performance.now = () => now;
  try {
    const initial = turnView(makeTurns(0, 30), new Set(), { now: 500_000 });
    const render = async (rows: AcpmuxRow[], working = true) => {
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="bug1-session"
            rows={rows}
            working={working}
            expanded={new Set()}
            onToggleActivity={() => {}}
          />,
        );
      });
    };
    await render(initial, true);
    const scroller = rootEl.querySelector<HTMLElement>(".acpmux-scroll")!;
    expect(scroller.scrollHeight).toBeGreaterThan(3_000);

    // 1. Reader scrolls up to ~65% and commits, leaving bottom follow.
    const parkedTop = Math.round(scroller.scrollHeight * 0.65);
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -200, bubbles: true }));
      scroller.scrollTop = parkedTop;
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      flushRaf(now);
    });
    expect(Math.abs(scroller.scrollTop - parkedTop)).toBeLessThan(2);

    // 2. Reader begins flinging up: a scroll event queues a pacer frame at parkedTop - 30,
    //    then momentum moves live scrollTop far up to ~20% before the rAF flushes.
    const queuedTop = parkedTop - 30;
    const flungTop = Math.round(scroller.scrollHeight * 0.2);
    await act(async () => {
      scroller.scrollTop = queuedTop;
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      // Before rAF fires, native momentum advances scrollTop much further up without another scroll event.
      scroller.scrollTop = flungTop;
      // Flush the pacer rAF: pacedScroll sees |node.scrollTop - frame.top| > 0.5 and adopts flungTop.
      flushRaf(now + 16);
    });
    expect(Math.abs(scroller.scrollTop - flungTop)).toBeLessThan(2);

    // 3. Past READER_SCROLL_MS (momentum coast / main-thread hitch), a streamed chunk grows the tail row.
    now += 1_500;
    const streamed = initial.map((item, idx) =>
      idx === initial.length - 2
        ? {
            ...item,
            version: item.version + 1,
            text: `${item.text}\n\nStreamed chunk paragraph 1.\n\nStreamed chunk paragraph 2.\n\nStreamed chunk paragraph 3.`,
          }
        : item,
    );
    await render(streamed, true);

    // Must remain near flungTop (~20%), NEVER teleport back down to parkedTop (~65%)!
    expect(Math.abs(scroller.scrollTop - flungTop)).toBeLessThan(50);
  } finally {
    releaseReaderScroll();
    performance.now = origPerfNow;
    jest.useRealTimers();
    await act(async () => {
      root.unmount();
    });
    rootEl.remove();
  }
});

test("Bug 2: collapsing tall rows near rows[0] while olderReserve is active never drives scrollTop into blank reserve", async () => {
  const rootEl = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(rootEl);
  const root = createRoot(rootEl);
  try {
    // 15 tall unfolded rows at the top (simulating a mid-turn preamble) followed by 10 normal turns,
    // with older history still unloaded (promptCount = 60 -> large olderReserve above rows[0]).
    const preamble: AcpmuxRow[] = Array.from({ length: 15 }, (_, i) =>
      row(`pre-${i}`, "assistant", `Tool output line ${i}.\n\n` + "Extra detail text. ".repeat(10), { at: 100 + i }),
    );
    const tail = makeTurns(40, 10);
    const beforeRows = [...preamble, ...tail];
    const render = async (rows: AcpmuxRow[]) => {
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="bug2-session"
            rows={rows}
            working={false}
            canLoadOlder
            promptCount={60}
            expanded={new Set()}
            onToggleActivity={() => {}}
          />,
        );
      });
    };
    await render(beforeRows);
    const scroller = rootEl.querySelector<HTMLElement>(".acpmux-scroll")!;
    const roomEl = () => rootEl.querySelector<HTMLElement>("[data-older-room]");
    const initialRoom = Number(roomEl()?.getAttribute("data-older-room") ?? 0);
    expect(initialRoom).toBeGreaterThan(1_000);

    // Scroll up near rows[0] (just inside the preamble, 40px below the top of loaded rows).
    const nearTop = initialRoom + 40;
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -400, bubbles: true }));
      scroller.scrollTop = nearTop;
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      flushRaf();
    });
    expect(scroller.scrollTop).toBeGreaterThanOrEqual(initialRoom);

    // Now the 15 preamble rows collapse into a single compact Worked for fold row while tail[0] survives!
    const collapsedFold = row("worked-row-pre", WORKED, undefined, {
      at: 100,
      durationMs: 12_000,
    });
    await render([collapsedFold, ...tail]);

    const afterRoom = Number(roomEl()?.getAttribute("data-older-room") ?? 0);
    expect(afterRoom).toBeGreaterThan(1_000);
    // scrollTop must NEVER be driven below afterRoom into the blank olderReserve spacer!
    expect(scroller.scrollTop).toBeGreaterThanOrEqual(afterRoom - 1);
  } finally {
    releaseReaderScroll();
    await act(async () => {
      root.unmount();
    });
    rootEl.remove();
  }
});

test("Bug 3: older page landing during active reader scroll defers reserve refinement until scroll rests", async () => {
  jest.useFakeTimers();
  const rootEl = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(rootEl);
  const root = createRoot(rootEl);
  let now = 20_000;
  const origPerfNow = performance.now.bind(performance);
  performance.now = () => now;
  try {
    // Start with 10 very tall turns at the tail so initial per-prompt estimate is large,
    // and 40 older prompts unloaded.
    const tail = makeTurns(40, 10, true);
    const render = async (rows: AcpmuxRow[]) => {
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="bug3-session"
            rows={rows}
            working={false}
            canLoadOlder
            promptCount={50}
            expanded={new Set()}
            onToggleActivity={() => {}}
          />,
        );
      });
    };
    await render(tail);
    const scroller = rootEl.querySelector<HTMLElement>(".acpmux-scroll")!;
    const roomAttr = () =>
      Number(rootEl.querySelector<HTMLElement>("[data-older-room]")?.getAttribute("data-older-room") ?? 0);
    const pinTop = () => {
      const el = rootEl.querySelector<HTMLElement>(`[data-row-id="t40-user"]`);
      return el ? Number.parseFloat(el.style.top) : undefined;
    };
    const roomBefore = roomAttr();
    expect(roomBefore).toBeGreaterThan(1_000);

    // Actively scroll up near t40-user so readerScroll is active and t40-user is mounted.
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -300, bubbles: true }));
      scroller.scrollTop = roomBefore + 20;
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      flushRaf();
    });
    const pinTopBefore = pinTop();
    expect(pinTopBefore).toBeDefined();

    // While actively scrolling, prepend 15 much shorter turns so the refined estimate drops sharply (> 400px).
    const olderShort = makeTurns(25, 15, false);
    await render([...olderShort, ...tail]);

    // Mid-scroll: pin position (reserve + pin's rowTop) must stay identical (deferred refinement)!
    const pinTopDuringScroll = pinTop();
    expect(pinTopDuringScroll).toBe(pinTopBefore);
    const roomDuringScroll = roomAttr();

    // Once scrolling settles (past HOLD_SETTLE_MS + SCROLL_GUARD_IDLE_MS + input hold), deferred refinement runs!
    await act(async () => {
      now += HOLD_SETTLE_MS + 1_500;
      jest.advanceTimersByTime(HOLD_SETTLE_MS + 1_500);
      flushRaf(now);
    });
    const roomAfterRest = roomAttr();
    expect(roomAfterRest).toBeLessThan(roomDuringScroll);
  } finally {
    releaseReaderScroll();
    performance.now = origPerfNow;
    jest.useRealTimers();
    await act(async () => {
      root.unmount();
    });
    rootEl.remove();
  }
});

test("Bug 4a: direct.ts promptless mid-turn preamble (no foldId) folds into Worked for with stable id", () => {
  const activity = (id: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
    id,
    version: 1,
    at,
    kind: "activity",
    items: [
      {
        kind: "tool",
        text: `Read ${id}`,
        tool: { id: `${id}-call`, title: `Read ${id}`, kind: "read", status: "completed" },
      },
    ],
    ...extra,
  });
  const preamble: AcpmuxRow[] = [
    activity("a1", 1_000),
    activity("a2", 2_000),
    activity("a3", 3_000),
    row("ans-1", "assistant", "Finished auditing the module.", { at: 4_000 }),
    row("end-1", "turnSummary", undefined, {
      at: 5_000,
      status: "completed",
      durationMs: 4_000,
      turnId: "turn-99",
      turnStartedAtMs: 500,
    }),
    row("u2", "user", "Next question", { at: 10_000 }),
    row("ans-2", "assistant", "Next answer.", { at: 12_000 }),
    row("end-2", "turnSummary", undefined, { at: 13_000, status: "completed", durationMs: 3_000, turnId: "turn-100" }),
  ];

  const folded = turnView(preamble, new Set(), { now: 20_000, agentFamily: "antigravity" });
  const ids = folded.map((r) => r.id);
  // Raw tool activity rows must NOT be dumped unfolded!
  expect(ids).not.toContain("a1");
  expect(ids).not.toContain("a2");
  expect(ids).not.toContain("a3");
  const worked = folded.find((r) => r.kind === WORKED);
  expect(worked?.id).toBe(`${WORKED}-row-turn-99`);
  expect(ids).toContain("ans-1");

  // Once the prompt arrives on the next older page, the Worked for fold ID stays identical.
  const withPrompt = [row("row-turn-99", "user", "Original prompt", { at: 500, turnId: "turn-99" }), ...preamble];
  const afterPrompt = turnView(withPrompt, new Set(), { now: 20_000, agentFamily: "antigravity" });
  expect(afterPrompt.find((r) => r.kind === WORKED)?.id).toBe(`${WORKED}-row-turn-99`);

  // Greetings (no activity) and background-only preambles must stay untouched.
  const greeting: AcpmuxRow[] = [
    row("hi", "assistant", "Hello! How can I help?", { at: 100 }),
    row("hi-end", "turnSummary", undefined, { at: 200, status: "completed", durationMs: 100, turnId: "turn-0" }),
  ];
  expect(turnView(greeting, new Set(), { now: 20_000 }).some((r) => r.kind === WORKED)).toBe(false);
});

test("Bug 4b: antigravity and agy families use WORKED_FOR fold style (runs: true)", () => {
  expect(turnFoldStyle("antigravity")).toBe(TURN_FOLD_STYLES.gemini!);
  expect(turnFoldStyle("antigravity-pro")).toBe(TURN_FOLD_STYLES.gemini!);
  expect(turnFoldStyle("agy")).toBe(TURN_FOLD_STYLES.gemini!);
  expect(turnFoldStyle("antigravity").runs).toBe(true);
  expect(turnFoldStyle("agy").runs).toBe(true);
});
