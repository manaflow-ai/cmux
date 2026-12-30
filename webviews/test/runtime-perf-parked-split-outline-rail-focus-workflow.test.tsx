import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, createElement, type ReactElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { focusedArea, routesToComposer, useComposerKeyboard } from "../src/agent-session/acpmux/composerFocus";
import { drawnThought, mergeThoughts, withoutQuietThoughts } from "../src/agent-session/acpmux/conversation/thoughts";
import {
  answeredAsks,
  claimAnswer,
  claimedReply,
  dismissAsk,
  dismissedAsks,
  resetAnswerClaims,
  setAnswerState,
  withAnswered,
} from "../src/agent-session/acpmux/conversation/waitingAskStore";
import {
  appendThought,
  inputDiffs,
  readClaims,
  shellCommand,
  textFromContent,
  toolDiffs,
} from "../src/agent-session/acpmux/direct/toolItems";
import { startRailDrag } from "../src/agent-session/acpmux/railReorder";
import {
  firstLine,
  looksLikeCommand,
  outputMarkdown,
  sharedModel,
  splitAgents,
} from "../src/agent-session/acpmux/summary/workflowView";
import { toolMentionsIn, toolWords } from "../src/agent-session/acpmux/toolMentions";
import { OutlineRail } from "../src/pages/markdown/OutlineRail";
import type { Outline } from "../src/pages/markdown/outline";
import { captureKeys, withLinked } from "../src/pages/settings/appearanceUndo";
import { SplitEdge } from "../src/ui/SplitEdge";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";

const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const scope = globalThis as Record<string, unknown>;
const saved: Array<[string, boolean, unknown]> = [];
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  HTMLDivElement: dom.window.HTMLDivElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MouseEvent: dom.window.MouseEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  PointerEvent: (dom.window as unknown as Record<string, unknown>).PointerEvent ?? dom.window.MouseEvent,
  MutationObserver: dom.window.MutationObserver,
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const [key, value] of Object.entries(replacements)) {
  saved.push([key, key in scope, scope[key]]);
  scope[key] = value;
}

const cleanups: Array<() => void> = [];

