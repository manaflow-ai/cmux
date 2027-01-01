// l10n-allow-file: test fixtures and harness labels, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, useSyncExternalStore } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { createGlassHost, type GlassHostWindow, type GlassSurfaceState } from "../src/glass-host/index";
import { GridViewport, VirtualGrid } from "../src/icon-picker/VirtualGrid";
import { layoutGrid, type GridLayout } from "../src/icon-picker/gridModel";
import { ModelPicker } from "../src/agent-session/acpmux/ModelPicker";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";
import { QuestionCard } from "../src/agent-session/acpmux/question/QuestionCard";
import type { AgentQuestion } from "../src/agent-session/acpmux/question/model";
import { CopyButton } from "../src/agent-session/acpmux/conversation/CopyButton";
import { ThreadActions } from "../src/pages/github/ReviewBox";
import type { GitHubStore } from "../src/pages/github/store";
import { createStrings } from "../src/pages/shared/i18n";
import githubStringsTable from "../src/pages/github/generated/strings.json";

const virtualConsole = new VirtualConsole();
virtualConsole.on("jsdomError", () => {});
const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
  virtualConsole,
});

const scope = globalThis as unknown as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "HTMLElement",
  "HTMLDivElement",
  "HTMLTextAreaElement",
  "HTMLButtonElement",
  "SVGElement",
  "Element",
  "Node",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "matchMedia",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

let nextRafId = 1;
const rafQueue = new Map<number, FrameRequestCallback>();
let rafScheduleCount = 0;

function runNextRafFrame() {
  const pending = Array.from(rafQueue.entries());
  rafQueue.clear();
  for (const [, cb] of pending) cb(Date.now());
}

class TrackingResizeObserver {
  static instances: TrackingResizeObserver[] = [];
  readonly callback: ResizeObserverCallback;
  readonly observed = new Set<Element>();
  constructor(callback: ResizeObserverCallback) {
    this.callback = callback;
    TrackingResizeObserver.instances.push(this);
  }
  observe(target: Element) {
    this.observed.add(target);
  }
  unobserve(target: Element) {
    this.observed.delete(target);
  }
  disconnect() {
    this.observed.clear();
  }
  static fire(target: Element) {
    for (const inst of TrackingResizeObserver.instances) {
      if (inst.observed.has(target)) {
        inst.callback([{ target } as ResizeObserverEntry], inst as unknown as ResizeObserver);
      }
    }
  }
}

const requestAnimationFrameMock = (cb: FrameRequestCallback) => {
  rafScheduleCount += 1;
  const id = nextRafId++;
  rafQueue.set(id, cb);
  return id;
};
const cancelAnimationFrameMock = (id: number) => {
  rafQueue.delete(id);
};
const matchMediaMock = (query: string) =>
  ({
    matches: false,
    media: query,
    onchange: null,
    addEventListener: () => {},
    removeEventListener: () => {},
    addListener: () => {},
    removeListener: () => {},
    dispatchEvent: () => false,
  }) as unknown as MediaQueryList;

Object.defineProperty(dom.window, "requestAnimationFrame", {
  configurable: true,
  writable: true,
  value: requestAnimationFrameMock,
});
Object.defineProperty(dom.window, "cancelAnimationFrame", {
  configurable: true,
  writable: true,
  value: cancelAnimationFrameMock,
});
Object.defineProperty(dom.window, "ResizeObserver", {
  configurable: true,
  writable: true,
  value: TrackingResizeObserver,
});
Object.defineProperty(dom.window, "matchMedia", {
  configurable: true,
  writable: true,
  value: matchMediaMock,
});

for (const [key, value] of [
  ["window", dom.window],
  ["document", dom.window.document],
  ["HTMLElement", dom.window.HTMLElement],
  ["HTMLDivElement", dom.window.HTMLDivElement],
  ["HTMLTextAreaElement", dom.window.HTMLTextAreaElement],
  ["HTMLButtonElement", dom.window.HTMLButtonElement],
  ["SVGElement", dom.window.SVGElement],
  ["Element", dom.window.Element],
  ["Node", dom.window.Node],
  ["Event", dom.window.Event],
  ["MouseEvent", dom.window.MouseEvent],
  ["KeyboardEvent", dom.window.KeyboardEvent],
  ["CustomEvent", dom.window.CustomEvent],
  ["MutationObserver", dom.window.MutationObserver],
  ["ResizeObserver", TrackingResizeObserver],
  ["getComputedStyle", dom.window.getComputedStyle.bind(dom.window)],
  ["matchMedia", matchMediaMock],
  ["requestAnimationFrame", requestAnimationFrameMock],
  ["cancelAnimationFrame", cancelAnimationFrameMock],
  ["navigator", dom.window.navigator],
  ["IS_REACT_ACT_ENVIRONMENT", true],
] as const) {
  Object.defineProperty(scope, key, { configurable: true, writable: true, value });
}

