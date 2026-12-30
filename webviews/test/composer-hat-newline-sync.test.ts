// Regression tests for composer hat lag & Jump-to-latest overlap on Shift+Enter / Backspace:
// 1. Structural newline edits (Shift+Enter paragraph split, hard_break, Backspace merging lines)
//    start fieldGrowth synchronously before layout/paint instead of deferring to ResizeObserver
//    (avoiding WebKit post-layout 1-frame snap-back and 0%-progress top-line clipping under the hat),
//    while ordinary single-line typing keeps zero synchronous layout reads.
// 2. Rapid consecutive newlines stay continuous from the drawn height with no inline holdFirstFrame
//    freeze left behind on style.height.
// 3. Deferred soft-wraps anchor animation.startTime to the pre-layout edit timeline so Frame 0 does
//    not stall at 0%.
// 4. JumpToLatest (and JumpUp / NeedsYouPill) rides FIELD_GROWTH_EVENT on the exact same curve and
//    clock in both scrolled-up (immediate dockSpace) and following (deferred riseFirst) modes so it
//    never drops behind or gets covered by the composer hat.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import type { FieldGrowthDetail, FieldGrowthEvent } from "../src/agent-session/acpmux/composer/fieldGrowthEvent";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { fieldGrowth, growthHoldsText } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowth"),
);
const { FIELD_GROWTH_EVENT, growthPending } = await importWithDom(
  () => import("../src/agent-session/acpmux/composer/fieldGrowthEvent"),
);
const { watchDockMotion } = await importWithDom(() => import("../src/agent-session/acpmux/list/listDockMotion"));

type RecordedAnim = {
  keyframes: Keyframe[];
  options: KeyframeAnimationOptions;
  startTime: number | null;
  playState: AnimationPlayState;
  cancelled: boolean;
  finish: () => void;
  cancel: () => void;
};

function makeFakeAnimation(
  window: JSDOM["window"],
  keyframes: Keyframe[],
  options: KeyframeAnimationOptions,
): Animation & { __rec: RecordedAnim } {
  const events = new window.EventTarget();
  const rec: RecordedAnim = {
    keyframes,
    options,
    startTime: null,
    playState: "running",
    cancelled: false,
    finish: () => {
      if (rec.playState !== "running") return;
      rec.playState = "finished";
      events.dispatchEvent(new window.Event("finish"));
    },
    cancel: () => {
      rec.cancelled = true;
      rec.playState = "idle";
      events.dispatchEvent(new window.Event("cancel"));
    },
  };
  const anim = Object.defineProperties(events, {
    __rec: { value: rec },
    startTime: {
      get: () => rec.startTime,
      set: (value: number | null) => {
        rec.startTime = value;
      },
    },
    playState: { get: () => rec.playState },
    cancel: { value: () => rec.cancel() },
    pause: {
      value: () => {
        rec.playState = "paused";
      },
    },
    play: {
      value: () => {
        rec.playState = "running";
      },
    },
    currentTime: {
      get: () => 10,
      set: () => {},
    },
  });
  return anim as unknown as Animation & { __rec: RecordedAnim };
}

async function withTestDom(
  run: (ctx: {
    dom: JSDOM;
    window: JSDOM["window"];
    notifyResize: (target: Element) => void;
    runFrame: () => void;
    setTimeline: (t: number) => void;
  }) => Promise<void>,
) {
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
    unobserve() {}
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
  let timelineNow = 100;
  Object.defineProperty(window.document, "timeline", {
    configurable: true,
    value: {
      get currentTime() {
        return timelineNow;
      },
    },
  });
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
    HTMLElement: window.HTMLElement,
    Element: window.Element,
    MutationObserver: window.MutationObserver,
    CustomEvent: window.CustomEvent,
    Event: window.Event,
    getComputedStyle: window.getComputedStyle.bind(window),
    ResizeObserver: TestResizeObserver,
  };
  const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
  try {
    const notifyResize = (target: Element) => {
      const entry = { target } as unknown as ResizeObserverEntry;
      for (const observer of Array.from(resizeObservers)) observer.callback([entry]);
    };
    await run({ dom, window, notifyResize, runFrame, setTimeline: (t) => (timelineNow = t) });
  } finally {
    await teardownDom(saved, { window: dom.window, scope });
  }
}

