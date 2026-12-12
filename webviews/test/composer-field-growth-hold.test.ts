// cmux#75373: "i copy and pasted a lot of text and then my [composer] now just stays super big". A move
// retargeted after layout (the text's observer: a long paste still wrapping as the field grows) holds
// its start height inline for one frame (fieldGrowth.ts `holdFirstFrame`, #72893). That height is a
// mid-motion one, such as 141.2109375 px, and the engine reads an inline length back to six significant
// digits ("141.211px"): the next frame's check compared the string it wrote, never matched, and the
// field kept the inline height for good. Cleared, it stayed tall: every later move read that height as
// the field's natural one. Here the field's style reads back as the engine serializes it.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import type { FieldGrowthEvent } from "../src/agent-session/acpmux/composer/fieldGrowthEvent";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { fieldGrowth } = await importWithDom(() => import("../src/agent-session/acpmux/composer/fieldGrowth"));
const { FIELD_GROWTH_EVENT } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowthEvent"),
);

test("a long paste's held start height never outlives its frame: cleared, the field shrinks back", async () => {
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
    window.document.body.append(field);
    // The engine's serialization of an inline length: six significant digits (Chromium and WebKit).
    const style = field.style;
    const height = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(style), "height")!;
    Object.defineProperty(style, "height", {
      configurable: true,
      get: () => height.get!.call(style),
      set: (value: string) => {
        const px = Number.parseFloat(value);
        height.set!.call(style, Number.isFinite(px) ? `${Number(px.toPrecision(6))}px` : value);
      },
    });
    // Layout: an inline height wins over the text's natural one; a running move draws its own height.
    let natural = 48;
    let animated: number | undefined;
    let running: (EventTarget & { playState: string; effect: object | null }) | undefined;
    field.getBoundingClientRect = () => {
      const inline = Number.parseFloat(style.height);
      const drawn = running?.playState === "running" && running.effect ? animated : undefined;
      return new window.DOMRect(0, 0, 600, drawn ?? (Number.isFinite(inline) ? inline : natural));
    };
    Object.defineProperties(field, {
      clientHeight: { get: () => field.getBoundingClientRect().height },
      scrollHeight: { get: () => field.getBoundingClientRect().height },
    });
    field.animate = () => {
      const events = new window.EventTarget();
      const animation = Object.assign(events, {
        startTime: 0,
        effect: {},
        playState: "running",
        cancel: () => {
          animation.playState = "idle";
          queueMicrotask(() => events.dispatchEvent(new window.Event("cancel")));
        },
      });
      running = animation;
      return animation as unknown as Animation;
    };
    const finish = () => {
      if (!running) return;
      running.playState = "finished";
      running.dispatchEvent(new window.Event("finish"));
    };
    const targets: number[] = [];
    field.addEventListener(FIELD_GROWTH_EVENT, (event) => targets.push((event as FieldGrowthEvent).detail.to));
    const view = new EditorView(field, {
      state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
    });
    let textHeight = 24;
    view.dom.getBoundingClientRect = () => new window.DOMRect(0, 0, 600, textHeight);
    const notify = (target: Element) => {
      const entry = { target } as unknown as ResizeObserverEntry;
      for (const observer of Array.from(resizeObservers)) observer.callback([entry]);
    };
    try {
      // The paste: the field grows toward the text's height on its motion.
      natural = 237.3828125;
      textHeight = 213.3828125;
      view.dispatch(view.state.tr.insertText("a lot of pasted text ".repeat(40)));
      runFrame();
      notify(field);
      expect(targets.at(-1)).toBeCloseTo(237.3828125);
      // Mid-motion, the text takes another height (it rewraps as the field grows): the move retargets
      // after layout and holds its drawn start height inline for that frame.
      animated = 141.2109375;
      // A key on the same line keeps the very same animation and the original growth event.
      const first = running;
      view.dispatch(view.state.tr.insertText("x"));
      expect(running).toBe(first);
      expect(targets).toHaveLength(1);
      expect(field.getBoundingClientRect().height).toBe(animated);
      natural = 301.4453125;
      textHeight = 277.4453125;
      notify(view.dom);
      expect(targets.at(-1)).toBeCloseTo(301.4453125);
      expect(style.height).toBe("141.211px");
      // The next frame drops the hold, as the engine reads it back.
      runFrame();
      expect(style.height).toBe("");
      animated = undefined;
      finish();
      expect(field.getBoundingClientRect().height).toBeCloseTo(301.4453125);
      // Cleared: the field shrinks back to one line, not to a height that stayed behind.
      natural = 48;
      textHeight = 24;
      view.dispatch(view.state.tr.delete(1, view.state.doc.content.size - 1));
      runFrame();
      notify(field);
      expect(targets.at(-1)).toBe(48);
      finish();
      runFrame();
      expect(style.height).toBe("");
      expect(field.getBoundingClientRect().height).toBe(48);
    } finally {
      view.destroy();
      field.remove();
    }
  } finally {
    await teardownDom(saved, { window: dom.window, scope });
  }
});