function setPageHidden(hidden: boolean) {
  const doc = dom.window.document;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  doc.dispatchEvent(new dom.window.Event("visibilitychange"));
}

let activeRoot: Root | null = null;

afterEach(async () => {
  if (activeRoot) {
    const r = activeRoot;
    activeRoot = null;
    await act(async () => {
      r.unmount();
    });
  }
  await settleReact();
  dom.window.document.getElementById("root")!.innerHTML = "";
  rafQueue.clear();
  rafScheduleCount = 0;
  TrackingResizeObserver.instances = [];
  setPageHidden(false);
});

afterAll(() => {
  for (const [key, had, val] of saved) {
    if (had) Object.defineProperty(scope, key, { configurable: true, writable: true, value: val });
    else delete scope[key];
  }
  dom.window.close();
});

describe("Wave 90: zero-shift pre-paint resets, deferred glass deadline, VirtualGrid flushSync reveal, and hidden-tab guards", () => {
  test("glass-host defers 50ms fallback deadline while hidden and starts it on visible report", async () => {
    const view = dom.window as unknown as GlassHostWindow;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    let nextTimerId = 1;
    const timers = new Map<number, () => void>();
    const fireTimers = () => {
      const pending = Array.from(timers.values());
      timers.clear();
      for (const cb of pending) cb();
    };
    globalThis.setTimeout = ((cb: TimerHandler) => {
      const id = nextTimerId++;
      if (typeof cb === "function") timers.set(id, cb as () => void);
      return id as unknown as ReturnType<typeof setTimeout>;
    }) as unknown as typeof setTimeout;
    globalThis.clearTimeout = ((id: ReturnType<typeof setTimeout> | undefined) => {
      if (id !== undefined) timers.delete(id as unknown as number);
    }) as unknown as typeof clearTimeout;

    const reports: GlassSurfaceState[][] = [];
    const glassHost = createGlassHost({
      view,
      deadlineMs: 50,
      transport: (surfaces) => {
        reports.push(surfaces);
        return Promise.resolve();
      },
    });
    const el = dom.window.document.createElement("div");
    dom.window.document.body.append(el);
    let rectReads = 0;
    el.getBoundingClientRect = () => {
      rectReads += 1;
      return { left: 10, top: 20, right: 110, bottom: 80, width: 100, height: 60, x: 10, y: 20, toJSON: () => ({}) };
    };

    try {
      setPageHidden(true);
      const surface = glassHost.attach(el, { level: "popover" });
      await Promise.resolve();
      await Promise.resolve();
      // No fallback deadline timer should be armed while hidden, and zero layout reads.
      expect(timers.size).toBe(0);
      expect(rectReads).toBe(0);
      expect(surface.phase).toBe("pending");
      expect(reports.length).toBe(0);

      // Return visible -> schedules rAF, arms deadline and reports to transport, settles to drawn.
      setPageHidden(false);
      runNextRafFrame();
      await Promise.resolve();
      await Promise.resolve();
      expect(rectReads).toBeGreaterThan(0);
      expect(reports.length).toBe(1);
      expect(surface.phase).toBe("drawn");
      expect(timers.size).toBe(0);
    } finally {
      glassHost.destroy();
      el.remove();
    }

    // Also verify that if transport hangs after becoming visible, the deadline is armed and falls back.
    const hangingHost = createGlassHost({
      view,
      deadlineMs: 50,
      transport: () => new Promise<void>(() => {}),
    });
    const el2 = dom.window.document.createElement("div");
    dom.window.document.body.append(el2);
    el2.getBoundingClientRect = () => ({
      left: 0,
      top: 0,
      right: 50,
      bottom: 50,
      width: 50,
      height: 50,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    try {
      setPageHidden(true);
      const s2 = hangingHost.attach(el2, { level: "popover" });
      await Promise.resolve();
      expect(timers.size).toBe(0);
      expect(s2.phase).toBe("pending");

      setPageHidden(false);
      runNextRafFrame();
      expect(timers.size).toBe(1);
      fireTimers();
      expect(s2.phase).toBe("fallback");
    } finally {
      hangingHost.destroy();
      el2.remove();
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
    }
  });

  test("VirtualGrid flushes new .icon-grid-body height before replaying deferred reveal on visible return", () => {
    const items = Array.from({ length: 40 }, (_, i) => i);
    const makeLayout = (cols: number) =>
      layoutGrid([{ id: "all", title: "All", items }], cols, { cell: 32, header: 24 });

    let currentLayout: GridLayout<number> = makeLayout(4);
    const storeListeners = new Set<() => void>();
    const subscribeStore = (cb: () => void) => {
      storeListeners.add(cb);
      return () => storeListeners.delete(cb);
    };
    const setCols = (cols: number) => {
      currentLayout = makeLayout(cols);
      for (const l of storeListeners) l();
    };

    const viewport = new GridViewport(32);
    viewport.onWidth = (width) => setCols(width <= 120 ? 2 : 4);
    viewport.getLayout = () => currentLayout;

    function Host() {
      const layout = useSyncExternalStore(subscribeStore, () => currentLayout);
      return (
        <VirtualGrid
          layout={layout}
          viewport={viewport}
          containerRef={viewport.attach}
          active={35}
          id="grid"
          label="Icons"
          renderCell={(item) => <span>{item}</span>}
          onPick={() => {}}
          onHover={() => {}}
          empty={null}
        />
      );
    }

    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(<Host />);
    });

    const scroller = mount.querySelector<HTMLElement>(".icon-grid-scroll")!;
    let width = 200;
    let scrollTopValue = 0;
    Object.defineProperty(scroller, "clientWidth", { configurable: true, get: () => width });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => 100 });
    // Simulate real browser clamping scrollTop to the committed DOM height of .icon-grid-body!
    Object.defineProperty(scroller, "scrollTop", {
      configurable: true,
      get: () => scrollTopValue,
      set: (next: number) => {
        const body = scroller.querySelector<HTMLElement>(".icon-grid-body");
        const bodyHeight = body ? Number.parseFloat(body.style.height) || 0 : 0;
        const maxScroll = Math.max(0, bodyHeight - 100);
        scrollTopValue = Math.max(0, Math.min(next, maxScroll));
      },
    });

    const fourColMaxScroll = makeLayout(4).height - 100;

    // Hide page, narrow container so 4 cols -> 2 cols (much taller), trigger ResizeObserver, reveal item 35.
    setPageHidden(true);
    width = 100;
    TrackingResizeObserver.fire(scroller);
    viewport.reveal(() => currentLayout, 35);
    expect(scroller.scrollTop).toBe(0);

    // Become visible: flushSync(measure) must commit the taller 2-col .icon-grid-body BEFORE reveal writes scrollTop!
    setPageHidden(false);
    const body = scroller.querySelector<HTMLElement>(".icon-grid-body")!;
    expect(Number.parseFloat(body.style.height)).toBe(makeLayout(2).height);
    expect(scroller.scrollTop).toBeGreaterThan(fourColMaxScroll);
  });

  test("ModelPicker defers close focus-restore double-rAF while hidden and cancels mid-flight frames on hide", () => {
    const models = Array.from({ length: 12 }, (_, i) => ({
      id: `claude-m-${i}`,
      name: `Model ${i}`,
      efforts: ["low", "medium", "high"],
    }));
    const props: ModelPickerProps = {
      catalog: [
        { id: "claude", name: "Claude Code", pickable: true, models },
        { id: "gemini", name: "Gemini CLI", pickable: true, models: [{ id: "g-1", name: "G1", efforts: [] }] },
      ],
      harness: "claude",
      model: "claude-m-0",
      label: "Model 0",
      efforts: [],
      recents: [],
      onLand: () => undefined,
      onEffort: () => undefined,
      onHarness: () => undefined,
      onCombo: () => undefined,
      onSetUpPick: () => undefined,
    };

    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(<ModelPicker {...props} />);
    });

    const trigger = mount.querySelector<HTMLButtonElement>("button")!;
    let focusCalls = 0;
    const origFocus = trigger.focus.bind(trigger);
    trigger.focus = (options?: FocusOptions) => {
      focusCalls += 1;
      origFocus(options);
    };

    // Open picker
    act(() => {
      trigger.click();
    });
    expect(trigger.getAttribute("aria-expanded")).toBe("true");

    // Hide page, then close via trigger toggle -> must NOT schedule rAF while hidden
    setPageHidden(true);
    rafQueue.clear();
    rafScheduleCount = 0;
    focusCalls = 0;
    act(() => {
      trigger.click();
    });
    expect(trigger.getAttribute("aria-expanded")).toBe("false");
    expect(rafScheduleCount).toBe(0);
    expect(focusCalls).toBe(0);

    // Return visible -> schedules first frame; hide mid-flight -> cancels second frame
    setPageHidden(false);
    expect(rafScheduleCount).toBe(1);
    runNextRafFrame();
    expect(rafScheduleCount).toBe(2);
    expect(focusCalls).toBe(0);

    setPageHidden(true);
    expect(rafQueue.size).toBe(0);

    // Return visible again -> runs both frames and restores focus once
    setPageHidden(false);
    runNextRafFrame();
    runNextRafFrame();
    expect(focusCalls).toBe(1);
  });

  test("QuestionCard OtherRow defers textarea scrollHeight autosize while hidden and resizes on visible return", () => {
    const question: AgentQuestion = {
      id: "q-other",
      source: { harness: "claude", session: "sess_1" },
      items: [
        {
          id: "q0",
          header: "Choice",
          prompt: "Pick one",
          multiSelect: false,
          allowsOther: true,
          options: [
            { id: "a", label: "Alpha", detail: "First" },
            { id: "b", label: "Beta", detail: "Second" },
          ],
        },
      ],
      state: { kind: "pending" },
    };

    // Force fallback autosize path (macOS 14 WebKit without CSS field-sizing: content)
    const origCss = (dom.window as unknown as { CSS?: unknown }).CSS;
    Object.defineProperty(dom.window, "CSS", { configurable: true, writable: true, value: undefined });

    let scrollHeightReads = 0;
    const origScrollDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLTextAreaElement.prototype, "scrollHeight");
    Object.defineProperty(dom.window.HTMLTextAreaElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        scrollHeightReads += 1;
        return 84;
      },
    });

    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    try {
      act(() => {
        activeRoot!.render(<QuestionCard question={question} onReply={() => undefined} />);
      });

      const otherButton = mount.querySelector<HTMLButtonElement>(".acpmux-question-other-choice")!;
      expect(otherButton).not.toBeNull();

      // Hide page BEFORE opening the "Other" textarea -> zero scrollHeight reads while hidden!
      setPageHidden(true);
      scrollHeightReads = 0;
      act(() => {
        otherButton.click();
      });
      const textarea = mount.querySelector<HTMLTextAreaElement>(".acpmux-question-other textarea")!;
      expect(textarea).not.toBeNull();
      expect(scrollHeightReads).toBe(0);
      expect(textarea.style.height).toBe("");

      // Return visible -> autosizes once (mock laid-out width for JSDOM)
      Object.defineProperty(textarea, "clientWidth", { configurable: true, value: 240 });
      setPageHidden(false);
      expect(scrollHeightReads).toBe(1);
      expect(textarea.style.height).toBe("84px");
    } finally {
      if (origScrollDesc)
        Object.defineProperty(dom.window.HTMLTextAreaElement.prototype, "scrollHeight", origScrollDesc);
      else delete (dom.window.HTMLTextAreaElement.prototype as { scrollHeight?: number }).scrollHeight;
      Object.defineProperty(dom.window, "CSS", { configurable: true, writable: true, value: origCss });
    }
  });

  test("CopyButton resets data-copied synchronously during render when text changes", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(<CopyButton text="first" label="Copy" copy={async () => true} />);
    });

    const btn = mount.querySelector<HTMLButtonElement>("button")!;
    await act(async () => {
      btn.click();
      await Promise.resolve();
    });
    expect(btn.getAttribute("data-copied")).toBe("true");

    // Synchronously switching text must clear data-copied in the SAME render commit (pre-paint)
    flushSync(() => {
      activeRoot!.render(<CopyButton text="second" label="Copy" copy={async () => true} />);
    });
    expect(btn.getAttribute("data-copied")).toBeNull();
  });

  test("ReviewBox ThreadActions resets replying and draft body synchronously during render when thread changes", () => {
    const strings = createStrings(githubStringsTable, ["en"]);
    const snapshot = { target: { url: "https://github.com/manaflow-ai/cmux/pull/1" }, write: { phase: "idle" } };
    const store = {
      subscribe: () => () => {},
      getSnapshot: () => snapshot,
      replyThread: async () => true,
      resolveThread: async () => true,
    } as unknown as GitHubStore;

    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);
    act(() => {
      activeRoot!.render(
        <ThreadActions thread="thread-1" resolved={false} store={store} strings={strings} initialReplying={false} />,
      );
    });

    // Click Reply button to open textarea
    const replyBtn = mount.querySelector<HTMLButtonElement>("button")!;
    act(() => {
      replyBtn.click();
    });
    expect(mount.querySelector("textarea")).not.toBeNull();

    // Switching thread with flushSync must close the reply box in the SAME commit (no post-paint flash!)
    flushSync(() => {
      activeRoot!.render(
        <ThreadActions thread="thread-2" resolved={false} store={store} strings={strings} initialReplying={false} />,
      );
    });
    expect(mount.querySelector("textarea")).toBeNull();
  });
});
