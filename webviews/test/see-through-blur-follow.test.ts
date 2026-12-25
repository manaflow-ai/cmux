// The see-through blur's follow loop (src/ui/glass/seeThroughBlur.ts) under the rail's preview card,
// which moves to the next row by its own inline transform about every 40 ms of a sweep (Leo,
// 2026-11-04: "hover previews kinda lag across me hovering over the sidebar stuff :("). Each move
// restarted the loop that follows a fade or a resize until STABLE_FRAMES unchanged frames, so through
// a sweep it never stopped: every frame re-read the card's rect and style and the transcript's rect.
// A move by the surface's inline style is final when written: one frame measures it. A CSS transition
// (transitionrun) and a resize still follow until they settle.
//
// jsdom has no layout or Chromium backdrop: the window says it draws backdrops over the page (as a
// see-through Chromium page does), the surface's rect follows its transform, and frames run when the
// test says.
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "./support/importWithDom";

const { attachSeeThroughBlur, KEEPS_UNDERLAY_ATTRIBUTE, OVER_ATTRIBUTE, UNDER_ATTRIBUTE, seeThroughBlurApplies } =
  await importWithDom(() => import("../src/ui/glass/seeThroughBlur"));

const dom = new JSDOM(
  "<!doctype html><html data-cmux-see-through><div id=layer><div id=rows></div><div id=card></div><div id=positioner><div id=popup></div></div></div></html>",
  {
    pretendToBeVisual: true,
  },
);
const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
const queued = new Map<number, FrameRequestCallback>();
/// Every ResizeObserver's callback, so a test can deliver a resize notification.
const resizeCallbacks: (() => void)[] = [];
/// Tasks posted through a MessageChannel, which run after the frame renders.
const posted: (() => void)[] = [];
/// A MessageChannel whose message is a task the test runs after the frame's callbacks.
class PostedChannel {
  port1: { onmessage: (() => void) | null; close(): void } = { onmessage: null, close() {} };
  port2 = { postMessage: () => void posted.push(() => this.port1.onmessage?.()) };
}
/// Where the card's rect was read: in a frame's animation callbacks (before its style and layout) or
/// in a task after it rendered.
let phase: "frame" | "after" | "other" = "other";
const readsIn = { frame: 0, after: 0, other: 0 };
let lastFrame = 0;
Object.assign(win, {
  CSS: { supports: (property: string) => property !== "-webkit-backdrop-filter" },
  ResizeObserver: class {
    constructor(callback: () => void) {
      resizeCallbacks.push(callback);
    }
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: (callback: FrameRequestCallback) => {
    queued.set(++lastFrame, callback);
    return lastFrame;
  },
  cancelAnimationFrame: (handle: number) => void queued.delete(handle),
});
afterAll(() => dom.window.close());

const document = dom.window.document;
const rows = document.getElementById("rows")!;
const card = document.getElementById("card")!;
const rect = (x: number, y: number, width: number, height: number) =>
  ({ x, y, left: x, top: y, width, height, right: x + width, bottom: y + height, toJSON() {} }) as DOMRect;
rows.getBoundingClientRect = () => rect(0, 0, 800, 600);
/// The card's measures: each pass of the loop reads its rect once.
let measures = 0;
card.getBoundingClientRect = () => {
  measures += 1;
  readsIn[phase] += 1;
  const y = Number(/translate3d\([^,]+,\s*([-\d.]+)px/.exec(card.style.transform)?.[1] ?? 0);
  return rect(40, y, 300, 120);
};
card.style.transform = "translate3d(40px, 0px, 0)";

/// Lets the style's mutation record reach its observer, then runs every frame asked for until none is.
async function frames(): Promise<number> {
  await Promise.resolve();
  let ran = 0;
  for (let round = 0; round < 20 && (queued.size > 0 || posted.length > 0); round += 1) {
    const due = [...queued.values()];
    queued.clear();
    phase = "frame";
    for (const callback of due) callback(0);
    await Promise.resolve();
    if (due.length > 0) ran += 1;
    phase = "after";
    for (const task of posted.splice(0)) task();
    phase = "other";
  }
  return ran;
}
/// The hole's top in the rows' box, as the rows' filter has it.
const holeTop = () => Number(document.querySelector("filter feGaussianBlur")?.getAttribute("y") ?? Number.NaN);

test("a surface moved by its inline transform measures once, and its hole moves with it", async () => {
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    await frames();
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(true);
    expect(holeTop()).toBe(0);
    const passes: number[] = [];
    for (const y of [40, 80, 120, 160]) {
      measures = 0;
      card.style.transform = `translate3d(40px, ${y}px, 0)`;
      await frames();
      passes.push(measures);
      expect(holeTop()).toBe(y);
    }
    expect(passes).toEqual([1, 1, 1, 1]);
  } finally {
    detach();
  }
});

test("a transition on the surface still follows until it settles", async () => {
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    await frames();
    measures = 0;
    card.dispatchEvent(new dom.window.Event("transitionrun"));
    // Nothing moved: STABLE_FRAMES (3) unchanged frames, each a measure.
    expect(await frames()).toBe(3);
    expect(measures).toBe(3);
  } finally {
    detach();
  }
});

