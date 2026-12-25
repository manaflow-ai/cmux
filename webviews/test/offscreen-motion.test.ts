// Nothing animates out of the view (cmuxterm-hq docs/design/transcript-animation-rules.md, rule 1:
// "inside the view only"; hq#18682). Leo, 2026-11-22: "your chat folds or whatever, i scroll down,
// some nonsense ABOVE folds...? and plays an animation!? so there's some nonsense animation where i
// dont expect it to be, which is horrendous."
//
// The transcript's overscan mounts up to four viewports of rows the reader cannot see, and each row's
// CSS motion (its entrance, the streamed words' fade, the Thinking and Worked-for rolls) played
// there, half done by the time he scrolled to it. offscreenMotion.ts watches the scroller: a row the
// commit added or re-classed out of the view has its paint-only motions finished in the microtask
// after the commit, before the frame that would draw them, so the row is drawn once, at its end.
//
// jsdom has no animations, so the engine's side is stubbed: `getAnimations` per element, and the
// CSSAnimation and CSSTransition classes the gate tells a row's own CSS motion by. The boxes come
// from each element's inline `top`, `height` and `width`, which is what a view and a row's place are
// here. What is asserted is which motions were finished, never any timing.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { MOTION_MS } from "../src/motion/scale.generated";
import { endOffscreenMotion, outOfView } from "../src/agent-session/acpmux/conversation/offscreenMotion";

/// A stand-in for one of the engine's animations: everything offscreenMotion.ts reads of it, and a
/// count of the times it was finished.
class Motion {
  playState = "running";
  finished = 0;
  readonly effect: {
    getKeyframes(): Keyframe[];
    getComputedTiming(): { endTime: number };
  };
  /// Set on a transition only, as the engine sets it (CSSTransition.transitionProperty).
  transitionProperty?: string;
  constructor(keyframes: Keyframe[], endTime: number, property?: string) {
    this.effect = {
      getKeyframes: () => keyframes,
      getComputedTiming: () => ({ endTime }),
    };
    if (property !== undefined) this.transitionProperty = property;
  }
  finish(): void {
    this.finished += 1;
    this.playState = "finished";
  }
}

/// A transcript scroller whose boxes are its elements' inline `top`, `height` and `width`.
function page(view: { top: number; height: number }) {
  const dom = new JSDOM('<!doctype html><div class="acpmux-scroll"></div>', {
    pretendToBeVisual: true,
  });
  const { window } = dom;
  const px = (value: string, fallback: number) => (value === "" ? fallback : Number.parseFloat(value));
  const proto = window.HTMLElement.prototype;
  Object.defineProperty(proto, "offsetTop", {
    configurable: true,
    get(this: HTMLElement) {
      return px(this.style.top, 0);
    },
  });
  Object.defineProperty(proto, "offsetHeight", {
    configurable: true,
    get(this: HTMLElement) {
      return px(this.style.height, 0);
    },
  });
  proto.getBoundingClientRect = function (this: HTMLElement) {
    const top = px(this.style.top, 0);
    const height = px(this.style.height, 0);
    const width = px(this.style.width, 100);
    return {
      top,
      bottom: top + height,
      height,
      width,
      left: 0,
      right: width,
      x: 0,
      y: top,
      toJSON() {},
    };
  };
  // The classes the gate tells a row's own CSS motion by: a WAAPI animation (a fold's clip, a glide)
  // is neither, and is its owner's to gate (turnEndFold.ts).
  class CssAnimation extends Motion {}
  class CssTransition extends Motion {}
  const scope = window as unknown as Record<string, unknown>;
  scope.CSSAnimation = CssAnimation;
  scope.CSSTransition = CssTransition;
  const playing = new WeakMap<Element, Motion[]>();
  window.Element.prototype.getAnimations = function (this: Element, options?: { subtree?: boolean }) {
    const found = [...(playing.get(this) ?? [])];
    if (options?.subtree) for (const node of this.querySelectorAll("*")) found.push(...(playing.get(node) ?? []));
    return found as unknown as Animation[];
  };
  // offscreenMotion.ts reads its nodes with `instanceof Element`, the page's own class.
  const globals = globalThis as { Element?: unknown };
  const hadElement = "Element" in globals;
  const priorElement = globals.Element;
  globals.Element = window.Element;

  const scroller = window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  scroller.style.top = `${view.top}px`;
  scroller.style.height = `${view.height}px`;

  /// An element with a box, appended to `parent`. `width: 0` with `height: 0` is a line that has
  /// mounted with no box yet.
  const add = (parent: HTMLElement, className: string, box: { top: number; height: number; width?: number }) => {
    const node = window.document.createElement("div");
    node.className = className;
    node.style.top = `${box.top}px`;
    node.style.height = `${box.height}px`;
    if (box.width !== undefined) node.style.width = `${box.width}px`;
    parent.append(node);
    return node;
  };
  const plays = <T extends Motion>(node: Element, motion: T): T => {
    playing.set(node, [...(playing.get(node) ?? []), motion]);
    return motion;
  };
  /// A row's entrance or a word's fade: a finite CSS animation that only paints.
  const fade = () => new CssAnimation([{ opacity: 0 }, { opacity: 1 }], 200);
  /// A clock's roll: a finite CSS transition that only paints.
  const roll = () => new CssTransition([], 200, "color");
  /// A motion that sizes or places the box, which ending at once would step the rows in view.
  const grow = () => new CssTransition([], 200, "height");
  /// A spinner: an ambient loop, no end to draw.
  const loop = () => new CssAnimation([{ opacity: 0 }, { opacity: 1 }], Infinity);
  /// A WAAPI motion, which is not one of the engine's CSS animation classes.
  const waapi = () => new Motion([{ translate: "0 10px" }], 200);
  /// The mutation observer delivers in the microtask after the commit and judges in the next animation
  /// frame: one turn of the event loop, then that frame, runs it, with nothing timed.
  const flush = () =>
    new Promise<void>((resolve) => setTimeout(() => window.requestAnimationFrame(() => setTimeout(resolve, 0)), 0));
  const close = () => {
    if (hadElement) globals.Element = priorElement;
    else delete globals.Element;
    window.close();
  };
  return {
    window,
    scroller,
    add,
    plays,
    fade,
    roll,
    grow,
    loop,
    waapi,
    flush,
    close,
  };
}

