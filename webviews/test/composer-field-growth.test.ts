import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import type { FieldGrowthEvent } from "../src/agent-session/acpmux/composer/fieldGrowthEvent";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { fieldGrowth, growthHoldsText } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowth"),
);
const { FIELD_GROWTH_EVENT } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowthEvent"),
);

test("one line grows and shrinks in CSS pixels at every composer zoom", async () => {
  const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
  const { window } = dom;
  const scope = globalThis as Record<string, unknown>;
  type ResizeCallback = (entries: ResizeObserverEntry[]) => void;
  const resizeObservers = new Set<{ callback: ResizeCallback }>();
  class TestResizeObserver {
    constructor(readonly callback: ResizeCallback) {
      resizeObservers.add(this);
    }
    observe() {}
    disconnect() {
      resizeObservers.delete(this);
    }
  }
  // Frames run when the test says, so the edit's wait for its observer is counted in frames.
  let rafQueue = new Map<number, FrameRequestCallback>();
  let rafId = 0;
  const runFrame = () => {
    const due = rafQueue;
    rafQueue = new Map();
    for (const callback of due.values()) callback(0);
  };
  const globals = {
    window,
    requestAnimationFrame: (callback: FrameRequestCallback) => {
      rafId += 1;
      rafQueue.set(rafId, callback);
      return rafId;
    },
    cancelAnimationFrame: (id: number) => rafQueue.delete(id),
    document: window.document,
    navigator: window.navigator,
    MutationObserver: window.MutationObserver,
    CustomEvent: window.CustomEvent,
    getComputedStyle: window.getComputedStyle.bind(window),
    ResizeObserver: TestResizeObserver,
  };
  const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
  try {
    const { EditorView } = await import("@milkdown/kit/prose/view");
    const schema = new Schema({
      nodes: {
        doc: { content: "paragraph+" },
        paragraph: { content: "text*", toDOM: () => ["p", 0] },
        text: {},
      },
    });
    for (const zoom of [0.8, 0.9, 1, 1.1, 1.2]) {
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      field.style.cssText = "height:48px;line-height:20px;box-sizing:border-box";
      window.document.body.append(field);
      let rectReads = 0;
      field.getBoundingClientRect = () => {
        rectReads += 1;
        return new window.DOMRect(0, 0, 600, Number.parseFloat(field.style.height) * zoom);
      };
      let capped = false;
      Object.defineProperties(field, {
        clientHeight: { get: () => Number.parseFloat(field.style.height) },
        scrollHeight: { get: () => Number.parseFloat(field.style.height) + (capped ? 100 : 0) },
      });
      let frames: Keyframe[] = [];
      let animation: Animation;
      field.animate = (keyframes) => {
        frames = keyframes as Keyframe[];
        const events = new window.EventTarget();
        animation = Object.assign(events, {
          startTime: 0,
          cancel: () => queueMicrotask(() => events.dispatchEvent(new window.Event("cancel"))),
        }) as unknown as Animation;
        return animation;
      };
      let target = 0;
      const durations: number[] = [];
      field.addEventListener(FIELD_GROWTH_EVENT, (event) => {
        const { detail } = event as FieldGrowthEvent;
        target = detail.to;
        durations.push(detail.duration);
      });
      const view = new EditorView(field, {
        state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
      });
      const notifyResize = () => {
        const entry = { target: field } as unknown as ResizeObserverEntry;
        for (const observer of Array.from(resizeObservers)) observer.callback([entry]);
      };
      try {
        for (const height of [68, 48, 68, 48]) {
          const before = Number.parseFloat(field.style.height);
          field.style.height = `${height}px`;
          // The browser may scroll to the new caret before the editor reports its edit.
          const grows = height > before;
          const beforeDispatchReads = rectReads;
          field.scrollTop = 20;
          view.dispatch(view.state.tr.insertText("x"));
          // The text rides the field's bottom edge (Leo 2026-11-22: "the caret gets shot down
          // past the composer as it goes"): a growth holds its end there by the scroll (the end is 0
          // here: the text fits the height it lands on); a shrink rides the top edge, at no scroll.
          // Stable-height typing does not force a layout read. A changed height is picked up by
          // ResizeObserver before the frame paints.
          expect(rectReads).toBe(beforeDispatchReads);
          // The frame after the edit: its rAF callbacks run before its observers.
          runFrame();
          notifyResize();
          expect(field.scrollTop).toBe(0);
          expect(Number.parseFloat(String(frames[0]!.height)) * zoom).toBeCloseTo(before * zoom);
          expect(Number.parseFloat(String(frames.at(-1)!.height)) * zoom).toBeCloseTo(height * zoom);
          expect(frames[0]!.paddingTop).toBeUndefined();
          expect(target).toBeCloseTo(height * zoom);
          expect(growthHoldsText(field)).toBe(true);
          expect(view.someProp("handleScrollToSelection", (handle) => handle(view))).toBe(true);
          if (grows) {
            // Native caret scrolling can also run after the transaction, during the animation.
            field.scrollTop = 12;
            field.dispatchEvent(new window.Event("scroll"));
            expect(field.scrollTop).toBe(0);
            // A second key on the same line retargets and keeps the text's end on the bottom edge.
            field.scrollTop = 8;
            view.dispatch(view.state.tr.insertText("y"));
            expect(field.scrollTop).toBe(0);
            expect(growthHoldsText(field)).toBe(true);
          }
          animation!.dispatchEvent(new window.Event("finish"));
          expect(growthHoldsText(field)).toBe(false);
        }
        // A new line is one move, nigh instant: at rest within 60 ms, retargets included (Leo,
        // 2026-11-23: "stop playing the stupid slow bad animation when new lines are there in
        // the composer ... one good motion and feeling nigh instant"). The spring before took 178 ms.
        if (zoom === 1) console.log(`composer growth per new line: ${Math.max(...durations)} ms`);
        expect(durations.length).toBeGreaterThan(0);
        expect(Math.max(...durations)).toBeLessThanOrEqual(60);
        // A resize that is no edit's (a window rewrap, frames after the last key) moves nothing.
        view.dispatch(view.state.tr.insertText("z"));
        runFrame();
        runFrame();
        frames = [];
        field.style.height = "88px";
        notifyResize();
        expect(frames).toEqual([]);
        expect(growthHoldsText(field)).toBe(false);
        field.style.height = "48px";
        notifyResize();
        // A large paste the field still fits rides the bottom edge too (it revealed the caret from
        // the top before, which drew the new lines below the box mid-move).
        field.style.height = "188px";
        view.dispatch(view.state.tr.insertText("large paste"));
        notifyResize();
        expect(growthHoldsText(field)).toBe(true);
        animation!.dispatchEvent(new window.Event("finish"));
        // At the maximum height, caret reveal and native scrolling remain available.
        capped = true;
        field.style.height = "208px";
        field.scrollTop = 60;
        view.dispatch(view.state.tr.insertText("past the cap"));
        notifyResize();
        expect(growthHoldsText(field)).toBe(false);
        expect(view.someProp("handleScrollToSelection", (handle) => handle(view))).toBeUndefined();
        expect(field.scrollTop).toBe(60);
        field.scrollTop = 80;
        field.dispatchEvent(new window.Event("scroll"));
        expect(field.scrollTop).toBe(80);
      } finally {
        view.destroy();
        field.remove();
      }
    }
  } finally {
    await teardownDom(saved, { window: dom.window, scope });
  }
});

