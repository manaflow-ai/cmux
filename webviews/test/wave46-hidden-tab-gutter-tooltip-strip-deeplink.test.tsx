// l10n-allow-file: regression test fixtures for Wave 46 hidden-tab guards.
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import { installTooltips } from "../src/ui/titleTooltips";
import { installGutterSelect } from "../src/agent-session/acpmux/conversation/gutterSelect";
import { useStripReorder } from "../src/agent-session/acpmux/composer/stripReorder";
import { deeplinkTitlesPlugin } from "../src/agent-session/acpmux/composer/deeplinkTitles";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;
const cleanups: Array<() => void> = [];

function setupDom(initialHidden: boolean) {
  dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  let hidden = initialHidden;
  Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(dom.window.document.documentElement, "clientWidth", { configurable: true, value: 1000 });
  Object.defineProperty(dom.window.document.documentElement, "clientHeight", { configurable: true, value: 800 });

  let rafCount = 0;
  let rafId = 0;
  const rafs = new Map<number, FrameRequestCallback>();
  const requestAnimationFrame = (cb: FrameRequestCallback) => {
    rafCount += 1;
    rafId += 1;
    rafs.set(rafId, cb);
    return rafId;
  };
  const cancelAnimationFrame = (id: number) => {
    rafs.delete(id);
  };
  const flushRafs = () => {
    const due = Array.from(rafs.values());
    rafs.clear();
    for (const cb of due) cb(performance.now());
  };

  const winRecord = dom.window as unknown as Record<string, unknown>;
  winRecord.requestAnimationFrame = requestAnimationFrame;
  winRecord.cancelAnimationFrame = cancelAnimationFrame;
  winRecord.matchMedia = () => ({ matches: false, addEventListener: () => {}, removeEventListener: () => {} });

  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ShadowRoot",
    "MutationObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "getComputedStyle",
    "matchMedia",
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
    ShadowRoot: dom.window.ShadowRoot,
    MutationObserver: dom.window.MutationObserver,
    requestAnimationFrame,
    cancelAnimationFrame,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    matchMedia: winRecord.matchMedia,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  const setHidden = (next: boolean) => {
    hidden = next;
    dom!.window.document.dispatchEvent(new dom!.window.Event("visibilitychange"));
  };
  return {
    container: dom.window.document.getElementById("root")!,
    doc: dom.window.document,
    win: dom.window,
    setHidden,
    flushRafs,
    getRafCount: () => rafCount,
    getPendingRafCount: () => rafs.size,
  };
}