test("a row that mounts out of the view is drawn at its end, one that mounts in it plays", async () => {
  const sheet = page({ top: 0, height: 300 });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const below = sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: 400, height: 60 }), sheet.fade());
    const above = sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: -200, height: 60 }), sheet.fade());
    const seen = sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: 100, height: 60 }), sheet.fade());
    await sheet.flush();
    expect([below.finished, above.finished]).toEqual([1, 1]);
    expect(seen.finished).toBe(0);
  } finally {
    stop();
    sheet.close();
  }
});

test("a row re-classed out of the view has its roll drawn at its end", async () => {
  const sheet = page({ top: 0, height: 300 });
  const row = sheet.add(sheet.scroller, "acpmux-row", { top: 500, height: 40 });
  const line = sheet.add(row, "acpmux-row__line", { top: 500, height: 20 });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const rolling = sheet.plays(line, sheet.roll());
    // A class change on the row, with the motion inside it: the row's box is what is out of view.
    row.classList.add("acpmux-row--working");
    await sheet.flush();
    expect(rolling.finished).toBe(1);
  } finally {
    stop();
    sheet.close();
  }
});

test("a motion that sizes the box out of the view is left alone; a paint-only one on the same row is not", async () => {
  const sheet = page({ top: 0, height: 300 });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const row = sheet.add(sheet.scroller, "acpmux-row", {
      top: 500,
      height: 40,
    });
    const sizing = sheet.plays(row, sheet.grow());
    const painting = sheet.plays(row, sheet.roll());
    const ambient = sheet.plays(row, sheet.loop());
    const owned = sheet.plays(row, sheet.waapi());
    await sheet.flush();
    expect(painting.finished).toBe(1);
    // A height out of view still moves the rows in view when the bottom is pinned (the anchor pass
    // and fold.ts own it), an infinite loop has no end to draw, and a WAAPI motion gates itself.
    expect([sizing.finished, ambient.finished, owned.finished]).toEqual([0, 0, 0]);
  } finally {
    stop();
    sheet.close();
  }
});

test("a long row in the view has the words below the view's edge drawn at their end", async () => {
  const sheet = page({ top: 0, height: 300 });
  const row = sheet.add(sheet.scroller, "acpmux-row", {
    top: 200,
    height: 300,
  });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const rowMotion = sheet.plays(row, sheet.fade());
    const words = sheet.plays(sheet.add(row, "acpmux-word", { top: 320, height: 20 }), sheet.fade());
    // A line that has mounted with no box yet reads as in view (it is about to be laid out there).
    const unlaid = sheet.plays(sheet.add(row, "acpmux-line", { top: 0, height: 0, width: 0 }), sheet.fade());
    await sheet.flush();
    expect(words.finished).toBe(1);
    expect([rowMotion.finished, unlaid.finished]).toEqual([0, 0]);
  } finally {
    stop();
    sheet.close();
  }
});

test("a motion no mutation started out of the view is drawn at its end when it starts", async () => {
  const sheet = page({ top: 0, height: 300 });
  const below = sheet.add(sheet.scroller, "acpmux-row", {
    top: 500,
    height: 40,
  });
  const seen = sheet.add(sheet.scroller, "acpmux-row", { top: 10, height: 40 });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    // No commit added or re-classed these rows: `animationstart` and `transitionrun` are what catch a
    // transition from an inherited value.
    const started = sheet.plays(below, sheet.fade());
    const ran = sheet.plays(below, sheet.roll());
    const playing = sheet.plays(seen, sheet.fade());
    below.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
    below.dispatchEvent(new sheet.window.Event("transitionrun", { bubbles: true }));
    seen.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
    expect(started.finished).toBeGreaterThanOrEqual(1);
    expect(ran.finished).toBeGreaterThanOrEqual(1);
    expect(playing.finished).toBe(0);
  } finally {
    stop();
    sheet.close();
  }
});

test("an element out of the view that is no part of a row is left alone", async () => {
  const sheet = page({ top: 0, height: 300 });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const spacer = sheet.add(sheet.scroller, "acpmux-spacer", {
      top: 900,
      height: 40,
    });
    const motion = sheet.plays(spacer, sheet.fade());
    // Neither pass claims it: the virtualizer's spacers, the header and the composer are not rows,
    // and only a row's own motion is this gate's to draw.
    await sheet.flush();
    spacer.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
    spacer.dispatchEvent(new sheet.window.Event("transitionrun", { bubbles: true }));
    expect(motion.finished).toBe(0);
  } finally {
    stop();
    sheet.close();
  }
});

