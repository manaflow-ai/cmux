import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, useRef, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { openDeclarations } from "../src/layout/motionContract";
import { MOTION_MS } from "../src/motion/scale.generated";
import { glideComposerFromHeld, holdComposerPlace } from "../src/agent-session/acpmux/composer/composerHandover";
import { captureRowFlip, endRowFlip, playRowFlip } from "../src/agent-session/acpmux/conversation/rowFlip";
import { useFoldMotion } from "../src/agent-session/acpmux/session-info/foldMotion";
import { NOTICE_MORPHING_ATTRIBUTE, useNoticeMorph } from "../src/ui/noticeMorph";
import { teardownDom } from "./support/domTeardown";

type FakeAnimation = {
  cancelled: boolean;
  finished: Promise<void>;
  resolveFinished: () => void;
  onfinish: null | (() => void);
  oncancel: null | (() => void);
  addEventListener: (type: string, fn: () => void) => void;
  removeEventListener: (type: string, fn: () => void) => void;
  dispatch: (type: "finish" | "cancel") => void;
  cancel: () => void;
};

function makeFakeAnimation(): FakeAnimation {
  const listeners = new Map<string, Set<() => void>>();
  let resolveFinished!: () => void;
  const finished = new Promise<void>((resolve) => {
    resolveFinished = resolve;
  });
  const anim: FakeAnimation = {
    cancelled: false,
    finished,
    resolveFinished,
    onfinish: null,
    oncancel: null,
    addEventListener(type, fn) {
      let set = listeners.get(type);
      if (!set) {
        set = new Set();
        listeners.set(type, set);
      }
      set.add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
    dispatch(type) {
      if (type === "finish") anim.onfinish?.();
      if (type === "cancel") anim.oncancel?.();
      for (const fn of Array.from(listeners.get(type) ?? [])) fn();
    },
    cancel() {
      if (anim.cancelled) return;
      anim.cancelled = true;
      anim.dispatch("cancel");
      resolveFinished();
    },
  };
  return anim;
}

describe("Wave 52: hidden-tab WAAPI & layout-read guards in noticeMorph, rowFlip, composerHandover, foldMotion", () => {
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
      HTMLFormElement: win.HTMLFormElement,
      HTMLUListElement: win.HTMLUListElement,
      MutationObserver: win.MutationObserver,
      getComputedStyle: win.getComputedStyle.bind(win),
      Event: win.Event,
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

  test("useNoticeMorph skips hidden getBoundingClientRect/baseline poisoning and cancels active morph on hide", async () => {
    const animations: FakeAnimation[] = [];
    let currentWidth = 120;
    let rectReads = 0;

    let setKey!: (k: string) => void;
    let cardEl: HTMLDivElement | null = null;

    function Toast() {
      const [key, _setKey] = useState("working");
      setKey = _setKey;
      const ref = useRef<HTMLDivElement>(null);
      useNoticeMorph(ref, key);
      return (
        <div
          ref={(el) => {
            ref.current = el;
            cardEl = el;
            if (el) {
              el.getBoundingClientRect = () => {
                rectReads += 1;
                return {
                  width: currentWidth,
                  height: 32,
                  top: 0,
                  left: 0,
                  right: currentWidth,
                  bottom: 32,
                  x: 0,
                  y: 0,
                  toJSON: () => ({}),
                } as DOMRect;
              };
              el.animate = () => {
                const anim = makeFakeAnimation();
                animations.push(anim);
                return anim as unknown as Animation;
              };
            }
          }}
        >
          {key}
        </div>
      );
    }

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    // 1. Hidden mount & hidden key update: zero rect reads, zero animations.
    setHidden(true);
    await act(async () => {
      root!.render(<Toast />);
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    currentWidth = 220;
    await act(async () => {
      setKey("done-hidden");
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    // 2. Return visible: first visible update establishes fresh baseline (no morph from 0x0 or stale width).
    setHidden(false);
    currentWidth = 180;
    await act(async () => {
      setKey("visible-1");
    });
    expect(rectReads).toBe(1);
    expect(animations).toHaveLength(0);

    // 3. Visible transition morphs and sets data-morphing; mid-flight page hide cancels immediately.
    currentWidth = 280;
    await act(async () => {
      setKey("visible-2");
    });
    expect(animations).toHaveLength(1);
    expect(cardEl!.getAttribute(NOTICE_MORPHING_ATTRIBUTE)).toBe("line");

    setHidden(true);
    expect(animations[0]!.cancelled).toBe(true);
    expect(cardEl!.hasAttribute(NOTICE_MORPHING_ATTRIBUTE)).toBe(false);

    // 4. Returning visible after a mid-flight hide does not morph from pre-hide width.
    setHidden(false);
    currentWidth = 140;
    await act(async () => {
      setKey("visible-3");
    });
    expect(animations).toHaveLength(1);
  });

  test("rowFlip skips hidden capture/play and cancels active row animations immediately on page hide", () => {
    const doc = dom.window.document;
    const makeRow = (initialTop: number) => {
      const el = doc.createElement("div");
      doc.body.appendChild(el);
      let top = initialTop;
      let offsetReads = 0;
      let rectReads = 0;
      const moves: FakeAnimation[] = [];
      Object.defineProperty(el, "offsetTop", {
        configurable: true,
        get: () => {
          offsetReads += 1;
          return top;
        },
      });
      el.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          top,
          left: 0,
          right: 100,
          bottom: top + 20,
          width: 100,
          height: 20,
          x: 0,
          y: top,
          toJSON: () => ({}),
        } as DOMRect;
      };
      el.animate = () => {
        const anim = makeFakeAnimation();
        moves.push(anim);
        return anim as unknown as Animation;
      };
      return {
        el,
        moves,
        setTop(next: number) {
          top = next;
        },
        get offsetReads() {
          return offsetReads;
        },
        get rectReads() {
          return rectReads;
        },
      };
    };

    const anchor = makeRow(0);
    const below = makeRow(40);

    // 1. Hidden capture returns undefined with zero layout reads.
    setHidden(true);
    expect(captureRowFlip(anchor.el, [below.el], { now: 0, ms: MOTION_MS.micro, easing: "ease-out" })).toBeUndefined();
    expect(anchor.offsetReads).toBe(0);
    expect(below.offsetReads).toBe(0);

    // 2. Visible capture -> page hides before playRowFlip: playRowFlip aborts without reading layout or animating.
    setHidden(false);
    const flipBeforeHide = captureRowFlip(anchor.el, [below.el], { now: 0, ms: MOTION_MS.micro, easing: "ease-out" })!;
    expect(flipBeforeHide).toBeDefined();
    const readsAfterCapture = below.offsetReads;
    below.setTop(140);
    setHidden(true);
    expect(playRowFlip(flipBeforeHide, 10)).toBe(false);
    expect(below.offsetReads).toBe(readsAfterCapture);
    expect(below.rectReads).toBe(0);
    expect(below.moves).toHaveLength(0);

    // 3. Visible capture & play -> page hides mid-animation: visibility listener cancels running animation & clears rows.
    setHidden(false);
    below.setTop(40);
    const activeFlip = captureRowFlip(anchor.el, [below.el], { now: 0, ms: MOTION_MS.micro, easing: "ease-out" })!;
    below.setTop(160);
    expect(playRowFlip(activeFlip, 10)).toBe(true);
    expect(below.moves).toHaveLength(1);
    expect(below.moves[0]!.cancelled).toBe(false);

    setHidden(true);
    expect(below.moves[0]!.cancelled).toBe(true);
    expect(activeFlip.rows.size).toBe(0);

    // Once cancelled on hide, even after returning visible, playRowFlip returns false.
    setHidden(false);
    expect(playRowFlip(activeFlip, 20)).toBe(false);
    endRowFlip(activeFlip);
  });

  test("composerHandover skips hidden holds/glides and cancels active glides + move declaration on hide", () => {
    const doc = dom.window.document;
    doc.documentElement.style.setProperty("--agent-motion-move", `${MOTION_MS.standard}ms`);

    let ntRectReads = 0;
    const ntBox = doc.createElement("div");
    ntBox.className = "nt-box";
    ntBox.getBoundingClientRect = () => {
      ntRectReads += 1;
      return {
        left: 20,
        top: 100,
        width: 500,
        height: 60,
        right: 520,
        bottom: 160,
        x: 20,
        y: 100,
        toJSON: () => ({}),
      } as DOMRect;
    };
    doc.body.appendChild(ntBox);

    const form = doc.createElement("form");
    const chatCard = doc.createElement("div");
    chatCard.className = "acpmux-composer-box";
    const field = doc.createElement("div");
    field.className = "acpmux-md-root";
    chatCard.appendChild(field);
    form.appendChild(chatCard);
    doc.body.appendChild(form);

    let formRectReads = 0;
    const glides: FakeAnimation[] = [];
    const installAnimate = (el: HTMLElement) => {
      el.animate = () => {
        const anim = makeFakeAnimation();
        glides.push(anim);
        return anim as unknown as Animation;
      };
    };
    installAnimate(form);
    installAnimate(chatCard);
    installAnimate(field);
    form.getBoundingClientRect = () => {
      formRectReads += 1;
      return {
        left: 20,
        top: 460,
        width: 500,
        height: 90,
        right: 520,
        bottom: 550,
        x: 20,
        y: 460,
        toJSON: () => ({}),
      } as DOMRect;
    };
    chatCard.getBoundingClientRect = () => {
      formRectReads += 1;
      return {
        left: 20,
        top: 460,
        width: 500,
        height: 90,
        right: 520,
        bottom: 550,
        x: 20,
        y: 460,
        toJSON: () => ({}),
      } as DOMRect;
    };
    field.getBoundingClientRect = () =>
      ({
        left: 32,
        top: 472,
        width: 476,
        height: 24,
        right: 508,
        bottom: 496,
        x: 32,
        y: 472,
        toJSON: () => ({}),
      }) as DOMRect;

    // 1. Visible hold followed by hidden hold clears stale place without reading layout while hidden.
    holdComposerPlace(doc);
    expect(ntRectReads).toBe(1);
    setHidden(true);
    holdComposerPlace(doc);
    expect(ntRectReads).toBe(1);
    setHidden(false);
    glideComposerFromHeld(form);
    expect(glides).toHaveLength(0);
    expect(formRectReads).toBe(0);

    // 2. Visible hold followed by hidden glide performs zero layout reads or animations.
    holdComposerPlace(doc);
    setHidden(true);
    glideComposerFromHeld(form);
    expect(glides).toHaveLength(0);
    expect(formRectReads).toBe(0);

    // 3. Visible glide declares move; mid-flight page hide cancels every glide and clears move declaration immediately.
    setHidden(false);
    holdComposerPlace(doc);
    glideComposerFromHeld(form);
    expect(glides.length).toBeGreaterThanOrEqual(2);
    expect(openDeclarations().some((d) => d.by === "composer handover glide")).toBe(true);

    setHidden(true);
    expect(glides.every((g) => g.cancelled)).toBe(true);
    expect(openDeclarations().some((d) => d.by === "composer handover glide")).toBe(false);
  });

  test("useFoldMotion skips hidden toggles and cancels active fold + scrollBack cleanly on hide", async () => {
    const animations: FakeAnimation[] = [];
    let offsetReads = 0;
    let closedMeasureCalls = 0;

    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    Object.defineProperty(proto, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        offsetReads += 1;
        return this.children.length * 28;
      },
    });
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };

    let triggerToggle!: (next: boolean) => void;
    let listEl: HTMLUListElement | null = null;
    let latestDrawn = true;

    function FoldList() {
      const [open, setOpen] = useState(true);
      const fold = useFoldMotion<HTMLUListElement>(open, () => {
        closedMeasureCalls += 1;
        return 2 * 28;
      });
      latestDrawn = fold.drawn;
      triggerToggle = (next) => fold.toggle(next, setOpen);
      const rows = fold.drawn ? [1, 2, 3, 4, 5] : [1, 2];
      return (
        <ul
          ref={(el) => {
            fold.ref.current = el;
            listEl = el;
          }}
        >
          {rows.map((row) => (
            <li key={row}>{row}</li>
          ))}
        </ul>
      );
    }

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);
    await act(async () => {
      root!.render(<FoldList />);
    });

    // 1. Toggle while hidden: zero layout reads, zero measureClosed calls, zero animations, instant drawn=false.
    setHidden(true);
    offsetReads = 0;
    closedMeasureCalls = 0;
    await act(async () => {
      triggerToggle(false);
    });
    expect(offsetReads).toBe(0);
    expect(closedMeasureCalls).toBe(0);
    expect(animations).toHaveLength(0);
    expect(latestDrawn).toBe(false);
    expect(listEl!.dataset.folding).toBeUndefined();

    // Re-open while hidden (instant).
    await act(async () => {
      triggerToggle(true);
    });
    expect(animations).toHaveLength(0);
    expect(latestDrawn).toBe(true);

    // 2. Visible close with scrolled list starts fold + scrollBack; mid-flight page hide cancels both,
    // keeps scrollTop at 0 (no stale scroll restore), clears data-folding, and drops closing rows.
    setHidden(false);
    listEl!.scrollTop = 48;
    await act(async () => {
      triggerToggle(false);
    });
    expect(animations).toHaveLength(2); // fold + scrollBack
    expect(listEl!.dataset.folding).toBe("");
    expect(listEl!.scrollTop).toBe(0);
    expect(latestDrawn).toBe(true);

    await act(async () => {
      setHidden(true);
    });
    expect(animations[0]!.cancelled).toBe(true);
    expect(animations[1]!.cancelled).toBe(true);
    expect(listEl!.scrollTop).toBe(0);
    expect(listEl!.dataset.folding).toBeUndefined();
    expect(latestDrawn).toBe(false);
  });
});