describe("composer hat newline & JumpToLatest synchronization", () => {
  test("Shift+Enter paragraph split, hard_break, and Backspace merge start synchronously without ResizeObserver lag or holdFirstFrame", async () => {
    await withTestDom(async ({ window, setTimeline }) => {
      const { EditorView } = await import("@milkdown/kit/prose/view");
      const schema = new Schema({
        nodes: {
          doc: { content: "paragraph+" },
          paragraph: { content: "(text | hard_break)*", toDOM: () => ["p", 0] },
          hard_break: { inline: true, group: "inline", selectable: false, toDOM: () => ["br"] },
          text: { group: "inline" },
        },
      });
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      window.document.body.append(field);

      let natural = 48;
      let rectReads = 0;
      let activeAnim: (Animation & { __rec: RecordedAnim }) | undefined;
      let drawnHeight: number | undefined;
      field.getBoundingClientRect = () => {
        rectReads += 1;
        const h = activeAnim?.__rec.playState === "running" && drawnHeight !== undefined ? drawnHeight : natural;
        return new window.DOMRect(0, 0, 600, h);
      };
      Object.defineProperties(field, {
        clientHeight: { get: () => field.getBoundingClientRect().height },
        scrollHeight: { get: () => natural },
      });
      const anims: RecordedAnim[] = [];
      field.animate = (keyframes, options) => {
        const anim = makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);
        activeAnim = anim;
        anims.push(anim.__rec);
        return anim;
      };
      const events: FieldGrowthDetail[] = [];
      field.addEventListener(FIELD_GROWTH_EVENT, (event) => {
        events.push((event as FieldGrowthEvent).detail);
      });

      const view = new EditorView(field, {
        state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
      });

      try {
        // 1. Ordinary single-line typing and single-character Backspace stay deferred (zero sync layout reads).
        const readsBeforeChar = rectReads;
        view.dispatch(view.state.tr.insertText("btw as for cloud stuffx"));
        expect(rectReads).toBe(readsBeforeChar);
        const endPos = view.state.selection.from;
        view.dispatch(view.state.tr.delete(endPos - 1, endPos));
        expect(rectReads).toBe(readsBeforeChar);
        expect(events.length).toBe(0);

        // 2. Shift+Enter (paragraph split): runs synchronously BEFORE layout/ResizeObserver!
        setTimeline(200);
        natural = 69;
        view.dispatch(view.state.tr.split(view.state.selection.from));
        expect(events.length).toBe(1);
        expect(events[0]!.from).toBe(48);
        expect(events[0]!.to).toBe(69);
        expect(anims[0]!.startTime).toBe(200);
        expect(Number.parseFloat(String(anims[0]!.keyframes[0]!.height))).toBeCloseTo(48);
        expect(Number.parseFloat(String(anims[0]!.keyframes.at(-1)!.height))).toBeCloseTo(69);
        expect(growthPending(field)).toBe(false);
        expect(field.style.height).toBe("");
        expect(growthHoldsText(field)).toBe(true);
        expect(view.someProp("handleScrollToSelection", (h) => h(view))).toBe(true);

        // 3. Rapid consecutive Shift+Enter mid-growth retargets cleanly from drawn height, no holdFirstFrame.
        drawnHeight = 60;
        natural = 90;
        view.dispatch(view.state.tr.split(view.state.selection.from));
        expect(events.length).toBe(2);
        expect(events[1]!.to).toBe(90);
        expect(Number.parseFloat(String(anims[1]!.keyframes[0]!.height))).toBeCloseTo(60);
        expect(Number.parseFloat(String(anims[1]!.keyframes.at(-1)!.height))).toBeCloseTo(90);
        expect(field.style.height).toBe("");

        // Finish and settle at 90px.
        drawnHeight = undefined;
        activeAnim!.__rec.finish();
        expect(growthHoldsText(field)).toBe(false);

        // 4. Hard break insertion at rest also runs synchronously!
        natural = 111;
        view.dispatch(view.state.tr.replaceSelectionWith(schema.nodes.hard_break!.create()));
        expect(events.length).toBe(3);
        expect(events[2]!.to).toBe(111);
        expect(growthPending(field)).toBe(false);
        expect(field.style.height).toBe("");
        activeAnim!.__rec.finish();

        // 5. Backspace deleting hard_break or joining blocks at rest also runs synchronously!
        natural = 90;
        const pos = view.state.selection.from;
        view.dispatch(view.state.tr.delete(pos - 1, pos));
        expect(events.length).toBe(4);
        expect(events[3]!.to).toBe(90);
        expect(growthPending(field)).toBe(false);
        expect(field.style.height).toBe("");
        activeAnim!.__rec.finish();
      } finally {
        view.destroy();
        field.remove();
      }
    });
  });

  test("deferred soft-wrap anchors animation.startTime to the pre-layout edit timeline", async () => {
    await withTestDom(async ({ window, notifyResize, runFrame, setTimeline }) => {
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

      let natural = 48;
      field.getBoundingClientRect = () => new window.DOMRect(0, 0, 600, natural);
      Object.defineProperties(field, {
        clientHeight: { get: () => natural },
        scrollHeight: { get: () => natural },
      });
      const anims: RecordedAnim[] = [];
      field.animate = (keyframes, options) => {
        const anim = makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);
        anims.push(anim.__rec);
        return anim;
      };

      const view = new EditorView(field, {
        state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
      });

      try {
        // Edit happens at pre-layout timeline 500ms; frame timeline advances to 512ms before ResizeObserver fires.
        setTimeline(500);
        natural = 69;
        view.dispatch(view.state.tr.insertText("wrappingword"));
        expect(anims.length).toBe(0);
        setTimeline(512);
        runFrame();
        notifyResize(field);
        expect(anims.length).toBe(1);
        expect(anims[0]!.startTime).toBe(500);
      } finally {
        view.destroy();
        field.remove();
      }
    });
  });

  test("JumpToLatest rides FIELD_GROWTH_EVENT in lockstep while scrolled up (grow and shrink) with zero hat overlap", async () => {
    await withTestDom(async ({ window }) => {
      const main = window.document.createElement("div");
      main.className = "acpmux-main";
      const stage = window.document.createElement("div");
      stage.className = "acpmux-stage";
      const view = window.document.createElement("div");
      view.className = "acpmux-scroll";
      const spacer = window.document.createElement("div");
      spacer.className = "acpmux-spacer";
      const thread = window.document.createElement("div");
      thread.className = "acpmux-thread";
      spacer.append(thread);
      view.append(spacer);

      const jumpBtn = window.document.createElement("button");
      jumpBtn.className = "ui-glass acpmux-jump-latest";
      stage.append(view, jumpBtn);

      const dock = window.document.createElement("div");
      dock.className = "acpmux-dock";
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      dock.append(field);
      main.append(stage, dock);
      window.document.body.append(main);

      let dockSpace = 140;
      let fieldHeight = 48;
      const VIEW_HEIGHT = 600;
      const BTN_SIZE = 32;

      view.getBoundingClientRect = () => new window.DOMRect(0, 0, 760, VIEW_HEIGHT);
      dock.getBoundingClientRect = () => new window.DOMRect(0, VIEW_HEIGHT - dockSpace, 760, dockSpace);
      field.getBoundingClientRect = () => new window.DOMRect(0, 0, 700, fieldHeight);
      thread.getBoundingClientRect = () => new window.DOMRect(0, 0, 760, 400);
      Object.defineProperties(view, {
        clientHeight: { get: () => VIEW_HEIGHT },
        scrollHeight: { get: () => 1200 },
        scrollTop: { get: () => 200, set: () => {} }, // scrolled up!
      });

      // Jump button sits at bottom: calc(12px + dockSpace). Track active translate for visual top.
      const jumpAnims: RecordedAnim[] = [];
      let activeJump: RecordedAnim | undefined;
      jumpBtn.getBoundingClientRect = () => {
        const layoutTop = VIEW_HEIGHT - (12 + dockSpace) - BTN_SIZE;
        return new window.DOMRect(360, layoutTop, BTN_SIZE, BTN_SIZE);
      };
      jumpBtn.animate = (keyframes, options) => {
        const anim = makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);
        activeJump = anim.__rec;
        jumpAnims.push(anim.__rec);
        return anim;
      };
      thread.animate = (keyframes, options) =>
        makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);

      let fieldAnim: (Animation & { __rec: RecordedAnim }) | undefined;
      field.getAnimations = () => (fieldAnim && fieldAnim.__rec.playState === "running" ? [fieldAnim] : []);

      const motion = watchDockMotion(
        dock,
        view,
        (toGrow) => {
          dockSpace = 140 + (fieldHeight - 48) + toGrow;
        },
        { follows: () => false, moveBy: () => 0 },
      );

      try {
        // Grow (+21px while scrolled up): measure sets dockSpace to 161 immediately,
        // and jumpBtn animates translate 0 +21px -> 0 0px on the field's clock.
        fieldAnim = makeFakeAnimation(window, [{ height: "48px" }, { height: "69px" }], { duration: 60 });
        fieldAnim.__rec.startTime = 300;
        const growDetail: FieldGrowthDetail = {
          to: 69,
          progress: [0, 0.5, 1],
          easing: "linear",
          duration: 60,
          animation: fieldAnim,
        };
        field.dispatchEvent(new window.CustomEvent(FIELD_GROWTH_EVENT, { bubbles: true, detail: growDetail }));
        await Promise.resolve();

        expect(dockSpace).toBe(161);
        expect(jumpAnims.length).toBe(1);
        expect(jumpAnims[0]!.startTime).toBe(300);
        expect(jumpAnims[0]!.options.composite).toBe("add");
        expect(jumpAnims[0]!.options.fill).toBe("none");
        expect(jumpAnims[0]!.keyframes[0]!.translate).toBe("0 21px");
        expect(jumpAnims[0]!.keyframes.at(-1)!.translate).toBe("0 0px");

        // Land at 69px, then shrink (-21px while scrolled up): measure drops dockSpace to 140 immediately,
        // and jumpBtn animates translate 0 -21px -> 0 0px so it stays 12px above the tall hat instead
        // of teleporting behind it!
        fieldHeight = 69;
        fieldAnim.__rec.finish();
        activeJump?.finish();

        fieldAnim = makeFakeAnimation(window, [{ height: "69px" }, { height: "48px" }], { duration: 60 });
        fieldAnim.__rec.startTime = 500;
        const shrinkDetail: FieldGrowthDetail = {
          to: 48,
          progress: [0, 0.5, 1],
          easing: "linear",
          duration: 60,
          animation: fieldAnim,
        };
        field.dispatchEvent(new window.CustomEvent(FIELD_GROWTH_EVENT, { bubbles: true, detail: shrinkDetail }));
        await Promise.resolve();

        expect(dockSpace).toBe(140);
        expect(jumpAnims.length).toBe(2);
        expect(jumpAnims[1]!.startTime).toBe(500);
        expect(jumpAnims[1]!.keyframes[0]!.translate).toBe("0 -21px");
        expect(jumpAnims[1]!.keyframes.at(-1)!.translate).toBe("0 0px");
      } finally {
        motion.stop();
        main.remove();
      }
    });
  });

  test("JumpToLatest rides deferred riseFirst growth with fill forwards and settles atomically in takeRoom", async () => {
    await withTestDom(async ({ window }) => {
      const main = window.document.createElement("div");
      const stage = window.document.createElement("div");
      const view = window.document.createElement("div");
      view.className = "acpmux-scroll";
      const spacer = window.document.createElement("div");
      spacer.className = "acpmux-spacer";
      const thread = window.document.createElement("div");
      thread.className = "acpmux-thread";
      spacer.append(thread);
      view.append(spacer);

      const jumpBtn = window.document.createElement("button");
      jumpBtn.className = "ui-glass acpmux-jump-latest";
      stage.append(view, jumpBtn);

      const dock = window.document.createElement("div");
      dock.className = "acpmux-dock";
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      dock.append(field);
      main.append(stage, dock);
      window.document.body.append(main);

      let dockSpace = 140;
      let fieldHeight = 48;
      const VIEW_HEIGHT = 600;
      const BTN_SIZE = 32;

      view.getBoundingClientRect = () => new window.DOMRect(0, 0, 760, VIEW_HEIGHT);
      dock.getBoundingClientRect = () => new window.DOMRect(0, VIEW_HEIGHT - dockSpace, 760, dockSpace);
      field.getBoundingClientRect = () => new window.DOMRect(0, 0, 700, fieldHeight);
      thread.getBoundingClientRect = () => new window.DOMRect(0, 0, 760, 400);
      Object.defineProperties(view, {
        clientHeight: { get: () => VIEW_HEIGHT },
        scrollHeight: { get: () => 1200 },
        scrollTop: { get: () => 600, set: () => {} }, // at bottom (follows!)
      });

      const jumpAnims: RecordedAnim[] = [];
      let currentJumpOffset = 0;
      jumpBtn.getBoundingClientRect = () => {
        const layoutTop = VIEW_HEIGHT - (12 + dockSpace) - BTN_SIZE;
        return new window.DOMRect(360, layoutTop + currentJumpOffset, BTN_SIZE, BTN_SIZE);
      };
      jumpBtn.animate = (keyframes, options) => {
        const anim = makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);
        jumpAnims.push(anim.__rec);
        const origCancel = anim.__rec.cancel;
        anim.__rec.cancel = () => {
          currentJumpOffset = 0;
          origCancel();
        };
        return anim;
      };
      thread.animate = (keyframes, options) =>
        makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);

      let fieldAnim: (Animation & { __rec: RecordedAnim }) | undefined;
      field.getAnimations = () => (fieldAnim && fieldAnim.__rec.playState === "running" ? [fieldAnim] : []);

      const motion = watchDockMotion(
        dock,
        view,
        (toGrow) => {
          dockSpace = 140 + (fieldHeight - 48) + toGrow;
        },
        { follows: () => true, moveBy: () => 0 },
      );

      try {
        fieldAnim = makeFakeAnimation(window, [{ height: "48px" }, { height: "69px" }], { duration: 60 });
        fieldAnim.__rec.startTime = 700;
        const detail: FieldGrowthDetail = {
          to: 69,
          progress: [0, 0.5, 1],
          easing: "linear",
          duration: 60,
          animation: fieldAnim,
        };
        field.dispatchEvent(new window.CustomEvent(FIELD_GROWTH_EVENT, { bubbles: true, detail }));
        await Promise.resolve();

        // riseFirst deferred dockSpace (stays 140), while jumpBtn rides 0 -> -21px with fill: forwards!
        expect(dockSpace).toBe(140);
        expect(jumpAnims.length).toBe(1);
        expect(jumpAnims[0]!.startTime).toBe(700);
        expect(jumpAnims[0]!.options.composite).toBe("add");
        expect(jumpAnims[0]!.options.fill).toBe("forwards");
        expect(jumpAnims[0]!.keyframes[0]!.translate).toBe("0 0px");
        expect(jumpAnims[0]!.keyframes.at(-1)!.translate).toBe("0 -21px");

        // Mid-growth settle: dockSpace updates to 161, and jumpBtn shifts its running animation
        // by +21px (0..-21 -> +21..0) with fill: none so there is zero jump!
        currentJumpOffset = -10.5;
        motion.settle();
        expect(dockSpace).toBe(161);
        expect(jumpAnims[0]!.cancelled).toBe(true);
        expect(jumpAnims.length).toBe(2);
        expect(jumpAnims[1]!.options.fill).toBe("none");
        expect(jumpAnims[1]!.keyframes[0]!.translate).toBe("0 21px");
        expect(jumpAnims[1]!.keyframes.at(-1)!.translate).toBe("0 0px");
      } finally {
        motion.stop();
        main.remove();
      }
    });
  });

  test("backdated soft-wrap uses detail.from so deferred rows and jump controls travel the full growth distance, preserving CSS translate clearance", async () => {
    await withTestDom(async ({ window }) => {
      const main = window.document.createElement("div");
      main.setAttribute("data-jump-place", "center");
      main.setAttribute("data-hat-pill", "middle");
      const stage = window.document.createElement("div");
      const view = window.document.createElement("div");
      view.className = "acpmux-scroll";
      const spacer = window.document.createElement("div");
      spacer.className = "acpmux-spacer";
      const thread = window.document.createElement("div");
      thread.className = "acpmux-thread";
      spacer.append(thread);
      view.append(spacer);

      const jumpBtn = window.document.createElement("button");
      jumpBtn.className = "ui-glass acpmux-jump-latest";
      stage.append(view, jumpBtn);

      const dock = window.document.createElement("div");
      dock.className = "acpmux-dock";
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      dock.append(field);
      main.append(stage, dock);
      window.document.body.append(main);

      let dockSpace = 140;
      const VIEW_HEIGHT = 600;
      const BTN_SIZE = 32;
      // jumpPlace.css `middle` placement lifts the jump control by -12px via CSS `translate`.
      const CSS_MIDDLE_TRANSLATE_Y = -12;

      view.getBoundingClientRect = () => new window.DOMRect(0, 0, 760, VIEW_HEIGHT);
      dock.getBoundingClientRect = () => new window.DOMRect(0, VIEW_HEIGHT - dockSpace, 760, dockSpace);
      // Simulate backdated soft-wrap: field started at 48px, targets 69px, and has already advanced
      // to 60px (+12px) by the time the microtask reads getBoundingClientRect().
      field.getBoundingClientRect = () => new window.DOMRect(0, 0, 700, 60);
      thread.getBoundingClientRect = () => new window.DOMRect(0, 0, 760, 400);
      Object.defineProperties(view, {
        clientHeight: { get: () => VIEW_HEIGHT },
        scrollHeight: { get: () => 1200 },
        scrollTop: { get: () => 600, set: () => {} },
      });

      const jumpAnims: RecordedAnim[] = [];
      const rowAnims: RecordedAnim[] = [];
      jumpBtn.getBoundingClientRect = () => {
        const layoutTop = VIEW_HEIGHT - (12 + dockSpace) - BTN_SIZE + CSS_MIDDLE_TRANSLATE_Y;
        return new window.DOMRect(360, layoutTop, BTN_SIZE, BTN_SIZE);
      };
      jumpBtn.animate = (keyframes, options) => {
        const anim = makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);
        jumpAnims.push(anim.__rec);
        return anim;
      };
      thread.animate = (keyframes, options) => {
        const anim = makeFakeAnimation(window, keyframes as Keyframe[], (options ?? {}) as KeyframeAnimationOptions);
        rowAnims.push(anim.__rec);
        return anim;
      };

      const fieldAnim = makeFakeAnimation(window, [{ height: "48px" }, { height: "69px" }], { duration: 60 });
      fieldAnim.__rec.startTime = 500;
      field.getAnimations = () => [fieldAnim];

      const motion = watchDockMotion(
        dock,
        view,
        (toGrow) => {
          dockSpace = 140 + (60 - 48) + toGrow;
        },
        { follows: () => true, moveBy: () => 0 },
      );

      try {
        const detail: FieldGrowthDetail = {
          from: 48,
          to: 69,
          progress: [0, 0.5, 1],
          easing: "linear",
          duration: 60,
          animation: fieldAnim,
        };
        field.dispatchEvent(new window.CustomEvent(FIELD_GROWTH_EVENT, { bubbles: true, detail }));
        await Promise.resolve();

        // Both rows and jumpBtn must travel the full -21px (not shortened -9px!), and jumpBtn must
        // compose additively so jumpPlace.css's -12px middle-placement translate is never clobbered.
        expect(rowAnims.length).toBe(1);
        expect(rowAnims[0]!.keyframes[0]!.translate).toBe("0 0px");
        expect(rowAnims[0]!.keyframes.at(-1)!.translate).toBe("0 -21px");
        expect(jumpAnims.length).toBe(1);
        expect(jumpAnims[0]!.options.composite).toBe("add");
        expect(jumpAnims[0]!.keyframes[0]!.translate).toBe("0 0px");
        expect(jumpAnims[0]!.keyframes.at(-1)!.translate).toBe("0 -21px");
      } finally {
        motion.stop();
        main.remove();
      }
    });
  });
});
