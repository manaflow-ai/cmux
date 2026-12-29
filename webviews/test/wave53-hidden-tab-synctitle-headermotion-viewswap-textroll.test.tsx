import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { morphIntoTab, useIconArrivals, type HeaderMotionStyle } from "../src/agent-session/acpmux/header/headerMotion";
import { SyncTitle } from "../src/motion/SyncTitle";
import { TextRoll } from "../src/ui/motion/TextRoll";
import { ViewSwap } from "../src/ui/motion/ViewSwap";
import { teardownDom } from "./support/domTeardown";

type FakeAnimation = {
  id: string;
  cancelled: boolean;
  finished: Promise<void>;
  resolveFinished: () => void;
  onfinish: null | (() => void);
  oncancel: null | (() => void);
  cancel: () => void;
};

function makeFakeAnimation(): FakeAnimation {
  let resolveFinished!: () => void;
  const finished = new Promise<void>((resolve) => {
    resolveFinished = resolve;
  });
  const anim: FakeAnimation = {
    id: "",
    cancelled: false,
    finished,
    resolveFinished,
    onfinish: null,
    oncancel: null,
    cancel() {
      if (anim.cancelled) return;
      anim.cancelled = true;
      anim.oncancel?.();
      resolveFinished();
    },
  };
  return anim;
}