afterEach(() => {
  while (cleanups.length > 0) cleanups.pop()?.();
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
  window.localStorage.clear();
  resetAnswerClaims();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMicrotasks(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

function mount(element: ReactElement): { container: HTMLDivElement; unmount: () => void } {
  const container = document.createElement("div");
  document.body.appendChild(container);
  let root: Root | undefined;
  act(() => {
    root = createRoot(container);
    root.render(element);
  });
  const unmount = () => {
    act(() => {
      root?.unmount();
    });
    container.remove();
  };
  cleanups.push(unmount);
  return { container, unmount };
}

function installRafStub() {
  const prevRaf = globalThis.requestAnimationFrame;
  const prevCaf = globalThis.cancelAnimationFrame;
  const prevWinRaf = window.requestAnimationFrame;
  const prevWinCaf = window.cancelAnimationFrame;

  let nextId = 1;
  const queued = new Map<number, FrameRequestCallback>();
  const cancelled: number[] = [];

  const raf = ((cb: FrameRequestCallback) => {
    const id = nextId++;
    queued.set(id, cb);
    return id;
  }) as typeof requestAnimationFrame;
  const caf = ((id: number) => {
    if (queued.delete(id)) cancelled.push(id);
  }) as typeof cancelAnimationFrame;

  globalThis.requestAnimationFrame = raf;
  globalThis.cancelAnimationFrame = caf;
  window.requestAnimationFrame = raf;
  window.cancelAnimationFrame = caf;

  cleanups.push(() => {
    globalThis.requestAnimationFrame = prevRaf;
    globalThis.cancelAnimationFrame = prevCaf;
    window.requestAnimationFrame = prevWinRaf;
    window.cancelAnimationFrame = prevWinCaf;
  });

  const runBatch = () => {
    const entries = [...queued.entries()];
    queued.clear();
    for (const [, cb] of entries) cb(performance.now());
  };

  return { queued, cancelled, runBatch };
}

describe("PR #2ax parked-tab rAF deferral across SplitEdge, OutlineRail, railReorder, and composerFocus", () => {
  test("SplitEdge cancels queued drag rAF on hide, suppresses parked moves, and catches up on reveal", async () => {
    const stub = installRafStub();
    const view = mount(
      createElement(SplitEdge, {
        side: "left",
        property: "--test-pane-w",
        storageKey: "test.splitEdge.parked",
        min: 180,
        max: 500,
      }),
    );

    const pane = view.container;
    pane.getBoundingClientRect = () => ({
      left: 100,
      right: 500,
      top: 0,
      bottom: 400,
      width: 400,
      height: 400,
      x: 100,
      y: 0,
      toJSON: () => ({}),
    });
    const edge = pane.querySelector(".ui-split-edge") as HTMLDivElement;

    act(() => {
      edge.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 250 }));
      edge.dispatchEvent(new MouseEvent("pointermove", { bubbles: true, buttons: 1, clientX: 220 }));
    });
    expect(stub.queued.size).toBe(1);
    expect(pane.style.getPropertyValue("--test-pane-w")).toBe("");

    // Park before rAF fires -> cancels rAF without applying style.
    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);
    expect(pane.style.getPropertyValue("--test-pane-w")).toBe("");

    // Additional moves while parked schedule 0 rAFs.
    act(() => {
      edge.dispatchEvent(new MouseEvent("pointermove", { bubbles: true, buttons: 1, clientX: 200 }));
    });
    expect(stub.queued.size).toBe(0);

    // Reveal queues catch-up rAF and writes latest dragged width (500 - 200 = 300px).
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runBatch();
    });
    expect(pane.style.getPropertyValue("--test-pane-w")).toBe("300px");

    act(() => {
      window.dispatchEvent(new MouseEvent("pointerup", { bubbles: true }));
    });
  });

  test("OutlineRail cancels scroll-edge rAF on hide and catches up on reveal", async () => {
    const stub = installRafStub();
    const outlineState = {
      headings: [
        { slug: "one", text: "One", level: 1, pos: 0 },
        { slug: "two", text: "Two", level: 2, pos: 10 },
      ],
      active: 0,
    };
    const outline = {
      getState: () => outlineState,
      subscribe: () => () => {},
      attach: () => () => {},
      go: () => {},
    } as unknown as Outline;
    const strings = { t: (key: string) => key } as never;
    const view = mount(createElement(OutlineRail, { outline, strings }));

    const list = view.container.querySelector(".md-outline-list") as HTMLOListElement;
    Object.defineProperty(list, "scrollHeight", { value: 300, configurable: true });
    Object.defineProperty(list, "clientHeight", { value: 100, configurable: true });
    list.scrollTop = 50;

    // Scroll while visible queues 1 rAF; park before it runs -> cancelled.
    act(() => {
      list.dispatchEvent(new Event("scroll"));
    });
    expect(stub.queued.size).toBe(1);
    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);
    expect(list.hasAttribute("data-more-above")).toBe(false);

    // Reveal catches up and marks scroll edges.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runBatch();
    });
    expect(list.hasAttribute("data-more-above")).toBe(true);
    expect(list.hasAttribute("data-more-below")).toBe(true);
  });

  test("railReorder cancels queued move/edge rAFs on hide and catches up on reveal", async () => {
    const stub = installRafStub();
    const rail = document.createElement("div");
    rail.getBoundingClientRect = () => ({
      left: 0,
      top: 0,
      right: 200,
      bottom: 40,
      width: 200,
      height: 40,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    const tabA = document.createElement("button");
    tabA.dataset.tabKey = "a";
    tabA.setAttribute("data-movable", "");
    tabA.getBoundingClientRect = () => ({
      left: 0,
      top: 0,
      right: 80,
      bottom: 40,
      width: 80,
      height: 40,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    const tabB = document.createElement("button");
    tabB.dataset.tabKey = "b";
    tabB.setAttribute("data-movable", "");
    tabB.getBoundingClientRect = () => ({
      left: 84,
      top: 0,
      right: 164,
      bottom: 40,
      width: 80,
      height: 40,
      x: 84,
      y: 0,
      toJSON: () => ({}),
    });
    rail.append(tabA, tabB);
    document.body.appendChild(rail);
    cleanups.push(() => rail.remove());

    const dropped: Array<[string, number]> = [];
    startRailDrag(
      { button: 0, ctrlKey: false, pointerId: 7, clientX: 40, clientY: 20, currentTarget: tabA } as never,
      "x",
      (key, to) => dropped.push([key, to]),
    );

    const moveEvt = Object.assign(new MouseEvent("pointermove", { bubbles: true, clientX: 130, clientY: 20 }), {
      pointerId: 7,
    });
    window.dispatchEvent(moveEvt);
    expect(stub.queued.size).toBe(2);

    // Park mid-drag cancels both queued rAFs.
    document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
    await flushMicrotasks();
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(2);

    // Reveal catches up and applies transform; pointerup drops cleanly.
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
    await flushMicrotasks();
    expect(stub.queued.size).toBe(2);
    stub.runBatch();
    expect(tabA.style.transform).not.toBe("");

    const upEvt = Object.assign(new MouseEvent("pointerup", { bubbles: true, clientX: 130, clientY: 20 }), {
      pointerId: 7,
    });
    window.dispatchEvent(upEvt);
    expect(dropped).toEqual([["a", 1]]);
  });

  test("useComposerKeyboard defers initial mount rAF while parked and catches up on reveal", async () => {
    const stub = installRafStub();
    let focuses = 0;

    function Harness() {
      useComposerKeyboard(() => {
        focuses++;
        return true;
      });
      return createElement("div");
    }

    document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
    mount(createElement(Harness));
    expect(stub.queued.size).toBe(0);
    expect(focuses).toBe(0);

    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runBatch();
    });
    expect(focuses).toBe(1);

    expect(
      routesToComposer(
        { key: "Enter", metaKey: false, ctrlKey: false, altKey: false, isComposing: false, defaultPrevented: false },
        document.body,
      ),
    ).toBe(false);
    expect(
      routesToComposer(
        { key: "a", metaKey: false, ctrlKey: false, altKey: false, isComposing: false, defaultPrevented: false },
        document.body,
      ),
    ).toBe(true);
    const btn = document.createElement("button");
    btn.id = "go";
    btn.className = "primary extra";
    expect(focusedArea(btn)).toBe("button#go.primary");
  });
});

