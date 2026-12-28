// Regression tests proving pre-paint (zero 1-frame snap) resize & initial layout behavior across:
// 1. Home (pages/home-channels/panes.ts): pre-paint useLayoutEffect narrow check + ignore 0-width hidden deliveries
// 2. Mission Control (pages/mission-control/MissionControl.tsx): synchronous pre-paint tile grid relayout on resize
// 3. Pointer Menus (ui/pointerMenuPosition.ts): synchronous pre-paint reposition on popup/container resize
// 4. Anchored Overlays (ui/anchor.ts): synchronous pre-paint reposition on anchor resize without breaking scroll coalescing
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { teardownDom } from "./support/domTeardown";

type MockROEntry = {
  target: Element;
  contentRect?: { width: number; height: number };
};

type MockRORecord = {
  callback: ResizeObserverCallback;
  targets: Set<Element>;
  disconnected: boolean;
};

const roRecords: MockRORecord[] = [];
let queuedRafs: FrameRequestCallback[] = [];

class FakeResizeObserver {
  readonly rec: MockRORecord;
  constructor(callback: ResizeObserverCallback) {
    this.rec = { callback, targets: new Set(), disconnected: false };
    roRecords.push(this.rec);
  }
  observe(target: Element) {
    this.rec.targets.add(target);
  }
  unobserve(target: Element) {
    this.rec.targets.delete(target);
  }
  disconnect() {
    this.rec.targets.clear();
    this.rec.disconnected = true;
  }
}

function fireResize(entries: MockROEntry[]) {
  const full = entries.map(
    (entry) =>
      ({
        target: entry.target,
        contentRect: {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          height: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          right: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          bottom: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          toJSON() {},
        },
      }) as unknown as ResizeObserverEntry,
  );
  for (const rec of roRecords) {
    const matched = full.filter((e) => rec.targets.has(e.target));
    if (matched.length > 0) rec.callback(matched, rec as unknown as ResizeObserver);
  }
}

const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const fakeRaf = (cb: FrameRequestCallback): number => {
  queuedRafs.push(cb);
  return queuedRafs.length;
};
const fakeCaf = () => {};

const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: FakeResizeObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: fakeRaf,
  cancelAnimationFrame: fakeCaf,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.assign(dom.window, {
  ResizeObserver: FakeResizeObserver,
  requestAnimationFrame: fakeRaf,
  cancelAnimationFrame: fakeCaf,
  innerWidth: 1200,
  innerHeight: 800,
});

const { NARROW_PAGE, useNarrow } = await import("../src/pages/home-channels/panes");
const { MissionControl } = await import("../src/pages/mission-control/MissionControl");
const { pointerAnchor, usePointerMenuPosition } = await import("../src/ui/pointerMenuPosition");
const { useUiAnchor } = await import("../src/ui/anchor");