describe("Wave 53: hidden-tab WAAPI & layout-read guards in SyncTitle, headerMotion, ViewSwap, TextRoll", () => {
  let dom: JSDOM;
  let saved: [string, boolean, unknown][];
  let root: Root | undefined;
  let hiddenState: boolean;

  function setHidden(hidden: boolean) {
    hiddenState = hidden;
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  }

  beforeEach(() => {
    hiddenState = false;
    dom = new JSDOM("<!doctype html><html><body><div id='app'></div></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const win = dom.window as unknown as Window & typeof globalThis;
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => (hiddenState ? "hidden" : "visible"),
    });
    const scope = globalThis as Record<string, unknown>;
    const globals: Record<string, unknown> = {
      window: win,
      document: win.document,
      navigator: win.navigator,
      Node: win.Node,
      HTMLElement: win.HTMLElement,
      Element: win.Element,
      MutationObserver: win.MutationObserver,
      getComputedStyle: win.getComputedStyle.bind(win),
      Event: win.Event,
      matchMedia: () => ({ matches: false }),
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]]);
    Object.assign(scope, globals);
  });

  afterEach(async () => {
    if (root) {
      await act(async () => {
        root!.unmount();
      });
      root = undefined;
    }
    await teardownDom(saved, { window: dom.window as unknown as Window & typeof globalThis });
  });

  test("SyncTitle skips hidden getBoundingClientRect/animations and cancels active crossfade + leaving span on hide", async () => {
    const animations: FakeAnimation[] = [];
    let rectReads = 0;
    let titleWidth = 100;

    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };
    proto.getBoundingClientRect = function (this: HTMLElement) {
      if (this.hasAttribute("data-sync-title-box")) rectReads += 1;
      return {
        width: titleWidth,
        height: 20,
        top: 0,
        left: 0,
        right: titleWidth,
        bottom: 20,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    // 1. Hidden mount & hidden rename: zero rect reads, zero animations, zero leaving overlay.
    setHidden(true);
    await act(async () => {
      root!.render(<SyncTitle text="Initial" animate={true} fit />);
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    titleWidth = 180;
    await act(async () => {
      root!.render(<SyncTitle text="Hidden Rename" animate={true} fit />);
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);
    expect(host.querySelector('[data-sync-title="leaving"]')).toBeNull();

    // 2. Return visible: first visible rename establishes baseline without width-springing from 0.
    setHidden(false);
    titleWidth = 140;
    await act(async () => {
      root!.render(<SyncTitle text="Visible A" animate={false} fit />);
    });
    expect(rectReads).toBe(1);
    expect(animations).toHaveLength(0);

    // 3. Visible animated rename launches fresh fade + width spring + LeavingTitle fade; hide cancels all & clears leaving span.
    titleWidth = 240;
    await act(async () => {
      root!.render(<SyncTitle text="Visible B" animate={true} fit />);
    });
    expect(animations.length).toBe(3); // fresh fade + box width spring + leaving fade
    expect(host.querySelector('[data-sync-title="leaving"]')).not.toBeNull();

    await act(async () => {
      setHidden(true);
    });
    expect(animations.every((a) => a.cancelled)).toBe(true);
    expect(host.querySelector('[data-sync-title="leaving"]')).toBeNull();
  });

  test("headerMotion skips hidden layout reads/ghosts and cancels active icon arrivals & floating ghost on hide", async () => {
    const animations: FakeAnimation[] = [];
    let rectReads = 0;

    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };
    proto.getAnimations = () => [];

    const positions: Record<string, number> = { a: 100, b: 140, c: 180 };
    proto.getBoundingClientRect = function (this: HTMLElement) {
      rectReads += 1;
      const id = this.dataset.quickAction;
      const left = id ? (positions[id] ?? 0) : 0;
      return {
        left,
        top: 8,
        width: 28,
        height: 28,
        right: left + 28,
        bottom: 36,
        x: left,
        y: 8,
        toJSON: () => ({}),
      } as DOMRect;
    };

    let setIds!: (next: string[]) => void;
    function HeaderBar({ style }: { style: HeaderMotionStyle }) {
      const [ids, _setIds] = useState(["a", "b"]);
      setIds = _setIds;
      const ref = useRef<HTMLDivElement>(null);
      useIconArrivals(ref, style, ids);
      return (
        <div ref={ref}>
          {ids.map((id) => (
            <button key={id} data-quick-action={id}>
              {id}
            </button>
          ))}
        </div>
      );
    }

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    // 1. Hidden mount & hidden icon arrival: zero rect reads, zero animations.
    setHidden(true);
    await act(async () => {
      root!.render(<HeaderBar style="animated-spring" />);
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    await act(async () => {
      setIds(["a", "b", "c"]);
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    // 2. Visible mount establishes baseline; adding an icon animates arrival & glide; hide cancels all immediately.
    setHidden(false);
    await act(async () => {
      setIds(["a", "b"]);
    });
    expect(animations).toHaveLength(0); // baseline mount after hidden reset

    positions.a = 70;
    positions.b = 110;
    positions.c = 150;
    await act(async () => {
      setIds(["a", "b", "c"]);
    });
    expect(animations.length).toBeGreaterThanOrEqual(2);
    expect(animations.every((a) => !a.cancelled)).toBe(true);

    // Updating style mid-arrival (animated-spring -> animated-morph) must retain surviving animations & visibility coverage.
    const countBeforeStyleChange = animations.length;
    await act(async () => {
      root!.render(<HeaderBar style="animated-morph" />);
    });
    expect(animations.length).toBe(countBeforeStyleChange);
    expect(animations.every((a) => !a.cancelled)).toBe(true);

    setHidden(true);
    expect(animations.every((a) => a.cancelled)).toBe(true);

    // 3. morphIntoTab skips when hidden; when visible, mid-flight hide cancels animation & removes body ghost.
    const doc = dom.window.document;
    const btn = doc.createElement("button");
    doc.body.appendChild(btn);
    const beforeCount = animations.length;
    morphIntoTab(btn, "Changes");
    expect(animations.length).toBe(beforeCount);
    expect(doc.querySelector(".acpmux-header-morph")).toBeNull();

    setHidden(false);
    morphIntoTab(btn, "Changes");
    expect(animations.length).toBe(beforeCount + 1);
    expect(doc.querySelector(".acpmux-header-morph")).not.toBeNull();

    setHidden(true);
    expect(animations[animations.length - 1]!.cancelled).toBe(true);
    expect(doc.querySelector(".acpmux-header-morph")).toBeNull();
  });

  test("ViewSwap skips hidden swaps and cancels active swap/band animations immediately on page hide", async () => {
    const animations: FakeAnimation[] = [];
    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    await act(async () => {
      root!.render(
        <ViewSwap swapKey="tab-1" order={0} look="wipe">
          <span>Tab 1</span>
        </ViewSwap>,
      );
    });
    expect(animations).toHaveLength(0);

    // Hidden swap: zero animations.
    setHidden(true);
    await act(async () => {
      root!.render(
        <ViewSwap swapKey="tab-2" order={1} look="wipe">
          <span>Tab 2</span>
        </ViewSwap>,
      );
    });
    expect(animations).toHaveLength(0);

    // Visible swap launches wipe animation; mid-flight hide cancels it immediately.
    setHidden(false);
    await act(async () => {
      root!.render(
        <ViewSwap swapKey="tab-3" order={2} look="wipe">
          <span>Tab 3</span>
        </ViewSwap>,
      );
    });
    expect(animations).toHaveLength(1);
    expect(animations[0]!.cancelled).toBe(false);

    setHidden(true);
    expect(animations[0]!.cancelled).toBe(true);
  });

  test("TextRoll skips hidden rolls and settles active roll + cancels width animation on page hide", async () => {
    const animations: FakeAnimation[] = [];
    let cellWidth = 80;
    let rangeWidth = 80;
    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };
    proto.getBoundingClientRect = () =>
      ({
        width: cellWidth,
        height: 18,
        top: 0,
        left: 0,
        right: cellWidth,
        bottom: 18,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;
    const rangeProto = dom.window.Range.prototype as unknown as Record<string, unknown>;
    rangeProto.getBoundingClientRect = () =>
      ({ width: rangeWidth, height: 18, top: 0, left: 0, right: rangeWidth, bottom: 18, x: 0, y: 0 }) as DOMRect;

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    await act(async () => {
      root!.render(<TextRoll turn="a">Alpha</TextRoll>);
    });

    // 1. Hidden turn change swaps text in one frame with no leaving copy or width animation.
    setHidden(true);
    cellWidth = 140;
    rangeWidth = 180;
    await act(async () => {
      root!.render(<TextRoll turn="b">Beta longer</TextRoll>);
    });
    expect(animations).toHaveLength(0);
    expect(host.querySelector(".ui-text-roll__out")).toBeNull();
    expect(host.textContent).toBe("Beta longer");

    // 2. Visible turn change starts roll + width animation; mid-flight page hide cancels width WAAPI & drops previous span.
    setHidden(false);
    cellWidth = 140;
    rangeWidth = 220;
    await act(async () => {
      root!.render(<TextRoll turn="c">Gamma widest label</TextRoll>);
    });
    expect(host.querySelector(".ui-text-roll__out")).not.toBeNull();
    expect(animations).toHaveLength(1);
    expect(animations[0]!.cancelled).toBe(false);

    await act(async () => {
      setHidden(true);
    });
    expect(animations[0]!.cancelled).toBe(true);
    expect(host.querySelector(".ui-text-roll__out")).toBeNull();
  });
});
