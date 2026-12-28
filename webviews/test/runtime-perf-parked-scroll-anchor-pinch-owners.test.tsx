import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { declaresFirstFamily, measurableStack, quoteFamilyStack } from "../src/agent-session/acpmux/chatFontFaces";
import {
  controlWay,
  controlsIn,
  etaIn,
  externalHref,
  outOfAppWords,
  waitWords,
} from "../src/agent-session/acpmux/cloudErgonomics/classify";
import {
  callerSite,
  describeTarget,
  resolveSite,
  scriptPath,
  stackPosition,
  type SiteTable,
} from "../src/agent-session/acpmux/frameOwners";
import { usePaneWidth } from "../src/agent-session/acpmux/session-info/environmentCardModel";
import { reportPinch, type Pinch } from "../src/agent-session/acpmux/session-info/native/pinch";
import { MissionControl } from "../src/pages/mission-control/MissionControl";
import { installDesktopLayer, SEE_THROUGH_ATTRIBUTE } from "../src/pages/shared/desktop";
import { useUiAnchor } from "../src/ui/anchor";
import { cssBezier, formatBezier, parseBezier, sameBezier } from "../src/ui/cubicBezier";
import { MenuWindow } from "../src/ui/menuWindow";
import { MenuWindowRows } from "../src/ui/MenuWindowRows";
import { followScrollEdges } from "../src/ui/scrollEdges";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

const MC_STRINGS = {
  title: "Mission Control",
  working: "Working",
  waiting: "Waiting",
  done: "Done",
  noPicture: "No preview",
  empty: "Empty",
};