test("a line with no box yet inside a row out of the view is drawn at its end when it starts", async () => {
  const sheet = page({ top: 0, height: 300 });
  const row = sheet.add(sheet.scroller, "acpmux-row", { top: 800, height: 40 });
  // A line that has just mounted has no box of its own, so its own box reads as in the view, and the
  // row it sits in is what the reader cannot see. The event pass is the only one that sees the
  // motions a `data-*` flip starts, so judging the target alone left them playing out there.
  const unlaid = sheet.add(row, "acpmux-row__line", {
    top: 0,
    height: 0,
    width: 0,
  });
  const near = sheet.add(sheet.scroller, "acpmux-row", {
    top: 100,
    height: 40,
  });
  const laid = sheet.add(near, "acpmux-row__line", {
    top: 0,
    height: 0,
    width: 0,
  });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const out = sheet.plays(unlaid, sheet.fade());
    const seen = sheet.plays(laid, sheet.fade());
    unlaid.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
    laid.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
    expect(out.finished).toBeGreaterThanOrEqual(1);
    expect(seen.finished).toBe(0);
  } finally {
    stop();
    sheet.close();
  }
});

test("the unsubscribe gives the view back: nothing out of it is touched again", async () => {
  const sheet = page({ top: 0, height: 300 });
  const stop = endOffscreenMotion(sheet.scroller);
  stop();
  try {
    const row = sheet.add(sheet.scroller, "acpmux-row", {
      top: 500,
      height: 40,
    });
    const motion = sheet.plays(row, sheet.fade());
    row.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
    await sheet.flush();
    expect(motion.finished).toBe(0);
  } finally {
    sheet.close();
  }
});

test("no scroller: the gate installs nothing and unsubscribes", () => {
  expect(typeof endOffscreenMotion(null)).toBe("function");
  expect(() => endOffscreenMotion(undefined)()).not.toThrow();
});

test("a box misses the view when it is wholly past an edge, and its edges count as in it", () => {
  const sheet = page({ top: 100, height: 200 });
  try {
    const row = (top: number, height: number, width?: number) =>
      sheet.add(sheet.scroller, "acpmux-row", { top, height, width });
    expect(outOfView(row(0, 50), sheet.scroller)).toBe(true);
    expect(outOfView(row(400, 50), sheet.scroller)).toBe(true);
    expect(outOfView(row(150, 50), sheet.scroller)).toBe(false);
    // Overlapping an edge is in the view; a 1 px lap over it is rounding, and misses.
    expect(outOfView(row(80, 40), sheet.scroller)).toBe(false);
    expect(outOfView(row(60, 41), sheet.scroller)).toBe(true);
    expect(outOfView(row(290, 40), sheet.scroller)).toBe(false);
    expect(outOfView(row(299, 40), sheet.scroller)).toBe(true);
    // A box that has none yet is about to be laid out in the view.
    expect(outOfView(row(900, 0, 0), sheet.scroller)).toBe(false);
  } finally {
    sheet.close();
  }
});

test("a scroller with no height yet has not been laid out: nothing in it is ended early", async () => {
  // Before its first layout the view is a sliver at the top, and every row would read as past its
  // bottom edge: the motions the reader is about to see would all be drawn at their end.
  const sheet = page({ top: 0, height: 0 });
  const stop = endOffscreenMotion(sheet.scroller);
  try {
    const row = sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: 400, height: 60 }), sheet.fade());
    await sheet.flush();
    expect(row.finished).toBe(0);
  } finally {
    stop();
    sheet.close();
  }
});

test("a row the intersection observer saw wholly in view costs no box read per token", async () => {
  const sheet = page({ top: 0, height: 300 });
  // jsdom has no IntersectionObserver: a stand-in the test drives, as the engine would after layout.
  const observers: Array<{ fire: (target: Element, ratio: number) => void; watched: Set<Element> }> = [];
  class FakeIntersection {
    watched = new Set<Element>();
    constructor(private readonly callback: (entries: Array<Partial<IntersectionObserverEntry>>) => void) {
      observers.push({
        fire: (target, ratio) => this.callback([{ target, isIntersecting: ratio > 0, intersectionRatio: ratio }]),
        watched: this.watched,
      });
    }
    observe(target: Element) {
      this.watched.add(target);
    }
    unobserve(target: Element) {
      this.watched.delete(target);
    }
    disconnect() {
      this.watched.clear();
    }
  }
  (sheet.window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = FakeIntersection;
  const live = sheet.add(sheet.scroller, "acpmux-row", { top: 100, height: 60 });
  const stop = endOffscreenMotion(sheet.scroller);
  const proto = sheet.window.HTMLElement.prototype;
  const read = proto.getBoundingClientRect;
  let reads = 0;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    reads += 1;
    return read.call(this);
  };
  try {
    const [io] = observers;
    expect(io?.watched.has(live)).toBe(true);
    io!.fire(live, 1);
    // A streamed token: a word appended in the live row, whose fade plays.
    for (let token = 0; token < 5; token += 1)
      sheet.plays(sheet.add(live, "acpmux-word", { top: 120, height: 20 }), sheet.fade());
    await sheet.flush();
    expect(reads).toBe(0);
    // The row grows past the view's edge: the observer says so and the box reads return.
    io!.fire(live, 0.8);
    const below = sheet.plays(sheet.add(live, "acpmux-word", { top: 400, height: 20 }), sheet.fade());
    await sheet.flush();
    expect(reads).toBeGreaterThan(0);
    expect(below.finished).toBe(1);
    // A removed row is unobserved.
    live.remove();
    await sheet.flush();
    expect(io!.watched.has(live)).toBe(false);
  } finally {
    proto.getBoundingClientRect = read;
    stop();
    sheet.close();
  }
});

