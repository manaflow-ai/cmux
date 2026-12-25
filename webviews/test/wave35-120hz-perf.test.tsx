// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 35 120Hz frame-time & allocation regression tests covering:
// - Shared ResizeObserver hub consolidation across fieldGrowth, useListMotion, reportOverlays,
//   uiPointer/overlay, chatSnapshot/swapDiff, pages/home-channels/panes, and mountChromePage
// - fieldGrowth tile-before-field ordering in shared batch deliveries and re-attached tile tracking
// - reportOverlays allocation-free numeric rect equality (0 JSON.stringify calls per rAF)
// - blockwiseMarkdown zero-JSON.stringify fast path for empty hardbreak.attrs
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import type { FieldGrowthEvent } from "../src/agent-session/acpmux/composer/fieldGrowthEvent";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

let dom: JSDOM;
let win: JSDOM["window"];
let saved: Array<readonly [string, boolean, unknown]>;
let activeRoot: Root | undefined;

let nextFrameId = 1;
const queuedFrames = new Map<number, FrameRequestCallback>();

function flushFrames(): number {
  const batch = [...queuedFrames.entries()];
  queuedFrames.clear();
  for (const [, cb] of batch) cb(16);
  return batch.length;
}

interface CountingROInstance {
  readonly observed: Set<Element>;
  readonly callback: ResizeObserverCallback;
  disconnected: boolean;
  fire(entries: ResizeObserverEntry[]): void;
}

function installCountingResizeObserver() {
  const active: CountingROInstance[] = [];
  class TestResizeObserver {
    readonly observed = new Set<Element>();
    readonly callback: ResizeObserverCallback;
    disconnected = false;

    constructor(callback: ResizeObserverCallback) {
      this.callback = callback;
      active.push(this);
    }

    observe(target: Element) {
      this.observed.add(target);
    }

    unobserve(target: Element) {
      this.observed.delete(target);
    }

    disconnect() {
      this.disconnected = true;
      this.observed.clear();
    }

    fire(entries: ResizeObserverEntry[]) {
      this.callback(entries, this as unknown as ResizeObserver);
    }
  }
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: TestResizeObserver });
  scope.ResizeObserver = TestResizeObserver;
  return {
    ctor: TestResizeObserver as unknown as typeof ResizeObserver,
    active,
    get instances() {
      return active.length;
    },
  };
}

function makeResizeEntry(target: Element, width: number, height: number): ResizeObserverEntry {
  return {
    target,
    contentRect: {
      x: 0,
      y: 0,
      width,
      height,
      top: 0,
      right: width,
      bottom: height,
      left: 0,
      toJSON: () => ({}),
    } as DOMRectReadOnly,
    borderBoxSize: [{ inlineSize: width, blockSize: height }],
    contentBoxSize: [{ inlineSize: width, blockSize: height }],
    devicePixelContentBoxSize: [{ inlineSize: width, blockSize: height }],
  };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  win = dom.window;
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [win.Range.prototype, win.Element.prototype] as unknown as Array<Record<string, unknown>>) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  const elProto = win.Element.prototype as unknown as Record<string, unknown>;
  elProto.scrollIntoView ??= () => {};
  elProto.getAnimations ??= () => [];

  const raf = (cb: FrameRequestCallback) => {
    const id = nextFrameId++;
    queuedFrames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    queuedFrames.delete(id);
  };
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, value: raf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, value: caf });

  const DefaultRO = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: DefaultRO });

  const domKeys = [
    "customElements",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLButtonElement",
    "Element",
    "Node",
    "Text",
    "Event",
    "CustomEvent",
    "MouseEvent",
    "KeyboardEvent",
    "FocusEvent",
    "Range",
    "MutationObserver",
    "DOMRect",
    "DOMRectReadOnly",
  ] as const;
  const globals: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    ResizeObserver: DefaultRO,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
  };
  for (const key of domKeys) {
    const val = (win as unknown as Record<string, unknown>)[key];
    if (val !== undefined) globals[key] = val;
  }
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
});

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = undefined;
  }
  queuedFrames.clear();
  win.document.body.innerHTML = "<div id=root></div>";
});