// A hover card's popup is placed by its positioner (Base UI writes the positioner's inline style, on
// scroll too), not by its own style: the hole follows the positioner. A card on a page with nothing
// it can blur (the changelog's pull request cards) keeps its underlay.
const positioner = document.getElementById("positioner")!;
const popup = document.getElementById("popup")!;
popup.getBoundingClientRect = () => {
  const y = Number(/translate\([^,]+,\s*([-\d.]+)px/.exec(positioner.style.transform)?.[1] ?? 0);
  return rect(40, y, 300, 120);
};
positioner.style.transform = "translate(40px, 100px)";

test("a popup moved by its positioner's inline style moves its hole with it", async () => {
  const detach = attachSeeThroughBlur(popup, () => [rows]);
  try {
    await frames();
    expect(holeTop()).toBe(100);
    positioner.style.transform = "translate(40px, 180px)";
    await frames();
    expect(holeTop()).toBe(180);
  } finally {
    detach();
  }
});

test("a surface with nothing it can blur keeps its underlay", async () => {
  const detach = attachSeeThroughBlur(popup, () => []);
  try {
    await frames();
    expect(popup.hasAttribute(OVER_ATTRIBUTE)).toBe(false);
  } finally {
    detach();
  }
});

// A short pane's Session Info reaches down over the composer, which no filter may blur: the card keeps
// its underlay there, and says so, so the App's glass drawn under the page does not clear it (glass.css).
test("a surface over an element it may not blur says it keeps its underlay, until it moves off", async () => {
  const dock = document.createElement("div");
  document.getElementById("layer")!.append(dock);
  dock.getBoundingClientRect = () => rect(0, 500, 800, 100);
  card.style.transform = "translate3d(40px, 420px, 0)";
  const detach = attachSeeThroughBlur(card, () => [rows], { keepUnderlayOver: () => [dock] });
  try {
    await frames();
    expect(card.hasAttribute(KEEPS_UNDERLAY_ATTRIBUTE)).toBe(true);
    expect(card.hasAttribute(OVER_ATTRIBUTE)).toBe(false);
    card.style.transform = "translate3d(40px, 100px, 0)";
    await frames();
    expect(card.hasAttribute(KEEPS_UNDERLAY_ATTRIBUTE)).toBe(false);
    expect(card.hasAttribute(OVER_ATTRIBUTE)).toBe(true);
    card.style.transform = "translate3d(40px, 420px, 0)";
    await frames();
  } finally {
    detach();
    dock.remove();
    card.style.transform = "translate3d(40px, 0px, 0)";
  }
  expect(card.hasAttribute(KEEPS_UNDERLAY_ATTRIBUTE)).toBe(false);
});

// Under a streaming reply every frame's style and layout are dirty when its animation callbacks run:
// a read there forces both for the whole transcript (the #71090 trace: 58 recalcs, 37 ms of 1000
// turns). A move measures once after the frame renders, and a resize in its notification, which comes
// after layout: neither reads in a frame's callbacks.
test("a move measures once after the frame renders, never in its animation callbacks", async () => {
  Object.assign(win, { MessageChannel: PostedChannel });
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    await frames();
    for (const y of [40, 80]) {
      readsIn.frame = readsIn.after = 0;
      card.style.transform = `translate3d(40px, ${y}px, 0)`;
      await frames();
      expect(readsIn).toMatchObject({ frame: 0, after: 1 });
      expect(holeTop()).toBe(y);
    }
  } finally {
    detach();
    Reflect.deleteProperty(win, "MessageChannel");
    card.style.transform = "translate3d(40px, 0px, 0)";
    await frames();
  }
});

test("a resize measures in its notification, and asks for no frames", async () => {
  resizeCallbacks.length = 0;
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    await frames();
    expect(resizeCallbacks.length).toBe(1);
    measures = 0;
    readsIn.frame = 0;
    resizeCallbacks[0]!();
    expect(measures).toBe(1);
    expect(queued.size).toBe(0);
    expect(await frames()).toBe(0);
    expect(readsIn.frame).toBe(0);
  } finally {
    detach();
  }
});