test("a page of rows with no motion mounts with no box read; one with a motion is still ended", async () => {
  // A fling up mounts a page of older rows every frame, none of them moving: a box read there is a forced
  // layout of the whole page after React's writes (a 100k-row chat's fling paid 10.8 ms a frame in it).
  const sheet = page({ top: 0, height: 300 });
  const stop = endOffscreenMotion(sheet.scroller);
  const proto = sheet.window.HTMLElement.prototype;
  const read = proto.getBoundingClientRect;
  let reads = 0;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    reads += 1;
    return read.call(this);
  };
  try {
    for (let at = 0; at < 40; at += 1) {
      const row = sheet.add(sheet.scroller, "acpmux-row", { top: -4000 + at * 60, height: 60 });
      sheet.add(row, "acpmux-row__line", { top: -4000 + at * 60, height: 20 });
    }
    // A spinner and a finished motion are none to end either.
    const spinner = sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: -500, height: 60 }), sheet.loop());
    const done = sheet.fade();
    done.finish();
    sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: -600, height: 60 }), done);
    await sheet.flush();
    expect(reads).toBe(0);
    expect(spinner.finished).toBe(0);
    // A row with an entrance among them is read and ended as before.
    const moving = sheet.plays(sheet.add(sheet.scroller, "acpmux-row", { top: -700, height: 60 }), sheet.fade());
    sheet.add(sheet.scroller, "acpmux-row", { top: -760, height: 60 });
    await sheet.flush();
    expect(moving.finished).toBe(1);
    expect(reads).toBe(2);
  } finally {
    proto.getBoundingClientRect = read;
    stop();
    sheet.close();
  }
});

test("the commits of one frame have their motions read once, in that frame, not once a commit", async () => {
  // `getAnimations` brings style and layout up to date: read in each commit's microtask, a fling up (many
  // commits a frame, each mounting older rows) paid a whole style and layout pass per commit, 12 a frame in a
  // 100k-row chat (bench/transcript-scroll-up.bench.ts RESTYLE=1, `cssOf <- observer`).
  const sheet = page({ top: 0, height: 300 });
  const stop = endOffscreenMotion(sheet.scroller);
  const proto = sheet.window.Element.prototype;
  const motionsOf = proto.getAnimations;
  let reads = 0;
  proto.getAnimations = function (this: Element, options?: GetAnimationsOptions) {
    reads += 1;
    return motionsOf.call(this, options);
  };
  try {
    const rows: HTMLElement[] = [];
    const moving: { finished: number }[] = [];
    // Ten commits before the frame, each mounting a row out of the view and re-classing the first.
    for (let at = 0; at < 10; at += 1) {
      const row = sheet.add(sheet.scroller, "acpmux-row", { top: -4000 + at * 60, height: 60 });
      moving.push(sheet.plays(row, sheet.fade()));
      rows.push(row);
      rows[0]!.className = `acpmux-row commit-${at}`;
      await Promise.resolve();
      await Promise.resolve();
    }
    expect(reads).toBe(0);
    await sheet.flush();
    // Once per row the frame's commits touched, and every entrance is still ended before it is drawn.
    expect(reads).toBe(10);
    expect(moving.every((motion) => motion.finished === 1)).toBe(true);
    // A row the commits mounted and the next one took away before the frame is not read.
    const gone = sheet.add(sheet.scroller, "acpmux-row", { top: -500, height: 60 });
    await Promise.resolve();
    gone.remove();
    await sheet.flush();
    expect(reads).toBe(10);
  } finally {
    proto.getAnimations = motionsOf;
    stop();
    sheet.close();
  }
});