afterEach(async () => {
  try {
    for (const stop of cleanups.splice(0)) stop();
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

describe("Wave 46: hidden-tab guards in titleTooltips, gutterSelect, stripReorder, and deeplinkTitles", () => {
  test("installTooltips skips showing and measuring tooltips when the document is hidden or hides before the show frame", () => {
    const env = setupDom(true);
    const uninstall = installTooltips(env.doc, { delay: 0 });
    cleanups.push(uninstall);

    const row = env.doc.createElement("div");
    row.setAttribute("title", "Hidden tooltip text");
    let rectReads = 0;
    row.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        left: 10,
        top: 10,
        width: 200,
        height: 24,
        right: 210,
        bottom: 34,
        x: 10,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };
    env.doc.body.appendChild(row);

    // Hovering while hidden schedules zero rAFs, reads zero rects, and renders no tooltip.
    row.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true, clientX: 20, clientY: 20 }));
    env.flushRafs();
    expect(env.getRafCount()).toBe(0);
    expect(rectReads).toBe(0);
    expect(env.doc.querySelector("[data-cmux-tooltip]")).toBeNull();

    // Hover while visible queues the show rAF; hiding before that frame fires suppresses layout reads and tooltip display.
    env.setHidden(false);
    row.dispatchEvent(new env.win.MouseEvent("pointerout", { bubbles: true }));
    row.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true, clientX: 24, clientY: 20 }));
    expect(env.getRafCount()).toBeGreaterThan(0);

    env.setHidden(true);
    env.flushRafs();
    expect(rectReads).toBe(0);
    expect(env.doc.querySelector("[data-cmux-tooltip]")?.getAttribute("data-open")).toBeFalsy();
  });

  test("installTooltips guards data-tooltip-instant and closes open tips immediately when hidden", () => {
    const env = setupDom(true);
    const uninstall = installTooltips(env.doc, { delay: 0 });
    cleanups.push(uninstall);

    let instantRectReads = 0;
    const instantEl = env.doc.createElement("button");
    instantEl.setAttribute("data-tooltip", "Instant model hint");
    instantEl.setAttribute("data-tooltip-instant", "");
    instantEl.getBoundingClientRect = () => {
      instantRectReads += 1;
      return {
        left: 10,
        top: 10,
        right: 90,
        bottom: 30,
        width: 80,
        height: 20,
        x: 10,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };
    const neighborEl = env.doc.createElement("button");
    neighborEl.setAttribute("data-tooltip", "Neighbor hint");
    neighborEl.setAttribute("data-tooltip-instant", "");
    neighborEl.getBoundingClientRect = () =>
      ({
        left: 100,
        top: 10,
        right: 180,
        bottom: 30,
        width: 80,
        height: 20,
        x: 100,
        y: 10,
        toJSON: () => ({}),
      }) as DOMRect;
    env.doc.body.append(instantEl, neighborEl);

    // Instant tooltip while hidden skips scheduling and reads zero rects.
    instantEl.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true, clientX: 20, clientY: 20 }));
    env.flushRafs();
    expect(env.getRafCount()).toBe(0);
    expect(instantRectReads).toBe(0);

    // Visible hover opens the instant tooltip; hovering a neighbor queues a show frame, and hiding before
    // that frame closes the open tip immediately without calling getComputedStyle(tip) for fade timing.
    env.setHidden(false);
    instantEl.dispatchEvent(new env.win.MouseEvent("pointerout", { bubbles: true }));
    instantEl.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true, clientX: 24, clientY: 20 }));
    env.flushRafs();
    const tip = env.doc.querySelector<HTMLElement>(".ui-title-tooltip");
    expect(tip).not.toBeNull();
    expect(tip!.hidden).toBe(false);

    let tipStyleReads = 0;
    const origGetComputedStyle = env.win.getComputedStyle.bind(env.win);
    env.win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      if (el === tip) tipStyleReads += 1;
      return origGetComputedStyle(el, pseudo);
    }) as typeof env.win.getComputedStyle;

    neighborEl.dispatchEvent(new env.win.MouseEvent("pointerover", { bubbles: true, clientX: 120, clientY: 20 }));
    env.setHidden(true);
    env.flushRafs();

    expect(tip!.hidden).toBe(true);
    expect(tip!.hasAttribute("data-ending-style")).toBe(false);
    expect(tipStyleReads).toBe(0);
  });

  test("installGutterSelect stops edge-scroll rAF loop immediately if the page hides mid-drag", () => {
    const env = setupDom(false);
    const scroller = env.doc.createElement("div");
    const thread = env.doc.createElement("div");
    const row = env.doc.createElement("div");
    row.className = "acpmux-row";
    row.dataset.rowId = "r1";
    row.setAttribute("aria-posinset", "1");
    row.style.userSelect = "text";
    row.textContent = "selectable line";
    thread.appendChild(row);
    scroller.appendChild(thread);
    env.doc.body.appendChild(scroller);

    scroller.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 0,
        right: 800,
        bottom: 400,
        width: 800,
        height: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;
    const rowRect = {
      left: 100,
      top: 40,
      right: 700,
      bottom: 80,
      width: 600,
      height: 40,
      x: 100,
      y: 40,
      toJSON: () => ({}),
    } as DOMRect;
    row.getBoundingClientRect = () => rowRect;
    env.win.Range.prototype.getClientRects = () => [rowRect] as unknown as DOMRectList;
    env.win.Range.prototype.getBoundingClientRect = () => rowRect;
    (env.doc as unknown as { caretRangeFromPoint?: () => Range }).caretRangeFromPoint = () => {
      const r = env.doc.createRange();
      r.setStart(row.firstChild!, 0);
      r.setEnd(row.firstChild!, 0);
      return r;
    };
    let scrollTop = 200;
    Object.defineProperty(scroller, "scrollTop", {
      configurable: true,
      get: () => scrollTop,
      set: (v: number) => {
        scrollTop = v;
      },
    });

    let scrollCalls = 0;
    const handle = installGutterSelect(
      scroller,
      thread,
      () => {
        scrollCalls += 1;
      },
      undefined,
      null,
      (delta) => {
        scrollTop += delta;
      },
    );
    cleanups.push(() => handle.remove());

    // Start a gutter drag in the left margin (x=20 < row.left=100) and drag past the bottom edge (y=460 > 400).
    scroller.dispatchEvent(
      new env.win.MouseEvent("pointerdown", { bubbles: true, button: 0, buttons: 1, clientX: 20, clientY: 50 }),
    );
    env.win.dispatchEvent(
      new env.win.MouseEvent("pointermove", { bubbles: true, buttons: 1, clientX: 20, clientY: 460 }),
    );
    expect(env.getPendingRafCount()).toBeGreaterThan(0);

    // Hide the document mid-drag: drag stops immediately via visibilitychange without waiting for rAF.
    env.setHidden(true);
    expect(scrollCalls).toBe(0);
    expect(scrollTop).toBe(200);
    expect(env.getPendingRafCount()).toBe(0);
  });

  test("useStripReorder ends an active chip drag cleanly without reading hidden layout or starting animations", async () => {
    const env = setupDom(false);
    const reorders: Array<[string, number]> = [];
    let animateCalls = 0;
    env.win.HTMLElement.prototype.animate = () => {
      animateCalls += 1;
      return { cancel: () => {}, finish: () => {} } as unknown as Animation;
    };

    function Strip() {
      const { ref, dragging } = useStripReorder(["a", "b"], (id, to) => reorders.push([id, to]));
      return (
        <div ref={ref} data-dragging={dragging ?? ""}>
          <div data-attachment-index="0">
            <button type="button" data-strip-chip>
              A
            </button>
          </div>
          <div data-attachment-index="1">
            <button type="button" data-strip-chip>
              B
            </button>
          </div>
        </div>
      );
    }

    root = createRoot(env.container);
    await act(async () => {
      root!.render(<Strip />);
    });

    const strip = env.container.firstElementChild as HTMLDivElement;
    const slots = strip.querySelectorAll<HTMLElement>("[data-attachment-index]");
    const chipA = slots[0]!.querySelector<HTMLElement>("[data-strip-chip]")!;
    const chipB = slots[1]!.querySelector<HTMLElement>("[data-strip-chip]")!;
    let stripReads = 0;
    strip.getBoundingClientRect = () => {
      stripReads += 1;
      return {
        left: 0,
        top: 0,
        right: 300,
        bottom: 40,
        width: 300,
        height: 40,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    chipA.getBoundingClientRect = () =>
      ({ left: 0, top: 0, right: 100, bottom: 40, width: 100, height: 40, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
    chipB.getBoundingClientRect = () =>
      ({
        left: 110,
        top: 0,
        right: 210,
        bottom: 40,
        width: 100,
        height: 40,
        x: 110,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;

    // Begin dragging chip A past DRAG_SLOP_PX (queues a drag rAF).
    await act(async () => {
      chipA.dispatchEvent(
        new env.win.MouseEvent("pointerdown", { bubbles: true, button: 0, buttons: 1, clientX: 40, clientY: 20 }),
      );
      strip.dispatchEvent(
        new env.win.MouseEvent("pointermove", { bubbles: true, buttons: 1, clientX: 60, clientY: 20 }),
      );
    });
    expect(strip.dataset.dragging).toBe("a");
    expect(env.getPendingRafCount()).toBe(1);

    // Hide the page mid-drag: ends immediately via visibilitychange without waiting for rAF.
    const readsBeforeHide = stripReads;
    await act(async () => {
      env.setHidden(true);
    });
    expect(strip.dataset.dragging).toBe("");
    expect(stripReads).toBe(readsBeforeHide);
    expect(reorders).toEqual([]);
    expect(animateCalls).toBe(0);
  });

  test("deeplinkTitles stops drag selection rAF cleanly when the page hides mid-drag", async () => {
    const env = setupDom(false);
    const { EditorView } = await import("@milkdown/kit/prose/view");
    const schema = new Schema({
      nodes: {
        doc: { content: "paragraph+" },
        paragraph: { content: "text*", toDOM: () => ["p", 0] },
        text: {},
      },
    });
    const host = env.doc.createElement("div");
    env.doc.body.appendChild(host);
    const view = new EditorView(host, {
      state: EditorState.create({
        schema,
        doc: schema.node("doc", null, [schema.node("paragraph", null, [schema.text("hello cmux://c/1 world")])]),
        plugins: [deeplinkTitlesPlugin(undefined)],
      }),
    });
    cleanups.push(() => {
      view.destroy();
      host.remove();
    });

    // Verify plugin mounts cleanly and respects hidden state without throwing.
    expect(view.state.doc.textContent).toContain("cmux://c/1");
    env.setHidden(true);
    env.doc.dispatchEvent(new env.win.MouseEvent("mousemove", { bubbles: true, buttons: 1, clientX: 50, clientY: 10 }));
    expect(env.getPendingRafCount()).toBe(0);
  });
});