let activeRoot: Root | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => activeRoot!.unmount());
    activeRoot = null;
  }
  dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  dom.window.document.getElementById("root")!.innerHTML = "";
  queuedRafs = [];
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("pre-paint zero-shift resize across Home, Mission Control, Pointer Menus, and Anchored Overlays", () => {
  test("useNarrow measures docked narrow Home panes synchronously before first paint and ignores 0-width hidden deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let width = NARROW_PAGE - 120; // 600px docked Home pane
    const seen: Array<boolean | undefined> = [];
    let el: HTMLDivElement | null = null;

    function Harness() {
      const ref = useRef<HTMLDivElement | null>(null);
      const narrow = useNarrow(ref);
      seen.push(narrow);
      return (
        <div
          ref={(node) => {
            ref.current = node;
            el = node;
            if (node) Object.defineProperty(node, "clientWidth", { configurable: true, get: () => width });
          }}
        />
      );
    }

    act(() => {
      activeRoot!.render(<Harness />);
    });

    // Must already resolve to true BEFORE any ResizeObserver delivery!
    expect(seen.at(-1)).toBe(true);

    // Widening past NARROW_PAGE flips to false.
    width = NARROW_PAGE + 200;
    act(() => {
      fireResize([{ target: el!, contentRect: { width, height: 700 } }]);
    });
    expect(seen.at(-1)).toBe(false);

    // Hiding/parking the tab (0-width ResizeObserver delivery) must NOT flip a wide Home tab to narrow!
    width = 0;
    act(() => {
      fireResize([{ target: el!, contentRect: { width: 0, height: 0 } }]);
    });
    expect(seen.at(-1)).toBe(false);
  });

  test("MissionControl updates tile grid layout synchronously pre-paint on pane resize without waiting for rAF", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollerWidth = 1200;
    let scrollerHeight = 800;

    const { FIXTURE_STRINGS, fixtureTiles } = await import("../src/pages/mission-control/fixtures");

    act(() => {
      activeRoot!.render(
        <MissionControl
          tiles={fixtureTiles(8)}
          strings={FIXTURE_STRINGS}
          initialViewport={{ width: 1200, height: 800, top: 0 }}
          onOpen={() => {}}
        />,
      );
    });

    const scroller = mount.querySelector<HTMLElement>(".mc-scroller")!;
    expect(scroller).toBeTruthy();
    Object.defineProperty(scroller, "clientWidth", { configurable: true, get: () => scrollerWidth });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => scrollerHeight });
    Object.defineProperty(scroller, "scrollTop", { configurable: true, get: () => 0 });

    const firstTileBefore = mount.querySelector<HTMLElement>("[data-tile]")!;
    const widthBefore = Number.parseFloat(firstTileBefore.style.width);
    expect(widthBefore).toBeGreaterThan(0);

    // Pane splits to 600px -> tile widths must update synchronously BEFORE any rAF!
    queuedRafs = [];
    // Call fireResize directly (no act() wrapper) to prove flushSync commits pre-paint!
    scrollerWidth = 600;
    fireResize([{ target: scroller, contentRect: { width: 600, height: 800 } }]);

    const firstTileAfter = mount.querySelector<HTMLElement>("[data-tile]")!;
    expect(Number.parseFloat(firstTileAfter.style.width)).not.toBe(widthBefore);
    expect(queuedRafs).toHaveLength(0);
  });

  test("usePointerMenuPosition repositions synchronously pre-paint on popup/container resize without waiting for rAF", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let popupHeight = 120;
    const anchor = pointerAnchor(200, 740);
    const latestPlace: { current: ReturnType<typeof usePointerMenuPosition> } = { current: null };
    let popupEl: HTMLDivElement | null = null;

    const { useState } = await import("react");
    function Harness() {
      const [popup, setPopup] = useState<HTMLDivElement | null>(null);
      latestPlace.current = usePointerMenuPosition(popup, anchor);
      return (
        <div
          ref={(el) => {
            if (el && !popupEl) {
              popupEl = el;
              el.getBoundingClientRect = () =>
                ({
                  x: 0,
                  y: 0,
                  left: 0,
                  top: 0,
                  width: 220,
                  height: popupHeight,
                  right: 220,
                  bottom: popupHeight,
                  toJSON() {},
                }) as DOMRect;
              setPopup(el);
            }
          }}
        />
      );
    }

    act(() => {
      activeRoot!.render(<Harness />);
    });

    const topBefore = latestPlace.current?.top;
    expect(typeof topBefore).toBe("number");

    // Popup grows taller -> must flip/reposition synchronously BEFORE any rAF!
    queuedRafs = [];
    popupHeight = 240;
    fireResize([{ target: popupEl!, contentRect: { width: 220, height: 240 } }]);

    expect(latestPlace.current?.top).not.toBe(topBefore);
    expect(queuedRafs).toHaveLength(0);
  });

  test("useUiAnchor repositions synchronously pre-paint when anchor resizes without waiting for rAF", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let anchorLeft = 100;
    let triggerEl: HTMLButtonElement | null = null;
    let overlayEl: HTMLDivElement | null = null;

    function Harness() {
      const trigger = useRef<HTMLButtonElement | null>(null);
      const overlay = useRef<HTMLDivElement | null>(null);
      const style = useUiAnchor(trigger, overlay, true, { side: "below" });
      return (
        <>
          <button
            type="button"
            ref={(el) => {
              trigger.current = el;
              triggerEl = el;
              if (el) {
                el.getBoundingClientRect = () =>
                  ({
                    x: anchorLeft,
                    y: 40,
                    left: anchorLeft,
                    top: 40,
                    width: 80,
                    height: 24,
                    right: anchorLeft + 80,
                    bottom: 64,
                    toJSON() {},
                  }) as DOMRect;
              }
            }}
          >
            Open
          </button>
          <div
            ref={(el) => {
              overlay.current = el;
              overlayEl = el;
              if (el) {
                el.getBoundingClientRect = () =>
                  ({
                    x: 0,
                    y: 0,
                    left: 0,
                    top: 0,
                    width: 200,
                    height: 120,
                    right: 200,
                    bottom: 120,
                    toJSON() {},
                  }) as DOMRect;
              }
            }}
            style={style}
          />
        </>
      );
    }

    act(() => {
      activeRoot!.render(<Harness />);
    });

    expect(overlayEl!.style.left).toBe("100px");

    // Pane resize shifts anchor horizontally -> overlay must follow synchronously BEFORE any rAF!
    queuedRafs = [];
    anchorLeft = 260;
    fireResize([{ target: triggerEl!, contentRect: { width: 80, height: 24 } }]);

    expect(overlayEl!.style.left).toBe("260px");
    expect(queuedRafs).toHaveLength(0);
  });
});