test("historical rows matching no finite stylesheet animation skip getAnimations; animated mounts and class changes still finish", async () => {
  const sheet = page({ top: 0, height: 300 });
  const style = sheet.window.document.createElement("style");
  style.textContent = `
    .acpmux-row--enter { animation: row-in ${MOTION_MS.standard}ms ease-out; }
    .cv-fade-word { animation-name: word-in; animation-duration: ${MOTION_MS.micro}ms; }
    .cv-spinner { animation: spin 800ms linear infinite; }
  `;
  sheet.window.document.head.append(style);

  const doc = sheet.window.document;
  const active: Array<{ animation: ReturnType<typeof sheet.fade>; target: Element }> = [];
  let docReads = 0;
  (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
    docReads += 1;
    return active.map(({ animation, target }) => {
      Object.assign(animation.effect, { target });
      return animation as unknown as Animation;
    });
  };
  let elReads = 0;
  const origElGet = sheet.window.Element.prototype.getAnimations;
  sheet.window.Element.prototype.getAnimations = function (this: Element, opts?: GetAnimationsOptions) {
    elReads += 1;
    return origElGet.call(this, opts);
  };

  const stop = endOffscreenMotion(sheet.scroller);
  try {
    // Mounting 20 plain historical rows and an infinite spinner triggers zero getAnimations calls.
    for (let i = 0; i < 20; i += 1) {
      const row = sheet.add(sheet.scroller, "acpmux-row", { top: -3000 + i * 60, height: 60 });
      sheet.add(row, "acpmux-row__line", { top: -3000 + i * 60, height: 20 });
    }
    const spinRow = sheet.add(sheet.scroller, "acpmux-row", { top: -800, height: 60 });
    const spinner = sheet.add(spinRow, "cv-spinner", { top: -800, height: 20 });
    active.push({ animation: sheet.loop(), target: spinner });
    await sheet.flush();
    expect(docReads).toBe(0);
    expect(elReads).toBe(0);

    // A row with a stylesheet finite animation still triggers one document.getAnimations() scan and finishes.
    const entering = sheet.add(sheet.scroller, "acpmux-row acpmux-row--enter", { top: -600, height: 60 });
    const enterAnim = sheet.fade();
    active.push({ animation: enterAnim, target: entering });
    await sheet.flush();
    expect(docReads).toBe(1);
    expect(elReads).toBe(0);
    expect(enterAnim.finished).toBe(1);

    // A descendant matching a stylesheet finite animation finishes too.
    const hostRow = sheet.add(sheet.scroller, "acpmux-row", { top: -500, height: 60 });
    const word = sheet.add(hostRow, "cv-fade-word", { top: -500, height: 20 });
    const wordAnim = sheet.fade();
    active.push({ animation: wordAnim, target: word });
    await sheet.flush();
    expect(wordAnim.finished).toBe(1);

    // Inline style animation still finishes.
    const inlineRow = sheet.add(sheet.scroller, "acpmux-row", { top: -400, height: 60 });
    inlineRow.setAttribute("style", "top: -400px; height: 60px; animation: fade 200ms");
    const inlineAnim = sheet.fade();
    active.push({ animation: inlineAnim, target: inlineRow });
    await sheet.flush();
    expect(inlineAnim.finished).toBe(1);

    // A class mutation starting a CSS transition on an existing row is never skipped.
    const plainRow = sheet.add(sheet.scroller, "acpmux-row", { top: -300, height: 60 });
    await sheet.flush();
    const readsBeforeClass = docReads;
    const rollAnim = sheet.roll();
    active.push({ animation: rollAnim, target: plainRow });
    plainRow.classList.add("acpmux-row--working");
    await sheet.flush();
    expect(docReads).toBe(readsBeforeClass + 1);
    expect(rollAnim.finished).toBe(1);

    // An infinite animation firing animationstart forces zero getBoundingClientRect calls.
    const proto = sheet.window.HTMLElement.prototype;
    const origRect = proto.getBoundingClientRect;
    let rectReads = 0;
    proto.getBoundingClientRect = function (this: HTMLElement) {
      rectReads += 1;
      return origRect.call(this);
    };
    try {
      sheet.plays(spinner, sheet.loop());
      spinner.dispatchEvent(new sheet.window.Event("animationstart", { bubbles: true }));
      expect(rectReads).toBe(0);
    } finally {
      proto.getBoundingClientRect = origRect;
    }
  } finally {
    sheet.window.Element.prototype.getAnimations = origElGet;
    stop();
    sheet.close();
  }
});

test("large stylesheets defer CSSOM animation scan past initial load, then cache per sheet for flings", async () => {
  const sheet = page({ top: 0, height: 300 });
  const doc = sheet.window.document;
  const bigStyle = doc.createElement("style");
  const rules: string[] = [];
  for (let i = 0; i < 240; i += 1) rules.push(`.bench-rule-${i} { color: red; }`);
  rules.push(`.acpmux-row--enter { animation: row-in ${MOTION_MS.standard}ms ease-out; }`);
  bigStyle.textContent = rules.join("\n");
  doc.head.append(bigStyle);

  let docReads = 0;
  const active: Array<{ animation: ReturnType<typeof sheet.fade>; target: Element }> = [];
  (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
    docReads += 1;
    return active.map(({ animation, target }) => {
      Object.assign(animation.effect, { target });
      return animation as unknown as Animation;
    });
  };

  const stop = endOffscreenMotion(sheet.scroller);
  try {
    // First load: >200 uncached rules defers the CSSOM scan past first paint, falling back
    // conservatively to one document.getAnimations() pass on the initial load frame.
    const row1 = sheet.add(sheet.scroller, "acpmux-row", { top: -600, height: 60 });
    sheet.add(row1, "acpmux-row__line", { top: -600, height: 20 });
    await sheet.flush();
    expect(docReads).toBe(1);

    // Flush the post-paint deferred CSSOM scan (next rAF + setTimeout(0)) to populate the cache.
    await sheet.flush();

    // Subsequent historical row mounts now hit the cached selector with zero getAnimations calls.
    for (let i = 0; i < 10; i += 1) {
      const row = sheet.add(sheet.scroller, "acpmux-row", { top: -2000 + i * 60, height: 60 });
      sheet.add(row, "acpmux-row__line", { top: -2000 + i * 60, height: 20 });
    }
    await sheet.flush();
    expect(docReads).toBe(1);

    // Appending a small dynamic <style> reuses the cached big sheet and still skips plain rows.
    const dynStyle = doc.createElement("style");
    dynStyle.textContent = ".dynamic-plain { opacity: 1; }";
    doc.head.append(dynStyle);
    const row2 = sheet.add(sheet.scroller, "acpmux-row", { top: -900, height: 60 });
    sheet.add(row2, "acpmux-row__line", { top: -900, height: 20 });
    await sheet.flush();
    expect(docReads).toBe(1);

    // Real finite animations on newly mounted rows still finish offscreen.
    const entering = sheet.add(sheet.scroller, "acpmux-row acpmux-row--enter", { top: -700, height: 60 });
    const anim = sheet.fade();
    active.push({ animation: anim, target: entering });
    await sheet.flush();
    expect(docReads).toBe(2);
    expect(anim.finished).toBe(1);
  } finally {
    stop();
    sheet.close();
  }
});