afterAll(async () => {
  await teardownDom(saved, { window: win });
});

describe("Wave 35 120Hz perf & allocation regressions", () => {
  test("all 7 Wave 35 ResizeObserver surfaces share 1 native hub and release every target on cleanup", async () => {
    const ro = installCountingResizeObserver();
    const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");
    const { reportOverlays } = await import("../src/agent-session/acpmux/session-info/native/overlays");
    const { createOverlay } = await import("../src/agent-session/acpmux/uiPointer/overlay");
    const { noteSwap } = await import("../src/agent-session/acpmux/chatSnapshot/swapDiff");
    const { useListMotion } = await import("../src/agent-session/acpmux/newtab/listMotion");
    const { useNarrow } = await import("../src/pages/home-channels/panes");
    const { mountChromePage } = await import("../src/browser-chrome/page-info/mountChromePage");
    const { fieldGrowth } = await import("../src/agent-session/acpmux/composer/fieldGrowth");
    const { EditorView } = await import("@milkdown/kit/prose/view");

    // Capture noteSwap cleanup timer so we can invoke it deterministically with zero wait.
    const savedSetTimeout = win.setTimeout;
    const swapCleanups: Array<() => void> = [];
    Object.defineProperty(win, "setTimeout", {
      configurable: true,
      value: (fn: () => void) => {
        swapCleanups.push(fn);
        return swapCleanups.length;
      },
    });

    let stopOverlays: (() => void) | undefined;
    let pointerOverlay: ReturnType<typeof createOverlay> | undefined;
    let stopChromePage: (() => void) | undefined;
    let editorView: InstanceType<typeof EditorView> | undefined;

    try {
      // 1. reportOverlays
      const popup = win.document.createElement("div");
      popup.className = "ui-popup";
      popup.getBoundingClientRect = () =>
        ({
          left: 10,
          top: 20,
          right: 110,
          bottom: 80,
          width: 100,
          height: 60,
          x: 10,
          y: 20,
          toJSON: () => ({}),
        }) as DOMRect;
      win.document.body.appendChild(popup);
      stopOverlays = reportOverlays(win.document, () => {});

      // 2. uiPointer/overlay
      const pointerTarget = win.document.createElement("button");
      pointerTarget.textContent = "Inspect";
      pointerTarget.getBoundingClientRect = () =>
        ({
          left: 20,
          top: 20,
          right: 120,
          bottom: 50,
          width: 100,
          height: 30,
          x: 20,
          y: 20,
          toJSON: () => ({}),
        }) as DOMRect;
      win.document.body.appendChild(pointerTarget);
      pointerOverlay = createOverlay(win.document, { density: "card", placement: "above" });
      pointerOverlay.show(pointerTarget, { x: 40, y: 35 });

      // 3. chatSnapshot/swapDiff
      const copyNode = win.document.createElement("div");
      const liveNode = win.document.createElement("div");
      const dockNode = win.document.createElement("div");
      dockNode.className = "acpmux-dock";
      liveNode.appendChild(dockNode);
      win.document.body.append(copyNode, liveNode);
      noteSwap(copyNode, liveNode, win as unknown as Window);

      // 4 & 5. useListMotion + useNarrow
      function Harness() {
        const listRef = useRef<HTMLDivElement | null>(null);
        const paneRef = useRef<HTMLDivElement | null>(null);
        useListMotion(listRef, ".row", ["a", "b"]);
        const narrow = useNarrow(paneRef);
        return createElement(
          "div",
          null,
          createElement(
            "div",
            { ref: listRef },
            createElement("div", { className: "row" }, "a"),
            createElement("div", { className: "row" }, "b"),
          ),
          createElement("div", { ref: paneRef, "data-narrow": String(narrow) }),
        );
      }
      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      act(() => {
        activeRoot!.render(createElement(Harness));
      });

      // 6. mountChromePage
      const chromeRoot = win.document.createElement("div");
      win.document.body.appendChild(chromeRoot);
      const fakeClient = {
        call: async () => undefined,
        subscribe: async () => () => {},
      };
      act(() => {
        stopChromePage = mountChromePage(chromeRoot, fakeClient as never, {
          page: "page-info",
          render: () => createElement("span", null, "ok"),
        });
      });

      // 7. fieldGrowth (composer)
      const field = win.document.createElement("div");
      field.className = "acpmux-md-field";
      win.document.body.appendChild(field);
      const schema = new Schema({
        nodes: {
          doc: { content: "paragraph+" },
          paragraph: { content: "text*", toDOM: () => ["p", 0] },
          text: {},
        },
      });
      editorView = new EditorView(field, {
        state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
      });

      // Before Wave 35: 8+ separate native ResizeObservers (2 in fieldGrowth + 1 each in the other 6).
      // After Wave 35: all 7 surfaces share 1 native ResizeObserver hub.
      expect(ro.instances).toBe(1);
      expect(sharedResizeObserverTargetCount(ro.ctor)).toBeGreaterThanOrEqual(7);
    } finally {
      editorView?.destroy();
      if (stopChromePage) {
        act(() => {
          stopChromePage!();
        });
      }
      if (activeRoot) {
        act(() => {
          activeRoot!.unmount();
        });
        activeRoot = undefined;
      }
      for (const fn of swapCleanups) fn();
      pointerOverlay?.remove();
      stopOverlays?.();
      Object.defineProperty(win, "setTimeout", { configurable: true, value: savedSetTimeout });
    }

    expect(sharedResizeObserverTargetCount(ro.ctor)).toBe(0);
    expect(ro.active[0]?.disconnected).toBe(true);
  });

  test("reportOverlays skips JSON.stringify on every frame while accurately posting changes", async () => {
    const ro = installCountingResizeObserver();
    const { reportOverlays } = await import("../src/agent-session/acpmux/session-info/native/overlays");

    let left = 40;
    const popup = win.document.createElement("div");
    popup.className = "ui-popup";
    popup.getBoundingClientRect = () =>
      ({
        left,
        top: 100,
        right: left + 200,
        bottom: 220,
        width: 200,
        height: 120,
        x: left,
        y: 100,
        toJSON: () => ({}),
      }) as DOMRect;
    win.document.body.appendChild(popup);

    const posted: Array<Array<{ left: number; right: number }>> = [];
    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;

    let stop: (() => void) | undefined;
    try {
      stop = reportOverlays(win.document, (rects) => {
        posted.push(rects.map((r) => ({ left: r.left, right: r.right })));
      });

      // Flush through settle frames while stationary.
      for (let i = 0; i < 6; i += 1) flushFrames();
      expect(posted.length).toBe(1);
      expect(posted[0]).toEqual([{ left: 40, right: 240 }]);

      // Move the overlay and notify the shared ResizeObserver hub.
      left = 80;
      ro.active[0]!.fire([makeResizeEntry(popup, 200, 120)]);
      for (let i = 0; i < 6; i += 1) flushFrames();
      expect(posted.length).toBe(2);
      expect(posted[1]).toEqual([{ left: 80, right: 280 }]);

      // Stop clears with an empty list.
      stop();
      stop = undefined;
      expect(posted.length).toBe(3);
      expect(posted[2]).toEqual([]);

      // Zero JSON.stringify allocations across the entire overlay lifecycle.
      expect(stringifyCalls).toBe(0);
    } finally {
      stop?.();
      JSON.stringify = origStringify;
    }
  });

  test("fieldGrowth processes tile before field in the same shared batch and re-observes re-attached tiles", async () => {
    const ro = installCountingResizeObserver();
    const { fieldGrowth } = await import("../src/agent-session/acpmux/composer/fieldGrowth");
    const { FIELD_GROWTH_EVENT } = await import("../src/agent-session/acpmux/composer/fieldGrowthEvent");
    const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");
    const { EditorView } = await import("@milkdown/kit/prose/view");

    const schema = new Schema({
      nodes: {
        doc: { content: "paragraph+" },
        paragraph: { content: "text*", toDOM: () => ["p", 0] },
        text: {},
      },
    });

    const field = win.document.createElement("div");
    field.className = "acpmux-md-field";
    field.style.cssText = "height:48px;line-height:20px;box-sizing:border-box";
    win.document.body.appendChild(field);

    let fieldHeight = 48;
    field.getBoundingClientRect = () => new win.DOMRect(0, 0, 600, fieldHeight);
    Object.defineProperties(field, {
      clientHeight: { get: () => fieldHeight },
      scrollHeight: { get: () => fieldHeight },
    });
    let lastKeyframes: Keyframe[] = [];
    field.animate = (keyframes) => {
      lastKeyframes = keyframes as Keyframe[];
      const events = new win.EventTarget();
      return Object.assign(events, {
        startTime: 0,
        cancel: () => queueMicrotask(() => events.dispatchEvent(new win.Event("cancel"))),
      }) as unknown as Animation;
    };

    const growthEvents: Array<{ to: number; duration: number }> = [];
    field.addEventListener(FIELD_GROWTH_EVENT, (event) => {
      const { detail } = event as FieldGrowthEvent;
      growthEvents.push({ to: detail.to, duration: detail.duration });
    });

    const view = new EditorView(field, {
      state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
    });

    try {
      // Mount an inline attachment tile inside view.dom and trigger an edit so observeTiles() watches it.
      let tileHeight = 24;
      const tile = win.document.createElement("span");
      tile.setAttribute("data-inline-attachment", "1");
      tile.getBoundingClientRect = () => new win.DOMRect(0, 0, 120, tileHeight);
      view.dom.appendChild(tile);
      view.dispatch(view.state.tr.insertText("a"));

      expect(ro.instances).toBe(1);
      growthEvents.length = 0;

      // Simulate Chromium parent-before-child delivery: field entry arrives BEFORE tile entry in the same batch.
      tileHeight = 64;
      fieldHeight = 88;
      field.style.height = "88px";
      ro.active[0]!.fire([makeResizeEntry(field, 600, fieldHeight), makeResizeEntry(tile, 120, tileHeight)]);

      // Tile must be processed before field so `shown` (48) starts the growth animation to 88.
      expect(growthEvents.length).toBe(1);
      expect(growthEvents[0]?.to).toBe(88);
      expect(lastKeyframes[0]?.height).toBe("48px");
      expect(lastKeyframes.at(-1)?.height).toBe("88px");

      // Detach the tile, then re-attach the same DOM node and confirm it is re-observed.
      view.dom.removeChild(tile);
      view.dispatch(view.state.tr.insertText("b"));
      expect(ro.active[0]!.observed.has(tile)).toBe(false);

      view.dom.appendChild(tile);
      view.dispatch(view.state.tr.insertText("c"));
      expect(ro.active[0]!.observed.has(tile)).toBe(true);
    } finally {
      view.destroy();
    }

    expect(sharedResizeObserverTargetCount(ro.ctor)).toBe(0);
  });

  test("blockwiseMarkdown avoids JSON.stringify on empty hardbreak attrs while preserving non-empty attrs", async () => {
    const { blockwiseMarkdown } = await import("../src/agent-session/acpmux/blockwiseMarkdown");

    const schema = new Schema({
      nodes: {
        doc: { content: "paragraph+" },
        paragraph: { content: "(text | hardbreak)*", toDOM: () => ["p", 0] },
        text: {},
        hardbreak: {
          inline: true,
          attrs: { kind: { default: "" } },
          toDOM: () => ["br"],
        },
      },
    });
    const emptySchema = new Schema({
      nodes: {
        doc: { content: "paragraph+" },
        paragraph: { content: "(text | hardbreak)*", toDOM: () => ["p", 0] },
        text: {},
        hardbreak: {
          inline: true,
          toDOM: () => ["br"],
        },
      },
    });

    const serialize = (doc: ReturnType<typeof emptySchema.node>) => {
      let out = "";
      doc.forEach((p) => {
        let line = "";
        p.forEach((child) => {
          if (child.isText) line += child.text ?? "";
          else if (child.type.name === "hardbreak") {
            const k = (child.attrs as { kind?: string }).kind;
            line += k ? `<br:${k}>\n` : "  \n";
          }
        });
        out += `${line}\n`;
      });
      return out;
    };

    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;

    try {
      // 25 distinct docs, each with a fresh empty `{}` attrs object on its hardbreak (defeating WeakMap identity).
      for (let i = 0; i < 25; i += 1) {
        const hb = emptySchema.nodes.hardbreak!.create({});
        const p = emptySchema.nodes.paragraph!.create(null, [
          emptySchema.text(`line-a-${i}`),
          hb,
          emptySchema.text(`line-b-${i}`),
        ]);
        const doc = emptySchema.nodes.doc!.create(null, [p]);
        const actual = blockwiseMarkdown(doc, serialize, false);
        expect(actual).toBe(serialize(doc));
      }
      expect(stringifyCalls).toBe(0);

      // Non-empty attrs still fall back cleanly and serialize accurately.
      const customHb = schema.nodes.hardbreak!.create({ kind: "soft" });
      const customP = schema.nodes.paragraph!.create(null, [schema.text("alpha"), customHb, schema.text("beta")]);
      const customDoc = schema.nodes.doc!.create(null, [customP]);
      expect(blockwiseMarkdown(customDoc, serialize, false)).toBe(serialize(customDoc));
      expect(stringifyCalls).toBeGreaterThanOrEqual(1);
    } finally {
      JSON.stringify = origStringify;
    }
  });

  test("useNarrow and uiPointer/overlay preserve resize semantics on the shared hub", async () => {
    const ro = installCountingResizeObserver();
    const { NARROW_PAGE, useNarrow } = await import("../src/pages/home-channels/panes");
    const { createOverlay } = await import("../src/agent-session/acpmux/uiPointer/overlay");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    // 1. useNarrow reacts across NARROW_PAGE threshold
    const values: Array<boolean | undefined> = [];
    let paneEl: HTMLDivElement | null = null;
    function NarrowHarness() {
      const ref = useRef<HTMLDivElement | null>(null);
      const narrow = useNarrow(ref);
      values.push(narrow);
      return createElement("div", {
        ref: (el: HTMLDivElement | null) => {
          ref.current = el;
          paneEl = el;
        },
      });
    }
    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    act(() => {
      activeRoot!.render(createElement(NarrowHarness));
    });
    expect(paneEl).not.toBeNull();
    act(() => {
      ro.active[0]!.fire([makeResizeEntry(paneEl!, NARROW_PAGE - 20, 400)]);
    });
    expect(values.at(-1)).toBe(true);
    act(() => {
      ro.active[0]!.fire([makeResizeEntry(paneEl!, NARROW_PAGE + 40, 400)]);
    });
    expect(values.at(-1)).toBe(false);

    // 2. uiPointer/overlay skips initial delivery for fresh target, but reacts immediately if hub already delivered initial resize
    const target = win.document.createElement("div");
    let rectWidth = 100;
    target.getBoundingClientRect = () =>
      ({
        left: 10,
        top: 10,
        right: 10 + rectWidth,
        bottom: 40,
        width: rectWidth,
        height: 30,
        x: 10,
        y: 10,
        toJSON: () => ({}),
      }) as DOMRect;
    win.document.body.appendChild(target);

    // Pre-observe on the shared hub and deliver its initial resize.
    const stopOther = observeElementResize(target, () => {});
    ro.active[0]!.fire([makeResizeEntry(target, 100, 30)]);

    const overlay = createOverlay(win.document, { density: "card", placement: "above" });
    overlay.show(target, { x: 20, y: 20 });
    expect(queuedFrames.size).toBe(0);

    // First resize after show() must NOT be swallowed because the target already received its initial delivery.
    rectWidth = 180;
    ro.active[0]!.fire([makeResizeEntry(target, 180, 30)]);
    expect(queuedFrames.size).toBe(1);

    overlay.remove();
    stopOther();
  });
});
