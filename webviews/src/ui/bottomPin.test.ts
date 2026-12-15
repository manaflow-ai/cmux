import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { BottomPin } from "./bottomPin";

/// A scroller whose layout reads are counted: in Chromium scrollTop, scrollHeight and clientHeight
/// each lay out whatever is dirty, and a scroll handler must read none of them.
function scroller(scrollHeight: number, clientHeight: number) {
  const box = { scrollHeight, clientHeight, scrollTop: 0, reads: 0 };
  const node = {
    get scrollHeight() {
      box.reads++;
      return box.scrollHeight;
    },
    get clientHeight() {
      box.reads++;
      return box.clientHeight;
    },
    get scrollTop() {
      box.reads++;
      return box.scrollTop;
    },
  } as unknown as HTMLElement;
  return { box, node };
}

let frames: Array<() => void> = [];
const realRaf = globalThis.requestAnimationFrame;
const realCancel = globalThis.cancelAnimationFrame;
beforeEach(() => {
  frames = [];
  globalThis.requestAnimationFrame = ((callback: FrameRequestCallback) => {
    frames.push(() => callback(0));
    return frames.length;
  }) as typeof requestAnimationFrame;
  globalThis.cancelAnimationFrame = (() => {}) as typeof cancelAnimationFrame;
});
afterEach(() => {
  globalThis.requestAnimationFrame = realRaf;
  globalThis.cancelAnimationFrame = realCancel;
});
const runFrame = () => {
  const now = frames;
  frames = [];
  for (const frame of now) frame();
};

/// The owner's commit, as SubagentTranscript and the worktree setup log do it in a layout effect: a
/// row streams in; pinned, it follows the row to the new bottom; then it measures.
function commit(
  box: { scrollHeight: number; clientHeight: number; scrollTop: number },
  node: HTMLElement,
  pin: BottomPin,
  grow: number,
) {
  box.scrollHeight += grow;
  if (pin.pinnedAt(node)) box.scrollTop = box.scrollHeight - box.clientHeight;
  pin.measure(node);
}

describe("BottomPin", () => {
  test("a scroll event reads no layout; the frame reads it once for many events", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    box.reads = 0;
    for (let top = 790; top >= 700; top -= 10) {
      box.scrollTop = top;
      pin.scrolled(node);
    }
    expect(box.reads).toBe(0);
    runFrame();
    expect(box.reads).toBe(3);
    expect(pin.pinned).toBe(false);
  });

  test("content appended between the scroll and the frame keeps the pin", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    box.scrollTop = 796; // a nudge that stays at the bottom
    pin.scrolled(node);
    commit(box, node, pin, 400); // before the frame
    expect(box.scrollTop).toBe(1200);
    runFrame();
    expect(pin.pinned).toBe(true);
    commit(box, node, pin, 400);
    expect(box.scrollTop).toBe(1600);
  });

  test("a scroll up is not undone by a row committed before the frame", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    box.scrollTop = 500;
    pin.scrolled(node);
    commit(box, node, pin, 400);
    expect(box.scrollTop).toBe(500);
    runFrame();
    expect(pin.pinned).toBe(false);
  });

  test("with no commit before the frame, the frame decides", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    box.scrollTop = 500;
    pin.scrolled(node);
    expect(pin.pinned).toBe(true); // undecided until the frame
    runFrame();
    expect(pin.pinned).toBe(false);
    box.scrollTop = 800;
    pin.scrolled(node);
    runFrame();
    expect(pin.pinned).toBe(true);
  });

  test("content that shrank under the reader reads as the bottom", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8, false);
    pin.measure(node);
    box.scrollHeight = 600; // a fold closed; the browser clamps scrollTop to the new bottom
    box.scrollTop = 400;
    pin.scrolled(node);
    runFrame();
    expect(pin.pinned).toBe(true);
  });

  test("where the old bottom was, under rows that grew in since, is not the bottom", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8, false);
    pin.measure(node);
    box.scrollHeight = 1400; // rows mounted below with no commit of the owner's
    box.scrollTop = 796;
    pin.scrolled(node);
    runFrame();
    expect(pin.pinned).toBe(false);
  });

  test("afterFrame runs once in the frame, after the answer", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    const seen: boolean[] = [];
    box.scrollTop = 100;
    pin.scrolled(node, () => seen.push(pin.pinned));
    pin.scrolled(node, () => seen.push(pin.pinned));
    runFrame();
    expect(seen).toEqual([false]);
  });
});