test("animation: none rules (including Chromium shorthand serialization and universal *) never cause selector churn on historical mounts", async () => {
  const sheet = page({ top: 0, height: 300 });
  const doc = sheet.window.document;
  const style = doc.createElement("style");
  style.textContent = `
    :root[data-agent-motion="off"] * { animation: none; }
    .cv-worked .cv-command__bg { animation: none; }
    .acpmux-row--enter { animation: row-in ${MOTION_MS.standard}ms ease-out; }
  `;
  doc.head.append(style);

  // Emulate Chromium CSSOM serialization for `animation: none`: `animationName === "none"` while
  // `animation` shorthand serializes as `"auto ease 0s 1 normal none running none"`.
  const cssSheet = doc.styleSheets[0]!;
  for (let i = 0; i < cssSheet.cssRules.length; i += 1) {
    const rule = cssSheet.cssRules[i] as CSSStyleRule;
    if (rule.selectorText?.includes("cv-command__bg") || rule.selectorText?.includes("data-agent-motion")) {
      Object.defineProperty(rule.style, "animationName", { configurable: true, get: () => "none" });
      Object.defineProperty(rule.style, "animation", {
        configurable: true,
        get: () => "auto ease 0s 1 normal none running none",
      });
    }
  }

  let docReads = 0;
  const active: Array<{ animation: ReturnType<typeof sheet.fade>; target: Element }> = [];
  (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
    docReads += 1;
    return active.map(({ animation, target }) => {
      Object.assign(animation.effect, { target });
      return animation as unknown as Animation;
    });
  };

  const stop = endOffscreenMotion(sheet.scroller);
  const elProto = sheet.window.Element.prototype;
  const origMatches = elProto.matches;
  const origQuerySelector = elProto.querySelector;
  const origQuerySelectorAll = elProto.querySelectorAll;
  let matchesCalls = 0;
  let queryCalls = 0;
  try {
    // Prime the index with one row mount before counting steady-state fling calls.
    sheet.add(sheet.scroller, "acpmux-row", { top: -1200, height: 60 });
    await sheet.flush();

    elProto.matches = function (this: Element, selector: string) {
      matchesCalls += 1;
      return origMatches.call(this, selector);
    } as typeof elProto.matches;
    elProto.querySelector = function (this: Element, selector: string) {
      queryCalls += 1;
      return origQuerySelector.call(this, selector);
    };
    elProto.querySelectorAll = function (this: Element, selector: string) {
      queryCalls += 1;
      return origQuerySelectorAll.call(this, selector);
    };

    const mounted: HTMLElement[] = [];
    for (let i = 0; i < 30; i += 1) {
      const row = sheet.add(sheet.scroller, "acpmux-row", { top: -3000 + i * 60, height: 60 });
      const body = sheet.add(row, "cv-worked", { top: -3000 + i * 60, height: 40 });
      sheet.add(body, "cv-command__bg", { top: -3000 + i * 60, height: 20 });
      mounted.push(row);
    }
    await sheet.flush();
    for (const row of mounted) row.remove();
    await sheet.flush();

    expect(docReads).toBe(0);
    expect(matchesCalls).toBe(0);
    expect(queryCalls).toBe(0);
  } finally {
    elProto.matches = origMatches;
    elProto.querySelector = origQuerySelector;
    elProto.querySelectorAll = origQuerySelectorAll;
    stop();
    sheet.close();
  }
});