describe("PR #2ar parked-tab scrollEdges, pinch, anchor, paneWidth, MissionControl, MenuWindowRows, desktop", () => {
  let dom: JSDOM;
  let savedGlobals: Record<string, unknown>;
  let nextFrameId: number;
  let queuedFrames: Map<number, FrameRequestCallback>;
  let cancelledIds: number[];

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>");
    nextFrameId = 1;
    queuedFrames = new Map();
    cancelledIds = [];
    savedGlobals = {
      window: globalThis.window,
      document: globalThis.document,
      Element: globalThis.Element,
      HTMLElement: globalThis.HTMLElement,
      HTMLButtonElement: globalThis.HTMLButtonElement,
      Node: globalThis.Node,
      Event: globalThis.Event,
      CustomEvent: globalThis.CustomEvent,
      MutationObserver: globalThis.MutationObserver,
      ResizeObserver: globalThis.ResizeObserver,
      getComputedStyle: globalThis.getComputedStyle,
      requestAnimationFrame: globalThis.requestAnimationFrame,
      cancelAnimationFrame: globalThis.cancelAnimationFrame,
      IS_REACT_ACT_ENVIRONMENT: (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT,
    };

    const raf = (cb: FrameRequestCallback): number => {
      const id = nextFrameId++;
      queuedFrames.set(id, cb);
      return id;
    };
    const caf = (id: number): void => {
      if (queuedFrames.delete(id)) cancelledIds.push(id);
    };

    class MockResizeObserver {
      observe() {}
      unobserve() {}
      disconnect() {}
    }

    Object.assign(dom.window, {
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
      ResizeObserver: MockResizeObserver,
    });
    Object.assign(globalThis, {
      window: dom.window,
      document: dom.window.document,
      Element: dom.window.Element,
      HTMLElement: dom.window.HTMLElement,
      HTMLButtonElement: dom.window.HTMLButtonElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      CustomEvent: dom.window.CustomEvent,
      MutationObserver: dom.window.MutationObserver,
      ResizeObserver: MockResizeObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
  });

  afterEach(() => {
    for (const [key, value] of Object.entries(savedGlobals)) {
      if (value === undefined) delete (globalThis as Record<string, unknown>)[key];
      else (globalThis as Record<string, unknown>)[key] = value;
    }
    dom.window.close();
  });

  const runQueuedFrames = () => {
    const entries = [...queuedFrames.entries()];
    queuedFrames.clear();
    for (const [, cb] of entries) cb(0);
  };

  test("followScrollEdges cancels queued rAF on hide, suppresses parked scrolls, and catches up on reveal", async () => {
    const scroller = dom.window.document.createElement("div");
    let scrollTop = 0;
    Object.defineProperties(scroller, {
      scrollHeight: { configurable: true, get: () => 500 },
      clientHeight: { configurable: true, get: () => 200 },
      scrollTop: {
        configurable: true,
        get: () => scrollTop,
        set: (v: number) => {
          scrollTop = v;
        },
      },
    });
    dom.window.document.body.append(scroller);

    const stop = followScrollEdges(scroller, "y");
    expect(scroller.hasAttribute("data-fade-top")).toBe(false);
    expect(scroller.hasAttribute("data-fade-bottom")).toBe(true);

    // Queue a scroll rAF while visible, then park the tab before the frame fires.
    scrollTop = 100;
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(1);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // Additional scroll events while parked must not queue frames.
    scrollTop = 300;
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(0);
    expect(scroller.hasAttribute("data-fade-top")).toBe(false);

    // Revealing catches up with the latest scroll position.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(scroller.hasAttribute("data-fade-top")).toBe(true);
    expect(scroller.hasAttribute("data-fade-bottom")).toBe(false);

    stop();
  });

  test("reportPinch cancels queued rAF on hide, suppresses parked visualViewport events, and catches up on reveal", async () => {
    const listeners = new Map<string, Set<EventListener>>();
    const visualViewport = {
      scale: 1,
      offsetLeft: 0,
      offsetTop: 0,
      addEventListener(type: string, fn: EventListener) {
        let set = listeners.get(type);
        if (!set) {
          set = new Set();
          listeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: EventListener) {
        listeners.get(type)?.delete(fn);
      },
    };
    const fire = (type: string) => {
      for (const fn of listeners.get(type) ?? []) fn(new dom.window.Event(type));
    };
    Object.defineProperty(dom.window, "visualViewport", { configurable: true, value: visualViewport });

    const posted: Pinch[] = [];
    const stop = reportPinch(dom.window as unknown as Window, (p) => posted.push(p));
    expect(posted).toEqual([]);

    // Queue a frame on resize while visible, then hide before it runs.
    visualViewport.scale = 1.5;
    visualViewport.offsetLeft = 12;
    fire("resize");
    expect(queuedFrames.size).toBe(1);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);
    expect(posted).toEqual([]);

    // Further viewport events while parked schedule no frames.
    visualViewport.scale = 2;
    visualViewport.offsetTop = 24;
    fire("scroll");
    expect(queuedFrames.size).toBe(0);

    // Revealing catches up and posts the latest pinch state.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(posted).toEqual([{ scale: 2, left: 12, top: 24 }]);

    stop();
    expect(posted).toEqual([
      { scale: 2, left: 12, top: 24 },
      { scale: 1, left: 0, top: 0 },
    ]);
  });

  test("useUiAnchor cancels queued rAF on hide, suppresses parked resize/scroll, and catches up on reveal", async () => {
    let anchorTop = 100;
    let rectReads = 0;

    function AnchorHarness() {
      const anchorRef = useRef<HTMLButtonElement | null>(null);
      const overlayRef = useRef<HTMLDivElement | null>(null);
      const style = useUiAnchor(anchorRef, overlayRef, true);
      return (
        <div>
          <button
            ref={(el) => {
              anchorRef.current = el;
              if (el) {
                el.getBoundingClientRect = () => {
                  rectReads++;
                  return {
                    left: 40,
                    right: 120,
                    top: anchorTop,
                    bottom: anchorTop + 28,
                    width: 80,
                    height: 28,
                    x: 40,
                    y: anchorTop,
                    toJSON: () => ({}),
                  } as DOMRect;
                };
              }
            }}
            type="button"
          >
            Trigger
          </button>
          <div
            ref={(el) => {
              overlayRef.current = el;
              if (el) {
                el.getBoundingClientRect = () =>
                  ({
                    left: 0,
                    right: 160,
                    top: 0,
                    bottom: 80,
                    width: 160,
                    height: 80,
                    x: 0,
                    y: 0,
                    toJSON: () => ({}),
                  }) as DOMRect;
              }
            }}
            style={style}
          >
            Popup
          </div>
        </div>
      );
    }

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<AnchorHarness />);
    });
    const readsAfterMount = rectReads;
    expect(readsAfterMount).toBeGreaterThan(0);

    // Queue a resize rAF while visible, then park the tab before the frame fires.
    anchorTop = 140;
    dom.window.dispatchEvent(new dom.window.Event("resize"));
    expect(queuedFrames.size).toBe(1);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);
    expect(rectReads).toBe(readsAfterMount);

    // Additional resize/scroll events while parked schedule no frames or reads.
    anchorTop = 180;
    dom.window.dispatchEvent(new dom.window.Event("resize"));
    dom.window.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(0);
    expect(rectReads).toBe(readsAfterMount);

    // Revealing catches up on the next animation frame.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    await act(async () => {
      runQueuedFrames();
    });
    expect(rectReads).toBeGreaterThan(readsAfterMount);

    await act(async () => {
      root.unmount();
    });
  });

  test("usePaneWidth defers parked window resize notifications and catches up on reveal", async () => {
    let width = 1200;
    Object.defineProperty(dom.window, "innerWidth", { configurable: true, get: () => width });

    const observed: number[] = [];
    function WidthProbe() {
      const value = usePaneWidth();
      observed.push(value);
      return <span>{value}</span>;
    }

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<WidthProbe />);
    });
    expect(observed).toEqual([1200]);

    // Park the tab and fire resizes: must not re-render while parked.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    width = 900;
    await act(async () => {
      dom.window.dispatchEvent(new dom.window.Event("resize"));
    });
    expect(observed).toEqual([1200]);

    // Reveal catches up once with the latest width.
    width = 1440;
    await act(async () => {
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await flushObservers();
    });
    expect(observed[observed.length - 1]).toBe(1440);

    await act(async () => {
      root.unmount();
    });
  });

  test("MissionControl cancels queued scroll rAF on hide, suppresses parked scrolls, and catches up on reveal", async () => {
    const tiles = Array.from({ length: 40 }, (_, i) => ({
      id: `s-${i}`,
      title: `Session ${i}`,
      machineName: "mac",
      kind: "chat" as const,
      state: "working" as const,
    }));
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<MissionControl tiles={tiles} strings={MC_STRINGS} initialViewport={{ width: 800, height: 600 }} />);
    });

    const scroller = host.querySelector(".mc-scroller") as HTMLDivElement;
    expect(scroller).toBeTruthy();
    let scrollTop = 0;
    let scrollTopReads = 0;
    Object.defineProperties(scroller, {
      clientWidth: { configurable: true, get: () => 800 },
      clientHeight: { configurable: true, get: () => 600 },
      scrollTop: {
        configurable: true,
        get: () => {
          scrollTopReads += 1;
          return scrollTop;
        },
        set: (v: number) => {
          scrollTop = v;
        },
      },
    });

    // Queue a scroll rAF while visible, then park before it fires.
    scrollTop = 240;
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(1);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // Additional scrolls while parked schedule no frames and read no layout.
    scrollTopReads = 0;
    scrollTop = 480;
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(0);
    expect(scrollTopReads).toBe(0);

    // Revealing catches up immediately via measure() without needing an extra rAF frame.
    await act(async () => {
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await flushObservers();
    });
    expect(queuedFrames.size).toBe(0);
    expect(scrollTopReads).toBeGreaterThanOrEqual(1);

    await act(async () => {
      root.unmount();
    });
  });

  test("MenuWindowRows cancels queued focus-sync rAF on hide and catches up on reveal", async () => {
    const menu = new MenuWindow();
    menu.update([4], (i) => `Item ${i}`, 0);

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(
        <div className="ui-popup">
          <div className="ui-popup-scroll">
            <MenuWindowRows menu={menu} section={0} start={0} count={4} estimate={28} row={(i) => <div>{i}</div>} />
          </div>
        </div>,
      );
    });

    // Mount schedules a focus-sync rAF while visible.
    expect(queuedFrames.size).toBe(1);

    // Hiding before that frame fires cancels it.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // Revealing reschedules the deferred focus-sync frame.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    await act(async () => {
      runQueuedFrames();
    });

    await act(async () => {
      root.unmount();
    });
  });

  test("installDesktopLayer cancels queued seeThrough rAF on hide, defers parked resize/theme, and catches up on reveal", async () => {
    const doc = dom.window.document;
    let dpr = 2;
    Object.defineProperty(dom.window, "devicePixelRatio", { configurable: true, get: () => dpr });
    doc.documentElement.style.setProperty("--cmux-surface-background", "rgba(20, 20, 24, 0.5)");

    installDesktopLayer(doc);
    expect(doc.documentElement.style.getPropertyValue("--cmux-hairline")).toBe("0.5px");
    expect(doc.documentElement.hasAttribute(SEE_THROUGH_ATTRIBUTE)).toBe(false);
    expect(queuedFrames.size).toBe(1);

    // Park before the initial seeThrough rAF fires: frame must be cancelled.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);

    // Resize and cmux-theme while parked must defer work without applying or queueing frames.
    dpr = 1;
    dom.window.dispatchEvent(new dom.window.Event("resize"));
    dom.window.dispatchEvent(new dom.window.Event("cmux-theme"));
    expect(doc.documentElement.style.getPropertyValue("--cmux-hairline")).toBe("0.5px");
    expect(doc.documentElement.hasAttribute(SEE_THROUGH_ATTRIBUTE)).toBe(false);
    expect(queuedFrames.size).toBe(0);

    // Reveal catches up both hairline and see-through.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(doc.documentElement.style.getPropertyValue("--cmux-hairline")).toBe("1px");
    expect(doc.documentElement.hasAttribute(SEE_THROUGH_ATTRIBUTE)).toBe(false);
    expect(queuedFrames.size).toBeGreaterThanOrEqual(1);
    runQueuedFrames();
    expect(doc.documentElement.hasAttribute(SEE_THROUGH_ATTRIBUTE)).toBe(true);
  });

  test("cloudErgonomics classify helpers preserve priority and DOM scanning without array spreads", () => {
    const root = dom.window.document.createElement("div");
    root.innerHTML =
      '<div class="status__eta">~20s remaining</div>' +
      '<button type="button">Retry</button>' +
      '<details><button type="button">Copy raw</button><code>hidden-cmd</code></details>' +
      '<a href="https://example.com/docs">Docs</a>' +
      "<code>cmux login</code>" +
      "<time>12s</time><span>Starting sandbox...</span>";

    const controls = controlsIn([root]);
    expect(controls.length).toBe(2);
    expect(externalHref(controls[1]!)).toBe("https://example.com/docs");
    expect(externalHref(controls[0]!)).toBeUndefined();
    expect(etaIn([root])).toBe("~20s remaining");
    expect(waitWords([root])).toContain("Starting sandbox");
    expect(outOfAppWords([root])).toBe("cmux login");

    expect(
      controlWay(
        [
          { kind: "dismiss", what: "x" },
          { kind: "in-place", what: "y" },
        ],
        false,
      ),
    ).toBe("in-place");
    expect(
      controlWay(
        [
          { kind: "dismiss", what: "x" },
          { kind: "out-of-app", what: "y" },
        ],
        false,
      ),
    ).toBe("out-of-app");
    expect(controlWay([{ kind: "dismiss", what: "x" }], false)).toBe("dismiss");
    expect(controlWay([], true)).toBe("in-place");
    expect(controlWay([], false)).toBe("inert");
  });
});