test("block-structure edits start before layout with paired main-thread subpixel content top offset, zero scrollTop jitter, and smooth reversals", async () => {
  const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
  const { window } = dom;
  const scope = globalThis as Record<string, unknown>;
  type ResizeCallback = (entries: ResizeObserverEntry[]) => void;
  const resizeObservers = new Set<{ callback: ResizeCallback }>();
  class TestResizeObserver {
    constructor(readonly callback: ResizeCallback) {
      resizeObservers.add(this);
    }
    observe() {}
    disconnect() {
      resizeObservers.delete(this);
    }
  }
  let rafQueue = new Map<number, FrameRequestCallback>();
  let rafId = 0;
  const runFrame = () => {
    const due = rafQueue;
    rafQueue = new Map();
    for (const callback of due.values()) callback(0);
  };
  const globals = {
    window,
    requestAnimationFrame: (callback: FrameRequestCallback) => {
      rafId += 1;
      rafQueue.set(rafId, callback);
      return rafId;
    },
    cancelAnimationFrame: (id: number) => rafQueue.delete(id),
    document: window.document,
    navigator: window.navigator,
    MutationObserver: window.MutationObserver,
    CustomEvent: window.CustomEvent,
    getComputedStyle: window.getComputedStyle.bind(window),
    ResizeObserver: TestResizeObserver,
  };
  const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
  try {
    const { EditorView } = await import("@milkdown/kit/prose/view");
    const schema = new Schema({
      nodes: {
        doc: { content: "paragraph+" },
        paragraph: { content: "text*", toDOM: () => ["p", 0] },
        text: {},
      },
    });
    const field = window.document.createElement("div");
    field.className = "acpmux-md-field";
    field.style.cssText = "height:48px;line-height:22.75px;box-sizing:border-box";
    const root = window.document.createElement("div");
    root.className = "acpmux-md-root";
    field.append(root);
    window.document.body.append(field);

    let naturalHeight = 48;
    let animatedHeight: number | undefined;
    let contentShiftY = 0;
    let rectReads = 0;
    field.getBoundingClientRect = () => {
      rectReads += 1;
      if (animatedHeight !== undefined) return new window.DOMRect(0, 0, 600, animatedHeight);
      const inline = Number.parseFloat(field.style.height);
      return new window.DOMRect(0, 0, 600, Number.isFinite(inline) ? inline : naturalHeight);
    };
    root.getBoundingClientRect = () => new window.DOMRect(0, contentShiftY, 600, naturalHeight);
    Object.defineProperties(field, {
      clientHeight: { get: () => field.getBoundingClientRect().height },
      scrollHeight: { get: () => naturalHeight },
    });

    const fieldAnims: { keyframes: Keyframe[]; timing: KeyframeAnimationOptions; animation: Animation }[] = [];
    const contentAnims: { keyframes: Keyframe[]; timing: KeyframeAnimationOptions; animation: Animation }[] = [];
    const makeAnim = (onCancel: () => void) => {
      const events = new window.EventTarget();
      const animation = Object.assign(events, {
        startTime: 42,
        cancel: () => {
          onCancel();
          queueMicrotask(() => events.dispatchEvent(new window.Event("cancel")));
        },
      }) as unknown as Animation;
      return animation;
    };
    field.animate = (keyframes, options) => {
      const animation = makeAnim(() => {
        animatedHeight = undefined;
      });
      fieldAnims.push({ keyframes: keyframes as Keyframe[], timing: options as KeyframeAnimationOptions, animation });
      return animation;
    };
    root.animate = (keyframes, options) => {
      const animation = makeAnim(() => {
        contentShiftY = 0;
      });
      contentAnims.push({ keyframes: keyframes as Keyframe[], timing: options as KeyframeAnimationOptions, animation });
      return animation;
    };

    const view = new EditorView(root, {
      state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
    });
    const notifyResize = () => {
      const entry = { target: field } as unknown as ResizeObserverEntry;
      for (const observer of Array.from(resizeObservers)) observer.callback([entry]);
    };

    try {
      // 1. Ordinary single-line typing stays deferred (0 synchronous layout reads).
      const beforeTypingReads = rectReads;
      view.dispatch(view.state.tr.insertText("aaaa"));
      expect(rectReads).toBe(beforeTypingReads);
      expect(fieldAnims.length).toBe(0);

      // 2. Shift+Enter (paragraph split: doc.childCount 1 -> 2) starts synchronously BEFORE
      // ResizeObserver fires, pairing field height with subpixel content translate on .acpmux-md-root
      // and pinning scrollTop to 0.
      naturalHeight = 70.75;
      field.style.height = "";
      field.scrollTop = 23;
      const splitPos = view.state.doc.content.size - 1;
      view.dispatch(view.state.tr.split(splitPos));
      expect(fieldAnims.length).toBe(1);
      expect(contentAnims.length).toBe(1);
      expect(field.scrollTop).toBe(0);
      expect(Number.parseFloat(String(fieldAnims[0]!.keyframes[0]!.height))).toBeCloseTo(48);
      expect(Number.parseFloat(String(fieldAnims[0]!.keyframes.at(-1)!.height))).toBeCloseTo(70.75);
      expect(contentAnims[0]!.keyframes[0]!.top).toBe("-22.75px");
      expect(contentAnims[0]!.keyframes.at(-1)!.top).toBe("0px");
      expect(contentAnims[0]!.timing.duration).toBe(fieldAnims[0]!.timing.duration);
      expect(contentAnims[0]!.timing.easing).toBe(fieldAnims[0]!.timing.easing);
      expect(contentAnims[0]!.animation.startTime).toBe(fieldAnims[0]!.animation.startTime);

      // 3. Rapid mid-motion reversal (Backspace deleting the new line while height is mid-flight at
      // 61.25px and content top offset is at -9.5px) smoothly returns .acpmux-md-root from -9.5px -> 0px.
      animatedHeight = 61.25;
      contentShiftY = -9.5;
      naturalHeight = 48;
      view.dispatch(view.state.tr.join(splitPos + 1));
      expect(fieldAnims.length).toBe(2);
      expect(contentAnims.length).toBe(2);
      expect(contentAnims[1]!.keyframes[0]!.top).toBe("-9.5px");
      expect(contentAnims[1]!.keyframes.at(-1)!.top).toBe("0px");
      expect(field.scrollTop).toBe(0);
      animatedHeight = undefined;
      fieldAnims[1]!.animation.dispatchEvent(new window.Event("finish"));

      // 4. Post-layout soft-wrap via restObserver holds both field start height and content
      // translate for Frame 1 (afterLayout = true) and restores inline styles cleanly next frame.
      naturalHeight = 70.75;
      view.dispatch(view.state.tr.insertText(" wrapped"));
      expect(fieldAnims.length).toBe(2);
      runFrame();
      notifyResize();
      expect(fieldAnims.length).toBe(3);
      expect(contentAnims.length).toBe(3);
      expect(field.style.height).toBe("48px");
      expect(root.style.top).toBe("-22.75px");
      runFrame();
      expect(field.style.height).toBe("");
      expect(root.style.top).toBe("");
      fieldAnims[2]!.animation.dispatchEvent(new window.Event("finish"));
    } finally {
      view.destroy();
      field.remove();
    }
  } finally {
    await teardownDom(saved, { window: dom.window, scope });
  }
});
