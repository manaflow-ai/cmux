// l10n-allow-file: regression test fixtures for Wave 43 hidden-tab scroll and resize guards.
import { afterEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { SubagentTranscript } from "../src/agent-session/acpmux/backgroundTasks/SubagentTranscript";
import { useComposerLift } from "../src/agent-session/acpmux/newtab/useComposerLift";
import { useKeepInView } from "../src/pages/home-channels/useKeepInView";
import { settleReact } from "./support/domTeardown";

const pane = globalThis as { __cmuxPaneStrings?: Record<string, Record<string, string>> };
pane.__cmuxPaneStrings ??= (await import("../src/agent-session/acpmux/generated/strings.json")).default;

type ResizeCallback = (entries: ResizeObserverEntry[], observer: ResizeObserver) => void;

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

function setupDom(initialHidden: boolean) {
  dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  let hidden = initialHidden;
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });

  const resizeCallbacks: ResizeCallback[] = [];
  class LocalResizeObserver {
    #cb: ResizeCallback;
    constructor(cb: ResizeCallback) {
      this.#cb = cb;
      resizeCallbacks.push(cb);
    }
    observe() {}
    unobserve() {}
    disconnect() {
      const idx = resizeCallbacks.indexOf(this.#cb);
      if (idx >= 0) resizeCallbacks.splice(idx, 1);
    }
  }

  let rafCount = 0;
  let nextRafId = 1;
  const rafs = new Map<number, FrameRequestCallback>();
  const requestAnimationFrame = (cb: FrameRequestCallback) => {
    rafCount += 1;
    const id = nextRafId++;
    rafs.set(id, cb);
    return id;
  };
  const cancelAnimationFrame = (id: number) => {
    rafs.delete(id);
  };

  let visibilityAdds = 0;
  let activeVisibility = 0;
  const origAdd = dom.window.document.addEventListener.bind(dom.window.document);
  const origRemove = dom.window.document.removeEventListener.bind(dom.window.document);
  dom.window.document.addEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    options?: boolean | AddEventListenerOptions,
  ) => {
    if (type === "visibilitychange") {
      visibilityAdds += 1;
      activeVisibility += 1;
    }
    return origAdd(type, listener, options);
  }) as typeof dom.window.document.addEventListener;
  dom.window.document.removeEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    options?: boolean | EventListenerOptions,
  ) => {
    if (type === "visibilitychange") activeVisibility = Math.max(0, activeVisibility - 1);
    return origRemove(type, listener, options);
  }) as typeof dom.window.document.removeEventListener;

  const winRecord = dom.window as unknown as Record<string, unknown>;
  winRecord.ResizeObserver = LocalResizeObserver;
  winRecord.requestAnimationFrame = requestAnimationFrame;
  winRecord.cancelAnimationFrame = cancelAnimationFrame;
  winRecord.CSS = { escape: (v: string) => v };

  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "Event",
    "CSS",
    "ResizeObserver",
    "IntersectionObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "getComputedStyle",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  for (const key of keys) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    CSS: { escape: (v: string) => v },
    ResizeObserver: LocalResizeObserver,
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    requestAnimationFrame,
    cancelAnimationFrame,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  const container = dom.window.document.getElementById("root")!;
  root = createRoot(container);

  const setHidden = (next: boolean) => {
    hidden = next;
    dom!.window.document.dispatchEvent(new dom!.window.Event("visibilitychange"));
  };
  const fireResize = () => {
    for (const cb of resizeCallbacks.slice()) cb([], {} as ResizeObserver);
  };
  return {
    container,
    root,
    doc: dom.window.document,
    win: dom.window,
    setHidden,
    fireResize,
    getRafCount: () => rafCount,
    getVisibilityCounts: () => ({ adds: visibilityAdds, active: activeVisibility }),
  };
}

afterEach(async () => {
  try {
    if (root) await act(async () => root!.unmount());
    root = undefined;
    await settleReact();
    dom?.window.close();
    dom = undefined;
  } finally {
    for (const [key, value] of saved) {
      if (value === undefined) delete scope[key];
      else scope[key] = value;
    }
    saved.clear();
  }
});

function makeRow(id: string, text: string): AcpmuxRow {
  return {
    id,
    version: 1,
    at: 1000,
    kind: "activity",
    items: [{ kind: "note", text }],
  };
}