describe("PR #2ax hoisted regexes and single-pass hot-path helpers", () => {
  test("workflowView looksLikeCommand, firstLine, splitAgents, sharedModel, and outputMarkdown", () => {
    expect(looksLikeCommand("echo ok; git status")).toBe(true);
    expect(looksLikeCommand("Finished phase one; moving to summary")).toBe(false);
    expect(looksLikeCommand("FOO=1 bar")).toBe(true);
    expect(firstLine("\n\n## **Review** `pass`\nsecond line")).toBe("Review pass");

    const agents = [
      { id: "a1", name: "A", state: "running", model: "opus", effort: "high" },
      { id: "a2", name: "B", state: "completed", model: "opus", effort: "medium", startedAt: 10, elapsedMs: 5 },
      { id: "a3", name: "C", state: "failed", model: "sonnet", effort: "high", startedAt: 20, elapsedMs: 10 },
    ] as never;
    const split = splitAgents(agents);
    expect(split.running.map((a) => a.id)).toEqual(["a1"]);
    expect(split.finished.map((a) => a.id)).toEqual(["a3", "a2"]);
    expect(sharedModel(agents)).toEqual({ model: "opus", effort: "high" });
    expect(outputMarkdown({ result: JSON.stringify({ count: 3, ok: true }) } as never)).toBe(
      "- **count**: 3\n- **ok**: true",
    );
    expect(outputMarkdown({ result: JSON.stringify(["- alpha\nbeta", "gamma"]) } as never)).toBe(
      "- alpha beta\n- gamma",
    );
  });

  test("toolMentions toolWords and toolMentionsIn skip code fences and inline code", () => {
    expect(toolWords("Ask @computer-use and @browser-use.")).toEqual([
      { start: 4, end: 17, href: "cmux-tool:computer-use" },
      { start: 22, end: 34, href: "cmux-tool:browser-use" },
    ]);
    const msg = "```\n@computer-use\n```\nUse `@browser-use` or **@browser-use** please";
    expect(toolMentionsIn(msg)).toEqual(["browser-use"]);
  });

  test("direct/toolItems toolDiffs, inputDiffs, shellCommand, readClaims, textFromContent, and appendThought", () => {
    expect(shellCommand({ command: ["zsh", "-lc", "bun test"] })).toBe("bun test");
    expect(shellCommand({ command: ["echo", "it's ok"] })).toBe("echo 'it'\\''s ok'");
    expect(
      readClaims([
        null,
        { text: "ok", kind: "tests", verdict: "backed", toolCallId: "t1" },
        { text: "bad", kind: "unknown", verdict: "backed" },
      ]),
    ).toEqual([{ text: "ok", kind: "tests", verdict: "backed", toolCallId: "t1" }]);
    expect(
      textFromContent([
        { type: "text", text: "hi " },
        { type: "content", content: { type: "text", text: "there" } },
      ]),
    ).toBe("hi there");
    const diffs = toolDiffs(
      [{ type: "diff", path: "/a.ts", oldText: "x", newText: "y", fragment: true }],
      [{ path: "/a.ts", line: 12 }],
    );
    expect(diffs).toEqual([{ path: "/a.ts", oldText: "x", newText: "y", line: 12, fragment: true }]);
    expect(inputDiffs({ file_path: "/b.ts", edits: [{ old_string: "a", new_string: "b" }] })?.length).toBe(1);
    const t1 = appendThought([], "one", 10);
    const t2 = appendThought(t1, " two", 20);
    expect(t2).toEqual([{ kind: "thought", text: "one two", startedAt: 10, endedAt: 20 }]);
  });

  test("waitingAskStore incremental answeredAsks, withAnswered, dismissAsk, and claimAnswer", () => {
    const d1 = dismissAsk("sess-1", "1\u0000Q1?");
    expect(d1.has("1\u0000Q1?")).toBe(true);
    expect(dismissedAsks("sess-1").has("1\u0000Q1?")).toBe(true);

    setAnswerState("k1", { sending: "Yes" });
    expect(answeredAsks().has("k1")).toBe(true);
    const snap = answeredAsks();
    // Settling from sending -> sent keeps membership and snapshot reference.
    setAnswerState("k1", { sent: "Yes" });
    expect(answeredAsks()).toBe(snap);
    setAnswerState("k1", { failed: true });
    expect(answeredAsks().has("k1")).toBe(false);

    const union = withAnswered(new Set(["a"]), new Set(["b"]));
    expect([...union].sort()).toEqual(["a", "b"]);

    claimAnswer("100\u0000Proceed now?", "Yes", 100);
    expect(claimedReply("> Proceed now?\n\nYes")).toBe("Yes");
  });

  test("thoughts mergeThoughts, withoutQuietThoughts, and drawnThought + appearanceUndo helpers", () => {
    const merged = mergeThoughts([
      { kind: "thought", text: "First thought", startedAt: 100, endedAt: 500 },
      { kind: "thought", text: "Second thought", startedAt: 700, endedAt: 1000 },
    ]);
    expect(merged.length).toBe(1);
    expect(merged[0]!.text).toBe("First thought\n\nSecond thought");
    expect(merged[0]!.endedAt).toBe(800);
    expect(drawnThought("**Plan**\nCheck tests")).toBe("Plan\nCheck tests");

    const quietRow = {
      id: "r1",
      kind: "activity",
      version: 1,
      at: 1,
      items: [{ kind: "thought", text: "hi", startedAt: 0, endedAt: 10 }],
    } as never;
    expect(withoutQuietThoughts([quietRow])).toEqual([]);

    expect(withLinked(["appearance.backgroundOpacity", "appearance.backgroundBlur"])).toEqual([
      "appearance.backgroundOpacity",
      "appearance.backgroundBlur",
    ]);
    const state = {
      rows: new Map([["k1", { value: 42, customized: true }]]),
    } as never;
    expect(captureKeys(state, ["k1", "missing"])).toEqual([
      { kind: "setting", key: "k1", value: 42, customized: true },
    ]);
  });
});
