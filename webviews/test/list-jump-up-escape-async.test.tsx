import { afterAll, afterEach, expect, test } from "bun:test";
import { act, useRef } from "react";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  localStorage: dom.window.localStorage,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  KeyboardEvent: dom.window.KeyboardEvent,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { createRoot } = await import("react-dom/client");
const { useListJumpUp } = await import("../src/agent-session/acpmux/list/useListJumpUp");
const { useEscapeClosesSubagent } = await import("../src/agent-session/acpmux/subagents/subagentEscape");
const { keepIdle, loadIdle } = await import("../src/agent-session/acpmux/jumpUp");
const { jumpUpButton } = await import("../src/agent-session/acpmux/jumpUp.experiment");
const { EXPERIMENTS_STORAGE_KEY } = await import("../src/experiments/experiment");

type Root = ReturnType<typeof createRoot>;
let root: Root | null = null;
let container: HTMLDivElement | null = null;

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  dom.window.localStorage.clear();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const ROWS = Array.from({ length: 20 }, (_, i) => ({
  id: `r-${i}`,
  kind: i === 0 ? "user" : "assistant",
  text: `Row ${i}`,
  version: 1,
  at: i + 1,
}));

function makeEngine(initialFollowing = true) {
  let following = initialFollowing;
  let visibleRowId: string | null = "r-19";
  const watchers = new Set<(byHand: boolean) => void>();
  const scrolledTo: { rowId: string; within: number; offset: number }[] = [];
  return {
    get following() {
      return following;
    },
    setFollowing(next: boolean, byHand = false) {
      following = next;
      for (const fn of watchers) fn(byHand);
    },
    setVisible(rowId: string | null, byHand = false) {
      visibleRowId = rowId;
      for (const fn of watchers) fn(byHand);
    },
    place: () => (following ? null : { rowId: "r-10", offset: 0 }),
    placeUnder: () => ({ rowId: "r-10", offset: 0 }),
    showsPoint: (rowId: string) => rowId === visibleRowId,
    watch: (cb: (byHand: boolean) => void) => {
      watchers.add(cb);
      return () => watchers.delete(cb);
    },
    scrollToRow: (rowId: string, within = 0, offset = 0) => {
      scrolledTo.push({ rowId, within, offset });
      following = false;
      visibleRowId = rowId;
      for (const fn of watchers) fn(false);
      return true;
    },
    scrolledTo,
  };
}

function makeLayout() {
  const totalHeight = ROWS.length * 200;
  return {
    geometry: {
      count: ROWS.length,
      topAt: (index: number) => index * 200,
      heightAt: () => 200,
      totalHeight,
    },
    totalHeight,
  };
}