test("subject-indexed finite-animation lookup avoids querySelector on fling rows while catching class, attr, tag, and inline animations", async () => {
  const sheet = page({ top: 0, height: 300 });
  const doc = sheet.window.document;
  const style = doc.createElement("style");
  style.textContent = `
    .acpmux-row--enter { animation: row-in ${MOTION_MS.standard}ms ease-out; }
    :where([data-enter]:not([data-presence])) { animation: ui-enter ${MOTION_MS.micro}ms ease-out both; }
    .cv-worked--live[data-roll="odd"] > .cv-worked__count { animation: cv-roll-in-odd ${MOTION_MS.standard}ms ease-out both; }
    .cv-table-block.cv-enter tbody tr { animation: cv-enter-fade ${MOTION_MS.standard}ms ease-out backwards; }
    .cv-spinner { animation: cv-spin 800ms linear infinite; }
  `;
  doc.head.append(style);

  let docReads = 0;
  const active: Array<{ animation: ReturnType<typeof sheet.fade>; target: Element }> = [];
  (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
    docReads += 1;
    return active.map(({ animation, target }) => {
      Object.assign(animation.effect, { target });
      return animation as unknown as Animation;
    });
  };

  const stop = endOffscreenMotion(sheet.scroller);
  const elProto = sheet.window.Element.prototype;
  const origMatches = elProto.matches;
  const origQuerySelector = elProto.querySelector;
  let matchesCalls = 0;
  let queryCalls = 0;
  try {
    // Prime index.
    sheet.add(sheet.scroller, "acpmux-row", { top: -1500, height: 60 });
    await sheet.flush();

    elProto.matches = function (this: Element, selector: string) {
      matchesCalls += 1;
      return origMatches.call(this, selector);
    } as typeof elProto.matches;
    elProto.querySelector = function (this: Element, selector: string) {
      queryCalls += 1;
      return origQuerySelector.call(this, selector);
    };

    // Mount 25 historical rows with non-live `.cv-worked__count` and plain prose: zero querySelector
    // and zero getAnimations; matches only runs for the specific candidate `.cv-worked__count`.
    for (let i = 0; i < 25; i += 1) {
      // Build the row subtree detached before appending to the scroller, matching React virtualized mounts.
      const row = doc.createElement("div");
      row.className = "acpmux-row";
      row.style.top = `${-4000 + i * 60}px`;
      row.style.height = "60px";
      const prose = sheet.add(row, "cv-prose", { top: -4000 + i * 60, height: 20 });
      sheet.add(prose, "cv-p", { top: -4000 + i * 60, height: 20 });
      const worked = sheet.add(row, "cv-worked", { top: -4000 + i * 60, height: 20 });
      sheet.add(worked, "cv-worked__count", { top: -4000 + i * 60, height: 20 });
      sheet.scroller.append(row);
    }
    await sheet.flush();
    expect(queryCalls).toBe(0);
    expect(docReads).toBe(0);
    expect(matchesCalls).toBe(25);

    // Real finite animations across class, attribute, tag-with-ancestor, and inline style all finish.
    const rowAttr = sheet.add(sheet.scroller, "acpmux-row", { top: -800, height: 60 });
    const enterChild = sheet.add(rowAttr, "cv-card", { top: -800, height: 20 });
    enterChild.setAttribute("data-enter", "");
    const attrAnim = sheet.fade();
    active.push({ animation: attrAnim, target: enterChild });

    const rowRoll = sheet.add(sheet.scroller, "acpmux-row", { top: -700, height: 60 });
    const liveWorked = sheet.add(rowRoll, "cv-worked--live", { top: -700, height: 20 });
    liveWorked.setAttribute("data-roll", "odd");
    const rollCount = sheet.add(liveWorked, "cv-worked__count", { top: -700, height: 20 });
    const rollAnim = sheet.fade();
    active.push({ animation: rollAnim, target: rollCount });

    const rowTable = sheet.add(sheet.scroller, "acpmux-row", { top: -600, height: 60 });
    const tableBlock = sheet.add(rowTable, "cv-table-block cv-enter", { top: -600, height: 40 });
    const table = doc.createElement("table");
    const tbody = doc.createElement("tbody");
    const tr = doc.createElement("tr");
    tbody.append(tr);
    table.append(tbody);
    tableBlock.append(table);
    const trAnim = sheet.fade();
    active.push({ animation: trAnim, target: tr });

    await sheet.flush();
    expect(queryCalls).toBe(0);
    expect(attrAnim.finished).toBe(1);
    expect(rollAnim.finished).toBe(1);
    expect(trAnim.finished).toBe(1);
  } finally {
    elProto.matches = origMatches;
    elProto.querySelector = origQuerySelector;
    stop();
    sheet.close();
  }
});