describe("Wave 43: hidden-tab streaming scroll, composer lift, and keep-in-view guards", () => {
  test("SubagentTranscript defers initial placement and streaming scroll while hidden, ignores hidden scroll events, and catches up on visibility restore", async () => {
    const env = setupDom(true);

    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first")]} running />);
    });

    const scroller = env.container.querySelector<HTMLDivElement>(".acpmux-bg__transcript")!;
    expect(scroller).toBeTruthy();

    let scrollHeight = 600;
    let clientHeight = 200;
    Object.defineProperty(scroller, "scrollHeight", { configurable: true, get: () => scrollHeight });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => clientHeight });

    // Hidden initial mount must not lose placement or schedule rAF on hidden scroll events.
    expect(scroller.scrollTop).toBe(0);
    await act(async () => {
      scroller.dispatchEvent(new env.win.Event("scroll"));
    });
    expect(env.getRafCount()).toBe(0);

    // Additional rows streaming while hidden still skip scroll writes.
    scrollHeight = 900;
    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first"), makeRow("r2", "second")]} running />);
    });
    expect(scroller.scrollTop).toBe(0);

    // Becoming visible completes initial placement to the latest scrollHeight and disarms the one-shot listener.
    await act(async () => {
      env.setHidden(false);
    });
    expect(scroller.scrollTop).toBe(900);
    expect(env.getVisibilityCounts().active).toBe(0);

    // Hide again, stream another row, and verify catch-up on restore.
    await act(async () => {
      env.setHidden(true);
    });
    scrollHeight = 1250;
    await act(async () => {
      env.root.render(
        <SubagentTranscript
          rows={[makeRow("r1", "first"), makeRow("r2", "second"), makeRow("r3", "third")]}
          running={false}
        />,
      );
    });
    expect(scroller.scrollTop).toBe(900);

    await act(async () => {
      env.setHidden(false);
    });
    expect(scroller.scrollTop).toBe(1250);
    expect(env.getVisibilityCounts().active).toBe(0);
  });

  test("SubagentTranscript preserves a scrolled-up reader place when hidden with a scroll frame pending", async () => {
    const env = setupDom(false);

    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first")]} running />);
    });

    const scroller = env.container.querySelector<HTMLDivElement>(".acpmux-bg__transcript")!;
    let scrollHeight = 1000;
    const clientHeight = 200;
    Object.defineProperty(scroller, "scrollHeight", { configurable: true, get: () => scrollHeight });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => clientHeight });
    scroller.scrollTop = 800;

    // Reader scrolls up while visible (queues scroll rAF), then hides before that frame fires.
    scroller.scrollTop = 120;
    await act(async () => {
      scroller.dispatchEvent(new env.win.Event("scroll"));
    });
    expect(env.getRafCount()).toBe(1);

    await act(async () => {
      env.setHidden(true);
    });

    // A streaming row arrives while hidden (cancels pending rAF without clobbering the reader place).
    scrollHeight = 1400;
    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first"), makeRow("r2", "second")]} running />);
    });
    expect(scroller.scrollTop).toBe(120);

    // Returning to visible resolves the deferred scroll read first and keeps the reader at 120 (not 1400).
    await act(async () => {
      env.setHidden(false);
    });
    expect(scroller.scrollTop).toBe(120);
    expect(env.getVisibilityCounts().active).toBe(0);
  });

  test("SubagentTranscript keeps following live replies when hidden with a bottom-scroll frame pending", async () => {
    const env = setupDom(false);

    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first")]} running />);
    });

    const scroller = env.container.querySelector<HTMLDivElement>(".acpmux-bg__transcript")!;
    let scrollHeight = 1000;
    const clientHeight = 200;
    Object.defineProperty(scroller, "scrollHeight", { configurable: true, get: () => scrollHeight });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => clientHeight });

    // Initial visible stream pins to bottom (1000), browser clamps scrollTop to 800 and fires onScroll (queues rAF).
    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first"), makeRow("r2", "second")]} running />);
    });
    scroller.scrollTop = 800;
    await act(async () => {
      scroller.dispatchEvent(new env.win.Event("scroll"));
    });
    expect(env.getRafCount()).toBe(1);

    // Tab hides before the scroll rAF runs, and a new reply grows scrollHeight well past BOTTOM_SLACK.
    await act(async () => {
      env.setHidden(true);
    });
    scrollHeight = 1600;
    await act(async () => {
      env.root.render(
        <SubagentTranscript rows={[makeRow("r1", "first"), makeRow("r2", "second"), makeRow("r3", "third")]} running />,
      );
    });
    expect(scroller.scrollTop).toBe(800);

    // Returning to visible recognizes the reader was at the pre-hidden bottom and catches up to 1600.
    await act(async () => {
      env.setHidden(false);
    });
    expect(scroller.scrollTop).toBe(1600);
    expect(env.getVisibilityCounts().active).toBe(0);
  });

  test("SubagentTranscript keeps reader place when child output expands and reader scrolls before hiding", async () => {
    const env = setupDom(false);

    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first")]} running />);
    });

    const scroller = env.container.querySelector<HTMLDivElement>(".acpmux-bg__transcript")!;
    let scrollHeight = 1000;
    const clientHeight = 200;
    Object.defineProperty(scroller, "scrollHeight", { configurable: true, get: () => scrollHeight });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => clientHeight });
    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "first"), makeRow("r2", "second")]} running />);
    });

    // A child ToolLine expands output (scrollHeight grows 1000 -> 1600 without re-rendering SubagentTranscript),
    // reader scrolls to 900 (above the new bottom 1400), and hides before the scroll rAF fires.
    scrollHeight = 1600;
    scroller.scrollTop = 900;
    await act(async () => {
      scroller.dispatchEvent(new env.win.Event("scroll"));
    });
    await act(async () => {
      env.setHidden(true);
    });
    await act(async () => {
      env.root.render(
        <SubagentTranscript rows={[makeRow("r1", "first"), makeRow("r2", "second"), makeRow("r3", "third")]} running />,
      );
    });
    await act(async () => {
      env.setHidden(false);
    });
    expect(scroller.scrollTop).toBe(900);
    expect(env.getVisibilityCounts().active).toBe(0);
  });

  test("SubagentTranscript registers zero idle visibility listeners when mounted visible", async () => {
    const env = setupDom(false);
    await act(async () => {
      env.root.render(<SubagentTranscript rows={[makeRow("r1", "hello")]} running />);
    });
    expect(env.getVisibilityCounts()).toEqual({ adds: 0, active: 0 });
  });

  test("useComposerLift skips DOM layout reads while hidden and reconciles once visible", async () => {
    const env = setupDom(true);

    const screen = env.doc.createElement("div");
    const composer = env.doc.createElement("div");
    screen.appendChild(composer);
    env.doc.body.appendChild(screen);

    let rectReads = 0;
    let clientHeightReads = 0;
    Object.defineProperty(screen, "clientWidth", { configurable: true, get: () => 800 });
    Object.defineProperty(screen, "clientHeight", {
      configurable: true,
      get: () => {
        clientHeightReads += 1;
        return 600;
      },
    });
    composer.getBoundingClientRect = () => {
      rectReads += 1;
      return { top: 450, bottom: 590, left: 0, right: 600, width: 600, height: 140, x: 0, y: 450, toJSON: () => ({}) };
    };
    screen.getBoundingClientRect = () => ({
      top: 0,
      bottom: 600,
      left: 0,
      right: 800,
      width: 800,
      height: 600,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });

    function Harness() {
      useComposerLift(screen, composer, true);
      return null;
    }

    await act(async () => {
      env.root.render(<Harness />);
    });

    // Hidden mount + hidden ResizeObserver burst must perform zero layout reads.
    expect(rectReads).toBe(0);
    expect(clientHeightReads).toBe(0);
    env.fireResize();
    env.fireResize();
    expect(rectReads).toBe(0);
    expect(clientHeightReads).toBe(0);

    // Becoming visible runs the deferred layout reconciliation once and removes the one-shot listener.
    await act(async () => {
      env.setHidden(false);
    });
    expect(rectReads).toBeGreaterThan(0);
    expect(clientHeightReads).toBeGreaterThan(0);
    expect(env.getVisibilityCounts().active).toBe(0);

    screen.remove();
  });

  test("useKeepInView defers scrollIntoView while hidden and scrolls on visibility restore with zero idle listeners when visible", async () => {
    const env = setupDom(true);
    const scrolled: string[] = [];

    function List({ activeKey }: { activeKey: string | undefined }) {
      const ref = useRef<HTMLDivElement>(null);
      useKeepInView(ref, activeKey);
      return (
        <div ref={ref}>
          <div
            data-key="row-a"
            ref={(el) => {
              if (el) el.scrollIntoView = () => scrolled.push("row-a");
            }}
          />
          <div
            data-key="row-b"
            ref={(el) => {
              if (el) el.scrollIntoView = () => scrolled.push("row-b");
            }}
          />
        </div>
      );
    }

    await act(async () => {
      env.root.render(<List activeKey="row-a" />);
    });
    expect(scrolled).toEqual([]);

    // Switching key while still hidden keeps only the latest target pending.
    await act(async () => {
      env.root.render(<List activeKey="row-b" />);
    });
    expect(scrolled).toEqual([]);

    // Becoming visible scrolls the latest key into view once and cleans up the listener.
    await act(async () => {
      env.setHidden(false);
    });
    expect(scrolled).toEqual(["row-b"]);
    expect(env.getVisibilityCounts().active).toBe(0);

    // Visible key changes scroll immediately without registering any visibility listener.
    const addsBefore = env.getVisibilityCounts().adds;
    await act(async () => {
      env.root.render(<List activeKey="row-a" />);
    });
    expect(scrolled).toEqual(["row-b", "row-a"]);
    expect(env.getVisibilityCounts().adds).toBe(addsBefore);
  });
});