test("Escape to jump back calls preventDefault so subagent view / floating chat does not close, and ignores IME composing Escape", async () => {
  dom.window.localStorage.setItem(EXPERIMENTS_STORAGE_KEY, JSON.stringify({ [jumpUpButton.id]: "on" }));
  expect(jumpUpButton.arms.on).toBeDefined();
  const sessionId = "chat-esc-1";
  keepIdle(dom.window.localStorage, sessionId, {
    mark: { place: { rowId: "r-0", offset: 0 }, at: 1, why: "idle" },
  });

  const engine = makeEngine(true);
  const layout = makeLayout();
  let toLatestCalls = 0;
  let subagentClosed = 0;
  let api!: ReturnType<typeof useListJumpUp>;

  function Harness() {
    const scroller = useRef<HTMLDivElement | null>(null);
    useEscapeClosesSubagent(true, () => {
      subagentClosed += 1;
    });
    api = useListJumpUp(engine, scroller, {
      rows: ROWS,
      layout: layout as never,
      viewHeight: 600,
      sessionId,
      jumpButton: true,
      promptAuthor: undefined,
      sinceKey: undefined,
      sinceRow: undefined,
      latestShown: false,
      sends: 0,
      toLatest: () => {
        toLatestCalls += 1;
        engine.setFollowing(true, false);
      },
      left: () => {},
    });
    return <div ref={scroller} />;
  }

  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);
  await act(async () => {
    root!.render(<Harness />);
  });
  expect(api.upShown).toBe(true);

  // Jump up -> holds way back to latest.
  await act(async () => {
    api.pressUp();
  });
  expect(api.jumpBackHeld).toBe(true);

  // IME composing Escape must be ignored.
  const composingEsc = new dom.window.KeyboardEvent("keydown", {
    key: "Escape",
    bubbles: true,
    cancelable: true,
    isComposing: true,
  });
  await act(async () => {
    document.dispatchEvent(composingEsc);
    await Promise.resolve();
  });
  expect(composingEsc.defaultPrevented).toBe(false);
  expect(toLatestCalls).toBe(0);
  expect(api.jumpBackHeld).toBe(true);
  expect(subagentClosed).toBe(0);

  // Real Escape jumps back, prevents default, and does NOT close the open subagent view.
  const esc = new dom.window.KeyboardEvent("keydown", {
    key: "Escape",
    bubbles: true,
    cancelable: true,
  });
  await act(async () => {
    document.dispatchEvent(esc);
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(esc.defaultPrevented).toBe(true);
  expect(toLatestCalls).toBe(1);
  expect(api.jumpBackHeld).toBe(false);
  expect(subagentClosed).toBe(0);
});

test("async toLatest (canLoadNewer) keeps returning flag until following lands so the pinned idle mark is preserved", async () => {
  dom.window.localStorage.setItem(EXPERIMENTS_STORAGE_KEY, JSON.stringify({ [jumpUpButton.id]: "on" }));
  const sessionId = "chat-async-1";
  keepIdle(dom.window.localStorage, sessionId, {
    mark: { place: { rowId: "r-0", offset: 0 }, at: 1, why: "idle" },
  });

  const engine = makeEngine(true);
  const layout = makeLayout();
  let finishAsyncReturn: (() => void) | null = null;
  let api!: ReturnType<typeof useListJumpUp>;

  function Harness() {
    const scroller = useRef<HTMLDivElement | null>(null);
    api = useListJumpUp(engine, scroller, {
      rows: ROWS,
      layout: layout as never,
      viewHeight: 600,
      sessionId,
      jumpButton: true,
      promptAuthor: undefined,
      sinceKey: undefined,
      sinceRow: undefined,
      latestShown: false,
      sends: 0,
      toLatest: () => {
        // Simulate windowed history (`canLoadNewer`): following does not turn true synchronously.
        finishAsyncReturn = () => {
          engine.setVisible("r-19", false);
          engine.setFollowing(true, false);
        };
      },
      left: () => {},
    });
    return <div ref={scroller} />;
  }

  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);
  await act(async () => {
    root!.render(<Harness />);
  });

  // Jump up to the pinned mark.
  await act(async () => {
    api.pressUp();
  });
  expect(api.jumpBackHeld).toBe(true);

  // Jump back -> triggers async toLatest; engine is still not following yet.
  await act(async () => {
    api.pressUp();
  });
  expect(finishAsyncReturn).not.toBeNull();
  expect(engine.following).toBe(false);

  // Intermediate non-following watcher pass while newer page is still fetching.
  await act(async () => {
    engine.setVisible("r-5", false);
  });

  // Async newest page arrives and engine pins to latest: pinned idle mark MUST survive!
  await act(async () => {
    finishAsyncReturn!();
  });
  expect(engine.following).toBe(true);
  expect(api.upShown).toBe(true);

  // Unmount flushes keepNow(); persisted idle mark must still be r-0.
  await act(async () => {
    root!.unmount();
    root = null;
  });
  expect(loadIdle(dom.window.localStorage, sessionId)?.mark?.place).toEqual({ rowId: "r-0", offset: 0 });
});