test("when data-cmux-see-through is off, non-hover-card surfaces stay dormant with zero layout reads or MessageChannel wakeups", async () => {
  let channelConstructs = 0;
  class CountingChannel extends PostedChannel {
    constructor() {
      super();
      channelConstructs += 1;
    }
  }
  document.documentElement.removeAttribute("data-cmux-see-through");
  Object.assign(win, { MessageChannel: CountingChannel });
  resizeCallbacks.length = 0;
  measures = 0;
  readsIn.frame = readsIn.after = readsIn.other = 0;
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    expect(seeThroughBlurApplies(document, win, "")).toBe(false);
    expect(document.querySelectorAll("svg").length).toBe(0);
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(false);
    expect(card.hasAttribute(OVER_ATTRIBUTE)).toBe(false);
    expect(resizeCallbacks.length).toBe(0);
    expect(measures).toBe(0);
    expect(channelConstructs).toBe(0);

    // Moving the surface, firing transitions, and draining frames must perform zero reads or work.
    for (const y of [40, 80, 120]) {
      card.style.transform = `translate3d(40px, ${y}px, 0)`;
      card.dispatchEvent(new dom.window.Event("transitionrun"));
      await frames();
    }
    expect(measures).toBe(0);
    expect(channelConstructs).toBe(0);
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(false);

    // Toggling data-cmux-see-through ON activates immediately and follows moves via one reused MessageChannel.
    document.documentElement.setAttribute("data-cmux-see-through", "");
    await frames();
    expect(seeThroughBlurApplies(document, win, "")).toBe(true);
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(true);
    expect(card.hasAttribute(OVER_ATTRIBUTE)).toBe(true);
    expect(holeTop()).toBe(120);

    for (const y of [160, 200, 240]) {
      readsIn.frame = readsIn.after = 0;
      card.style.transform = `translate3d(40px, ${y}px, 0)`;
      await frames();
      expect(readsIn).toMatchObject({ frame: 0, after: 1 });
      expect(holeTop()).toBe(y);
    }
    // Single MessageChannel reused across all moves.
    expect(channelConstructs).toBe(1);

    // Toggling data-cmux-see-through OFF tears down cleanly (no SVG, no attributes, no further reads).
    document.documentElement.removeAttribute("data-cmux-see-through");
    await frames();
    expect(document.querySelectorAll("svg").length).toBe(0);
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(false);
    expect(card.hasAttribute(OVER_ATTRIBUTE)).toBe(false);
    measures = 0;
    card.style.transform = "translate3d(40px, 280px, 0)";
    await frames();
    expect(measures).toBe(0);
  } finally {
    detach();
    document.documentElement.setAttribute("data-cmux-see-through", "");
    Reflect.deleteProperty(win, "MessageChannel");
    card.style.transform = "translate3d(40px, 0px, 0)";
    await frames();
  }
});

test("hover-card owner stays active without data-cmux-see-through, but goes dormant under lens or glass=off", async () => {
  document.documentElement.removeAttribute("data-cmux-see-through");
  const detach = attachSeeThroughBlur(card, () => [rows], { owner: "hover-card" });
  try {
    await frames();
    expect(seeThroughBlurApplies(document, win, "hover-card")).toBe(true);
    expect(rows.getAttribute(UNDER_ATTRIBUTE)).toBe("hover-card");

    // Lens active -> dormant.
    document.documentElement.setAttribute("data-glass-lens", "");
    await frames();
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(false);
    expect(document.querySelectorAll("svg").length).toBe(0);

    // Lens cleared -> active again.
    document.documentElement.removeAttribute("data-glass-lens");
    await frames();
    expect(rows.getAttribute(UNDER_ATTRIBUTE)).toBe("hover-card");

    // Liquid Glass off -> dormant.
    document.documentElement.setAttribute("data-glass", "off");
    await frames();
    expect(rows.hasAttribute(UNDER_ATTRIBUTE)).toBe(false);
  } finally {
    detach();
    document.documentElement.removeAttribute("data-glass-lens");
    document.documentElement.removeAttribute("data-glass");
    document.documentElement.setAttribute("data-cmux-see-through", "");
    await frames();
  }
});

test("vertical position-only moves skip redundant href/size filter attribute writes", async () => {
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    await frames();
    const feImage = document.querySelector("filter feImage[result=hole]")!;
    let hrefWrites = 0;
    let yWrites = 0;
    const origSetAttr = feImage.setAttribute.bind(feImage);
    feImage.setAttribute = (name: string, value: string) => {
      if (name === "href") hrefWrites += 1;
      if (name === "y") yWrites += 1;
      return origSetAttr(name, value);
    };
    try {
      for (const y of [40, 80, 120]) {
        card.style.transform = `translate3d(40px, ${y}px, 0)`;
        await frames();
      }
      expect(hrefWrites).toBe(0);
      expect(yWrites).toBe(3);
      expect(holeTop()).toBe(120);
    } finally {
      feImage.setAttribute = origSetAttr;
    }
  } finally {
    detach();
    card.style.transform = "translate3d(40px, 0px, 0)";
    await frames();
  }
});
