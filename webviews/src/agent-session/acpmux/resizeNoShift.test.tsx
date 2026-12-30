import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { useRowFit, useRowWrap } from "./composerRowFit";
import { useComposerLift } from "./newtab/useComposerLift";
import { ComposerListAnchor, ComposerListLayer } from "./backdropLayer";

type ObserverRecord = {
  callback: ResizeObserverCallback;
  targets: Set<Element>;
};

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
let observers: ObserverRecord[] = [];
let pendingRafs: FrameRequestCallback[] = [];
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

class ManualResizeObserver implements ResizeObserver {
  private readonly record: ObserverRecord;
  constructor(callback: ResizeObserverCallback) {
    this.record = { callback, targets: new Set() };
    observers.push(this.record);
  }
  observe(target: Element) {
    this.record.targets.add(target);
  }
  unobserve(target: Element) {
    this.record.targets.delete(target);
  }
  disconnect() {
    this.record.targets.clear();
  }
}

function fireResize(targets: Element[]) {
  for (const record of observers) {
    const matched = targets.filter((t) => record.targets.has(t));
    if (matched.length === 0) continue;
    const entries = matched.map(
      (target) =>
        ({
          target,
          contentRect: target.getBoundingClientRect(),
          borderBoxSize: [],
          contentBoxSize: [],
          devicePixelContentBoxSize: [],
        }) as unknown as ResizeObserverEntry,
    );
    record.callback(entries, {} as ResizeObserver);
  }
}

function setClientSize(el: HTMLElement, width: number, height: number) {
  Object.defineProperty(el, "clientWidth", { configurable: true, value: width });
  Object.defineProperty(el, "clientHeight", { configurable: true, value: height });
  Object.defineProperty(el, "offsetWidth", { configurable: true, value: width });
  Object.defineProperty(el, "offsetHeight", { configurable: true, value: height });
}