describe("PR #2ar hoisted regex & zero-split helpers", () => {
  test("chatFontFaces declaresFirstFamily, quoteFamilyStack, and measurableStack", () => {
    const faces = {
      "Folio Sans:italic": "data:font/woff2;base64,AAAA",
      BadEntry: "https://example.com/font.woff2",
    };
    expect(declaresFirstFamily(faces, '"Folio Sans", Georgia, serif')).toBe(true);
    expect(declaresFirstFamily(faces, "folio sans")).toBe(true);
    expect(declaresFirstFamily(faces, "Georgia, Folio Sans")).toBe(false);
    expect(declaresFirstFamily(faces, "BadEntry, sans-serif")).toBe(false);
    expect(quoteFamilyStack("Folio Sans, 'Georgia', sans-serif, -apple-system")).toBe(
      '"Folio Sans", "Georgia", sans-serif, -apple-system',
    );
    expect(measurableStack("Folio Sans, sans-serif")).toBe('"Folio Sans", sans-serif');
  });

  test("cubicBezier parse/format/compare preserve exact bounds", () => {
    expect(parseBezier("cubic-bezier(0.2, 0.6, 0.1, 1)")).toEqual([0.2, 0.6, 0.1, 1]);
    expect(parseBezier("0.25, -0.5, 0.75, 1.5")).toEqual([0.25, -0.5, 0.75, 1.5]);
    expect(parseBezier("1.1, 0, 0.5, 1")).toBeUndefined();
    expect(parseBezier("0.2, -1.5, 0.5, 1")).toBeUndefined();
    expect(parseBezier("0.2, 0.5, 0.5, 2.5")).toBeUndefined();
    expect(cssBezier([0.2, 0.6004, 0.1, 1])).toBe("cubic-bezier(0.2, 0.6, 0.1, 1)");
    expect(formatBezier([0.2, 0.6004, 0.1, 1])).toBe("0.2,0.6,0.1,1");
    expect(sameBezier([0.2, 0.6001, 0.1, 1], [0.2, 0.6002, 0.1, 1])).toBe(true);
    expect(sameBezier([0.2, 0.6, 0.1, 1], [0.2, 0.7, 0.1, 1])).toBe(false);
  });

  test("frameOwners stackPosition, scriptPath, callerSite, describeTarget, resolveSite", () => {
    expect(stackPosition("    at render (https://app.local/assets/pane.js?v=1:12:34)")).toEqual({
      url: "https://app.local/assets/pane.js?v=1",
      line: 12,
      column: 34,
    });
    expect(scriptPath("https://app.local/chunks/main.js?t=9#hash")).toBe("chunks/main.js");
    expect(scriptPath("///src/foo.ts")).toBe("src/foo.ts");

    const v8Stack =
      "Error\n    at wrap (https://app.local/wrap.js:1:2)\n    at caller (https://app.local/pane.js:10:20)\n    at deep (https://app.local/deep.js:5:6)";
    expect(callerSite(v8Stack)).toBe("pane.js:10:20");

    const jscStack = "wrap@https://app.local/wrap.js:1:2\ncaller@https://app.local/chunks/a.js:3:4\n";
    expect(callerSite(jscStack)).toBe("chunks/a.js:3:4");
    expect(callerSite(undefined)).toBe("(unknown)");
    expect(callerSite("Error")).toBe("(unknown)");

    expect(describeTarget({ tagName: "DIV", classList: ["a", "b", "c"] })).toBe("div.a.b");
    expect(describeTarget(null)).toBe("?");

    const table: SiteTable = {
      sources: ["src/a.ts", "src/b.ts"],
      files: { "pane.js": [0, 0, 0, 9, 10, 1] },
    };
    expect(resolveSite(table, "pane.js:10:20")).toBe("src/b.ts");
    expect(resolveSite(table, "pane.js:1:1")).toBe("src/a.ts");
  });
});