test("active scroll frames coalesce transitionrun/animationstart to post-paint with zero synchronous layout, and non-paint/infinite events skip getAnimations", async () => {
  const sheet = page({ top: 0, height: 300 });
  const doc = sheet.window.document;
  const style = doc.createElement("style");
  style.textContent = `
    .cv-spinner { animation: cv-spin 800ms linear infinite; }
    .acpmux-row--enter { animation: row-in ${MOTION_MS.standard}ms ease-out; }
  `;
  doc.head.append(style);

  const offRow = sheet.add(sheet.scroller, "acpmux-row", { top: 600, height: 60 });
  const offActions = sheet.add(offRow, "cv-turn-actions", { top: 620, height: 20 });
  const offTime = sheet.add(offRow, "cv-turn-time", { top: 620, height: 20 });
  const onRow = sheet.add(sheet.scroller, "acpmux-row", { top: 100, height: 60 });
  const onActions = sheet.add(onRow, "cv-turn-actions", { top: 120, height: 20 });
  const spinRow = sheet.add(sheet.scroller, "acpmux-row", { top: 700, height: 60 });
  const spinner = sheet.add(spinRow, "cv-spinner", { top: 700, height: 20 });

  const active: Array<{ animation: ReturnType<typeof sheet.fade>; target: Element }> = [];
  let docReads = 0;
  (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
    docReads += 1;
    return active.map(({ animation, target }) => {
      Object.assign(animation.effect, { target });
      return animation as unknown as Animation;
    });
  };
  let elReads = 0;
  const origElGet = sheet.window.Element.prototype.getAnimations;
  sheet.window.Element.prototype.getAnimations = function (this: Element, opts?: GetAnimationsOptions) {
    elReads += 1;
    return origElGet.call(this, opts);
  };
  const proto = sheet.window.HTMLElement.prototype;
  const origRect = proto.getBoundingClientRect;
  let rectReads = 0;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    rectReads += 1;
    return origRect.call(this);
  };

  const stop = endOffscreenMotion(sheet.scroller);
  try {
    // Prime the stylesheet index once so `infiniteOnlyNames` knows `cv-spin`.
    sheet.add(sheet.scroller, "acpmux-row", { top: -1000, height: 60 });
    await sheet.flush();
    docReads = 0;
    elReads = 0;
    rectReads = 0;

    // 1. Even while idle, non-paint transitionrun (`height`) and infinite-only animationstart (`cv-spin`)
    // skip `getAnimations` and `getBoundingClientRect` completely.
    const heightEv = new sheet.window.Event("transitionrun", { bubbles: true });
    Object.defineProperty(heightEv, "propertyName", { value: "height" });
    offActions.dispatchEvent(heightEv);

    const spinEv = new sheet.window.Event("animationstart", { bubbles: true });
    Object.defineProperty(spinEv, "animationName", { value: "cv-spin" });
    spinner.dispatchEvent(spinEv);

    expect(docReads).toBe(0);
    expect(elReads).toBe(0);
    expect(rectReads).toBe(0);

    // 2. During an active scroll frame, multiple hover `transitionrun` events do ZERO synchronous
    // `getAnimations` or `getBoundingClientRect` calls, then coalesce into one post-paint flat scan.
    const offActionAnim = sheet.roll();
    const offTimeAnim = sheet.roll();
    const onActionAnim = sheet.roll();
    active.push(
      { animation: offActionAnim, target: offActions },
      { animation: offTimeAnim, target: offTime },
      { animation: onActionAnim, target: onActions },
    );

    sheet.scroller.dispatchEvent(new sheet.window.Event("scroll"));
    for (const el of [offActions, offTime, onActions]) {
      const ev = new sheet.window.Event("transitionrun", { bubbles: true });
      Object.defineProperty(ev, "propertyName", { value: "opacity" });
      el.dispatchEvent(ev);
    }

    // Zero synchronous style/layout work inside the scroll-frame event dispatch!
    expect(docReads).toBe(0);
    expect(elReads).toBe(0);
    expect(rectReads).toBe(0);

    // Flush the frame + post-paint callback: one flat `doc.getAnimations()` finishes offscreen motions
    // and leaves the visible motion running.
    await sheet.flush();
    await sheet.flush();
    expect(docReads).toBe(1);
    expect(elReads).toBe(0);
    expect(offActionAnim.finished).toBe(1);
    expect(offTimeAnim.finished).toBe(1);
    expect(onActionAnim.finished).toBe(0);
  } finally {
    proto.getBoundingClientRect = origRect;
    sheet.window.Element.prototype.getAnimations = origElGet;
    stop();
    sheet.close();
  }
});

test("many stylesheets reuse O(1) head-epoch cache across fling mounts and invalidate when a new style tag is appended", async () => {
  const sheet = page({ top: 0, height: 300 });
  const doc = sheet.window.document;
  for (let i = 0; i < 12; i += 1) {
    const s = doc.createElement("style");
    s.textContent = `.many-sheet-${i} { color: red; }`;
    doc.head.append(s);
  }

  let docReads = 0;
  const active: Array<{ animation: ReturnType<typeof sheet.fade>; target: Element }> = [];
  (doc as unknown as { getAnimations: () => Animation[] }).getAnimations = () => {
    docReads += 1;
    return active.map(({ animation, target }) => {
      Object.assign(animation.effect, { target });
      return animation as unknown as Animation;
    });
  };

  const stop = endOffscreenMotion(sheet.scroller);
  try {
    // Prime index on first mount.
    sheet.add(sheet.scroller, "acpmux-row", { top: -1500, height: 60 });
    await sheet.flush();
    expect(docReads).toBe(0);

    // Wrap `cssRules` getter on sheet 0 to verify steady-state mounts do not walk all sheets.
    const firstSheet = doc.styleSheets[0]!;
    const origRules = firstSheet.cssRules;
    let ruleReads = 0;
    Object.defineProperty(firstSheet, "cssRules", {
      configurable: true,
      get() {
        ruleReads += 1;
        return origRules;
      },
    });

    for (let i = 0; i < 5; i += 1) {
      sheet.add(sheet.scroller, "acpmux-row", { top: -2000 + i * 60, height: 60 });
      await sheet.flush();
    }
    expect(ruleReads).toBe(0);
    expect(docReads).toBe(0);

    // Appending a new `<style>` with a finite animation invalidates the cache immediately.
    const lateStyle = doc.createElement("style");
    lateStyle.textContent = `.late-enter { animation: late-in ${MOTION_MS.standard}ms ease-out; }`;
    doc.head.append(lateStyle);

    const entering = sheet.add(sheet.scroller, "acpmux-row late-enter", { top: -900, height: 60 });
    const anim = sheet.fade();
    active.push({ animation: anim, target: entering });
    await sheet.flush();
    expect(docReads).toBe(1);
    expect(anim.finished).toBe(1);
  } finally {
    stop();
    sheet.close();
  }
});