beforeEach(() => {
  observers = [];
  pendingRafs = [];
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "Node",
    "Element",
    "HTMLElement",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]) {
    saved.set(key, scope[key]);
  }
  const raf = (cb: FrameRequestCallback) => {
    pendingRafs.push(cb);
    return pendingRafs.length;
  };
  const cancelRaf = (id: number) => {
    const idx = id - 1;
    if (idx >= 0 && idx < pendingRafs.length) pendingRafs[idx] = () => {};
  };
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: ManualResizeObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: raf,
    cancelAnimationFrame: cancelRaf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  Object.assign(dom.window, {
    ResizeObserver: ManualResizeObserver,
    requestAnimationFrame: raf,
    cancelAnimationFrame: cancelRaf,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

describe("pane close / resize pre-paint layout stability", () => {
  test("useRowFit updates data-fit-* synchronously on bar width change before rAF", () => {
    let barEl: HTMLDivElement | null = null;
    function Harness() {
      const ref = useRef<HTMLDivElement | null>(null);
      useRowFit(ref, "bottom");
      return (
        <div className="acpmux-composer" style={{ width: "800px" }}>
          <div
            ref={(el) => {
              ref.current = el;
              barEl = el;
            }}
            className="acpmux-composer-bar"
          />
        </div>
      );
    }

    act(() => root!.render(<Harness />));
    const bar = barEl!;
    const composer = bar.parentElement!;
    setClientSize(composer, 800, 120);
    setClientSize(bar, 760, 32);
    fireResize([bar]);
    expect(bar.getAttribute("data-fit-model")).toBeNull();
    expect(pendingRafs.length).toBe(0);

    // Narrow pane (Cmd+D split): data-fit-model updates immediately inside ResizeObserver before any rAF.
    setClientSize(composer, 360, 120);
    setClientSize(bar, 340, 32);
    fireResize([bar]);
    expect(bar.getAttribute("data-fit-model")).toBe("icon");
    expect(pendingRafs.length).toBe(0);

    // Widen pane (Cmd+W close): data-fit-model clears immediately before any rAF.
    setClientSize(composer, 800, 120);
    setClientSize(bar, 760, 32);
    fireResize([bar]);
    expect(bar.getAttribute("data-fit-model")).toBeNull();
    expect(pendingRafs.length).toBe(0);
  });

  test("useRowWrap updates data-row-wrap synchronously on .nt-screen resize without observing host", () => {
    let screenEl: HTMLDivElement | null = null;
    let hostEl: HTMLDivElement | null = null;
    let barEl: HTMLDivElement | null = null;
    let currentRoom = 300;
    function Harness() {
      const ref = useRef<HTMLDivElement | null>(null);
      useRowWrap(
        ref,
        (bar) => bar.closest<HTMLElement>(".nt-input"),
        () => currentRoom,
      );
      return (
        <div
          className="nt-screen"
          ref={(el) => {
            screenEl = el;
          }}
        >
          <div
            className="nt-input"
            data-split=""
            ref={(el) => {
              hostEl = el;
            }}
          >
            <div
              ref={(el) => {
                ref.current = el;
                barEl = el;
              }}
              className="acpmux-composer-bar"
            >
              <button type="button">item</button>
            </div>
          </div>
        </div>
      );
    }

    act(() => root!.render(<Harness />));
    const screen = screenEl!;
    const host = hostEl!;
    const bar = barEl!;
    const button = bar.querySelector("button")!;
    setClientSize(button, 120, 28);
    button.getBoundingClientRect = () =>
      ({ left: 0, top: 0, right: 120, bottom: 28, width: 120, height: 28 }) as DOMRect;
    setClientSize(screen, 800, 600);
    setClientSize(host, 600, 44);

    // Host itself must NOT be observed when `.nt-screen` is present (prevents ResizeObserver loop on height wrap).
    const observed = new Set(observers.flatMap((o) => [...o.targets]));
    expect(observed.has(screen)).toBe(true);
    expect(observed.has(host)).toBe(false);

    // Split narrows pane so bar no longer fits on the shared line -> wraps synchronously before rAF.
    currentRoom = 80;
    setClientSize(screen, 320, 600);
    setClientSize(host, 280, 44);
    fireResize([screen]);
    expect(host.hasAttribute("data-row-wrap")).toBe(true);
    expect(pendingRafs.length).toBe(0);

    // Close widens pane -> unwraps synchronously before rAF.
    currentRoom = 300;
    setClientSize(screen, 800, 600);
    setClientSize(host, 600, 44);
    fireResize([screen]);
    expect(host.hasAttribute("data-row-wrap")).toBe(false);
    expect(pendingRafs.length).toBe(0);
  });

  test("useComposerLift lands immediately without FLIP animation on horizontal pane resize", () => {
    let screenEl: HTMLDivElement | null = null;
    let composerEl: HTMLDivElement | null = null;
    let animateCalls = 0;

    function Harness() {
      const [screen, setScreen] = useState<HTMLDivElement | null>(null);
      const [composer, setComposer] = useState<HTMLDivElement | null>(null);
      useComposerLift(screen, composer, true);
      return (
        <div
          className="nt-screen"
          style={{ paddingTop: "250px" }}
          ref={(el) => {
            screenEl = el;
            setScreen(el);
          }}
        >
          <div
            className="nt-composer"
            ref={(el) => {
              composerEl = el;
              setComposer(el);
            }}
          >
            <div className="nt-box" />
          </div>
        </div>
      );
    }

    act(() => root!.render(<Harness />));
    const screen = screenEl!;
    const composer = composerEl!;
    composer.animate = (() => {
      animateCalls += 1;
      return {
        playState: "running",
        startTime: 0,
        currentTime: 0,
        cancel() {},
        addEventListener() {},
      } as unknown as Animation;
    }) as typeof composer.animate;

    let screenW = 1000;
    const screenH = 800;
    let composerH = 380;
    let composerTop = 250;
    const syncGeometry = () => {
      setClientSize(screen, screenW, screenH);
      const lift = Number.parseFloat(screen.style.getPropertyValue("--nt-composer-lift")) || 0;
      composerTop = 250 - lift;
      screen.getBoundingClientRect = () =>
        ({ top: 0, bottom: screenH, left: 0, right: screenW, width: screenW, height: screenH }) as DOMRect;
      composer.getBoundingClientRect = () =>
        ({
          top: composerTop,
          bottom: composerTop + composerH,
          left: 0,
          right: Math.min(720, screenW),
          width: Math.min(720, screenW),
          height: composerH,
        }) as DOMRect;
    };
    syncGeometry();

    // Initial mount sync at 1000x800 (unlifted: bottom space 800 - 630 = 170, reserve 176 -> 6 px lift).
    fireResize([screen, composer]);
    const initialLift = Number.parseFloat(screen.style.getPropertyValue("--nt-composer-lift")) || 0;
    expect(initialLift).toBeGreaterThan(0);
    expect(animateCalls).toBe(0);

    // Horizontal pane split (1000x800 -> 500x800): height stays 800, draft wraps so composer grows by 80px.
    // Must land immediately with zero FLIP spring animation.
    screenW = 500;
    composerH = 460;
    syncGeometry();
    fireResize([screen, composer]);
    const afterSplitLift = Number.parseFloat(screen.style.getPropertyValue("--nt-composer-lift")) || 0;
    expect(afterSplitLift).toBeGreaterThan(initialLift);
    expect(animateCalls).toBe(0);
  });

  test("ComposerListLayer repositions synchronously on ResizeObserver before rAF", () => {
    let hostEl: HTMLDivElement | null = null;
    let boxEl: HTMLDivElement | null = null;
    let boxRect = { left: 40, top: 200, width: 600, height: 120 };

    function Harness() {
      const [box, setBox] = useState<HTMLDivElement | null>(null);
      return (
        <div
          ref={(el) => {
            hostEl = el;
          }}
        >
          <div
            ref={(el) => {
              boxEl = el;
              if (el) {
                el.getBoundingClientRect = () =>
                  ({
                    ...boxRect,
                    right: boxRect.left + boxRect.width,
                    bottom: boxRect.top + boxRect.height,
                  }) as DOMRect;
              }
              setBox(el);
            }}
          />
          <ComposerListAnchor box={box}>
            <ComposerListLayer>
              <div />
            </ComposerListLayer>
          </ComposerListAnchor>
        </div>
      );
    }

    act(() => root!.render(<Harness />));
    const layer = hostEl!.querySelector<HTMLElement>(".acpmux-composer-list-layer")!;
    expect(layer).toBeTruthy();
    expect(layer.style.width).toBe("600px");

    // Pane narrows: backdrop layer updates immediately in ResizeObserver before any rAF fires.
    boxRect = { left: 20, top: 200, width: 320, height: 120 };
    fireResize([boxEl!]);
    expect(layer.style.width).toBe("320px");
    expect(pendingRafs.length).toBe(0);
  });
});
