// l10n-allow-file: test fixture text, not shipped UI.
import { afterEach, beforeEach, describe, expect, mock, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import { RunScroll } from "../src/agent-session/acpmux/conversation/RunScroll";
import { ShellBlock } from "../src/agent-session/acpmux/conversation/ShellBlock";
import { MORE_BELOW, useMoreBelow } from "../src/agent-session/acpmux/conversation/moreBelow";
import { flashThumbOnLength, followActionsWidth } from "../src/agent-session/acpmux/composerScrollLane";
import { markGrowthPending } from "../src/agent-session/acpmux/composer/fieldGrowthEvent";

type ROEntry = { target: Element };
type ROCallback = (entries: ROEntry[]) => void;

const KEYS = [
  "window",
  "document",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
let triggerResize: (target: Element) => void = () => {};
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function setDocumentHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, value: hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function defineBoxMetrics(
  el: HTMLElement,
  getMetrics: () => { scrollHeight: number; clientHeight: number; clientWidth?: number },
  onScrollHeightRead?: () => void,
) {
  Object.defineProperty(el, "scrollHeight", {
    configurable: true,
    get() {
      onScrollHeightRead?.();
      return getMetrics().scrollHeight;
    },
  });
  Object.defineProperty(el, "clientHeight", {
    configurable: true,
    get() {
      return getMetrics().clientHeight;
    },
  });
  Object.defineProperty(el, "clientWidth", {
    configurable: true,
    get() {
      return getMetrics().clientWidth ?? 300;
    },
  });
}

describe("Wave 41: hidden-tab resize & scroll-follow guards", () => {
  beforeEach(() => {
    const instances: Array<{ cb: ROCallback; targets: Set<Element> }> = [];
    class LocalResizeObserver {
      readonly cb: ROCallback;
      readonly targets = new Set<Element>();
      constructor(cb: ROCallback) {
        this.cb = cb;
        instances.push(this);
      }
      observe(target: Element) {
        this.targets.add(target);
      }
      unobserve(target: Element) {
        this.targets.delete(target);
      }
      disconnect() {
        this.targets.clear();
      }
    }
    triggerResize = (target: Element) => {
      for (const inst of instances.slice()) {
        if (inst.targets.has(target)) inst.cb([{ target }]);
      }
    };

    dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
      pretendToBeVisual: true,
    });
    for (const key of KEYS) saved.set(key, scope[key]);
    Object.assign(dom.window, { ResizeObserver: LocalResizeObserver });
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      Node: dom.window.Node,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      Event: dom.window.Event,
      ResizeObserver: LocalResizeObserver,
      requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
      cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    setDocumentHidden(dom.window.document, false);
  });

  afterEach(async () => {
    if (root) {
      await act(async () => {
        root?.unmount();
      });
      root = undefined;
    }
    await settleReact();
    dom?.window.close();
    dom = undefined;
    for (const [key, value] of saved) {
      if (value === undefined) delete scope[key];
      else scope[key] = value;
    }
    saved.clear();
  });

  test("RunScroll defers hidden-tab ResizeObserver layout reads and reconciles scrollTop/fades on visibility restore", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    let scrollHeightReads = 0;
    let metrics = { scrollHeight: 400, clientHeight: 200 };

    await act(async () => {
      root = createRoot(container);
      root.render(
        <RunScroll running={true}>
          <div>line 1</div>
        </RunScroll>,
      );
    });

    const box = container.querySelector<HTMLElement>(".cv-run-scroll")!;
    const inner = box.firstElementChild as HTMLElement;
    expect(box).toBeTruthy();
    expect(inner).toBeTruthy();

    defineBoxMetrics(
      box,
      () => metrics,
      () => {
        scrollHeightReads += 1;
      },
    );
    box.scrollTop = 0;

    setDocumentHidden(doc, true);
    scrollHeightReads = 0;
    metrics = { scrollHeight: 620, clientHeight: 200 };
    await act(async () => {
      triggerResize(inner);
    });

    expect(scrollHeightReads).toBe(0);
    expect(box.scrollTop).toBe(0);
    expect(box.hasAttribute("data-fade-top")).toBe(false);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(scrollHeightReads).toBeGreaterThan(0);
    expect(box.scrollTop).toBe(620);
    expect(box.hasAttribute("data-fade-top")).toBe(true);
    expect(box.hasAttribute("data-fade-bottom")).toBe(false);
  });

  test("ShellBlock useFollowEnd defers hidden-tab resize and streamed content follow until visible", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
    let scrollHeightReads = 0;
    let metrics = { scrollHeight: 320, clientHeight: 160 };

    await act(async () => {
      root = createRoot(container);
      root.render(<ShellBlock command="echo hi" output={lines(20)} live />);
    });

    const scroller = container.querySelector<HTMLElement>(".cv-shell__body")!;
    const outputSpan = container.querySelector<HTMLElement>(".cv-shell__output")!;
    expect(scroller).toBeTruthy();
    expect(outputSpan).toBeTruthy();

    defineBoxMetrics(
      scroller,
      () => metrics,
      () => {
        scrollHeightReads += 1;
      },
    );
    scroller.scrollTop = 0;

    setDocumentHidden(doc, true);
    scrollHeightReads = 0;
    metrics = { scrollHeight: 540, clientHeight: 160 };

    await act(async () => {
      root!.render(<ShellBlock command="echo hi" output={lines(25)} live />);
    });
    await act(async () => {
      triggerResize(scroller);
      triggerResize(outputSpan);
    });

    expect(scrollHeightReads).toBe(0);
    expect(scroller.scrollTop).toBe(0);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(scrollHeightReads).toBeGreaterThan(0);
    expect(scroller.scrollTop).toBe(540);
  });

  test("RunScroll still scrolls to the end on visibility restore if a running tool finished while hidden", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    let metrics = { scrollHeight: 400, clientHeight: 200 };

    await act(async () => {
      root = createRoot(container);
      root.render(
        <RunScroll running={true}>
          <div>line 1</div>
        </RunScroll>,
      );
    });

    const box = container.querySelector<HTMLElement>(".cv-run-scroll")!;
    const inner = box.firstElementChild as HTMLElement;
    defineBoxMetrics(box, () => metrics);
    box.scrollTop = 0;

    setDocumentHidden(doc, true);
    metrics = { scrollHeight: 740, clientHeight: 200 };
    await act(async () => {
      triggerResize(inner);
    });
    // Run completes before the tab becomes visible again.
    await act(async () => {
      root!.render(
        <RunScroll running={false}>
          <div>line 1</div>
          <div>line 2</div>
        </RunScroll>,
      );
    });
    expect(box.scrollTop).toBe(0);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(box.scrollTop).toBe(740);
    expect(box.hasAttribute("data-fade-top")).toBe(true);
    expect(box.hasAttribute("data-fade-bottom")).toBe(false);
  });

  test("ShellBlock useFollowEnd still scrolls to final output on visibility restore if command finished while hidden", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
    let metrics = { scrollHeight: 320, clientHeight: 160 };

    await act(async () => {
      root = createRoot(container);
      root.render(<ShellBlock command="echo hi" output={lines(20)} live />);
    });

    const scroller = container.querySelector<HTMLElement>(".cv-shell__body")!;
    defineBoxMetrics(scroller, () => metrics);
    scroller.scrollTop = 0;

    setDocumentHidden(doc, true);
    metrics = { scrollHeight: 680, clientHeight: 160 };
    await act(async () => {
      root!.render(<ShellBlock command="echo hi" output={lines(30)} live />);
    });
    // Command finishes (`live` becomes false) while the tab is still hidden.
    await act(async () => {
      root!.render(<ShellBlock command="echo hi" output={lines(30)} />);
    });
    expect(scroller.scrollTop).toBe(0);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(scroller.scrollTop).toBe(680);
  });

  test("moreBelow defers hidden-tab resize and content-change measurements and flushes once when visible", async () => {
    const doc = dom!.window.document;
    const container = doc.getElementById("root")!;
    let scrollHeightReads = 0;
    let metrics = { scrollHeight: 100, clientHeight: 200 };

    function Harness({ content }: { content: string }) {
      const ref = useMoreBelow<HTMLDivElement>(content);
      return (
        <div ref={ref} data-testid="mb-box">
          <div>{content}</div>
        </div>
      );
    }

    await act(async () => {
      root = createRoot(container);
      root.render(<Harness content="initial" />);
    });
    const box = container.querySelector<HTMLElement>("[data-testid=mb-box]")!;
    defineBoxMetrics(
      box,
      () => metrics,
      () => {
        scrollHeightReads += 1;
      },
    );
    await act(async () => {
      await Promise.resolve();
    });
    expect(box.hasAttribute(MORE_BELOW)).toBe(false);

    setDocumentHidden(doc, true);
    scrollHeightReads = 0;
    metrics = { scrollHeight: 420, clientHeight: 200 };
    await act(async () => {
      root!.render(<Harness content="initial\nmore lines" />);
    });
    await act(async () => {
      triggerResize(box);
      await Promise.resolve();
    });

    expect(scrollHeightReads).toBe(0);
    expect(box.hasAttribute(MORE_BELOW)).toBe(false);

    await act(async () => {
      setDocumentHidden(doc, false);
    });
    expect(scrollHeightReads).toBeGreaterThan(0);
    expect(box.hasAttribute(MORE_BELOW)).toBe(true);
  });

  test("followActionsWidth defers hidden-tab resize measurements and reconciles on visibility restore", () => {
    const doc = dom!.window.document;
    const rafQueue: FrameRequestCallback[] = [];
    dom!.window.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };

    const box = doc.createElement("div");
    box.className = "acpmux-composer-box";
    const field = doc.createElement("div");
    const chrome = doc.createElement("div");
    chrome.className = "acpmux-chrome-area";
    const actions = doc.createElement("div");
    actions.className = "acpmux-composer-actions";
    chrome.appendChild(actions);
    box.appendChild(field);
    box.appendChild(chrome);
    doc.body.appendChild(box);

    let rectReads = 0;
    let width = 84;
    actions.getBoundingClientRect = () => {
      rectReads += 1;
      return { width, height: 32, top: 0, left: 0, right: width, bottom: 32, x: 0, y: 0, toJSON: () => ({}) };
    };

    const stop = followActionsWidth(field)!;
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("84px");

    setDocumentHidden(doc, true);
    rectReads = 0;
    width = 128;
    triggerResize(actions);
    expect(rectReads).toBe(0);
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("84px");

    setDocumentHidden(doc, false);
    while (rafQueue.length > 0) rafQueue.shift()!(16);
    expect(rectReads).toBeGreaterThan(0);
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("128px");
    stop();
  });

  test("flashThumbOnLength skips hidden-tab layout reads, cancels pending growth rAF on hide, and syncs length on show without flashing", () => {
    const doc = dom!.window.document;
    const field = doc.createElement("div");
    doc.body.appendChild(field);

    let scrollHeightReads = 0;
    let metrics = { scrollHeight: 160, clientHeight: 120, clientWidth: 300 };
    defineBoxMetrics(
      field,
      () => metrics,
      () => {
        scrollHeightReads += 1;
      },
    );

    const rafCallbacks: FrameRequestCallback[] = [];
    const cancelSpy = mock((_id: number) => {});
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafCallbacks.push(cb);
      return rafCallbacks.length;
    };
    scope.cancelAnimationFrame = cancelSpy;

    const stop = flashThumbOnLength(field);
    triggerResize(field);
    expect(field.hasAttribute("data-scrolling")).toBe(false);

    markGrowthPending(field, true);
    metrics = { scrollHeight: 240, clientHeight: 120, clientWidth: 300 };
    triggerResize(field);
    expect(rafCallbacks.length).toBe(1);

    setDocumentHidden(doc, true);
    expect(cancelSpy).toHaveBeenCalledTimes(1);

    scrollHeightReads = 0;
    metrics = { scrollHeight: 360, clientHeight: 120, clientWidth: 300 };
    triggerResize(field);
    expect(scrollHeightReads).toBe(0);
    expect(field.hasAttribute("data-scrolling")).toBe(false);

    markGrowthPending(field, false);
    setDocumentHidden(doc, false);
    expect(field.hasAttribute("data-scrolling")).toBe(false);

    triggerResize(field);
    expect(field.hasAttribute("data-scrolling")).toBe(false);

    stop();
  });
});
