import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { BottomPin } from "./bottomPin";

/// A scroller whose layout reads are counted: scrollHeight and clientHeight are what a scroll handler
/// must not read.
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
    expect(pin.pinned).toBe(false);
    runFrame();
    expect(box.reads).toBe(2);
    expect(pin.pinned).toBe(false);
  });

  test("content appended between the scroll and the frame keeps the pin", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    // The owner's commit: a row streams in and, pinned, it follows it (as SubagentTranscript and the
    // worktree setup log do in their layout effects).
    const append = (grow: number) => {
      box.scrollHeight += grow;
      if (pin.pinned) {
        box.scrollTop = box.scrollHeight - box.clientHeight;
        pin.measure(node);
      }
    };
    pin.measure(node);
    box.scrollTop = 796; // a nudge that stays at the bottom
    pin.scrolled(node);
    expect(pin.pinned).toBe(true);
    append(400); // before the frame
    runFrame();
    expect(pin.pinned).toBe(true);
    expect(box.scrollTop).toBe(1200);
    append(400);
    expect(box.scrollTop).toBe(1600);
  });

  test("scrolling up leaves the bottom at once: a row committed before the frame does not yank back", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    box.scrollTop = 500;
    pin.scrolled(node);
    expect(pin.pinned).toBe(false);
    box.scrollHeight = 1400; // the owner's commit sees pinned false and leaves scrollTop alone
    runFrame();
    expect(pin.pinned).toBe(false);
    expect(box.scrollTop).toBe(500);
  });

  test("content that shrank under the reader reads as the bottom in the frame", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8, false);
    pin.measure(node);
    box.scrollHeight = 600; // a fold closed; the browser clamps scrollTop to the new bottom
    box.scrollTop = 400;
    pin.scrolled(node);
    runFrame();
    expect(pin.pinned).toBe(true);
  });

  test("near a bottom that grew unmeasured, the frame takes the pin away", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8, false);
    pin.measure(node);
    box.scrollHeight = 1400; // rows mounted below with no measure
    box.scrollTop = 796; // where the old bottom was
    pin.scrolled(node);
    runFrame();
    expect(pin.pinned).toBe(false);
  });

  test("scrolling back down to a bottom that grew unmeasured pins", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    pin.measure(node);
    box.scrollTop = 300;
    pin.scrolled(node);
    runFrame();
    expect(pin.pinned).toBe(false);
    box.scrollHeight = 1400;
    box.scrollTop = 1200;
    pin.scrolled(node);
    expect(pin.pinned).toBe(true);
    runFrame();
    expect(pin.pinned).toBe(true);
  });

  test("with no range measured yet, the frame decides", () => {
    const { box, node } = scroller(1000, 200);
    const pin = new BottomPin(8);
    box.scrollTop = 100;
    pin.scrolled(node);
    expect(pin.pinned).toBe(true);
    runFrame();
    expect(pin.pinned).toBe(false);
  });

  test("afterFrame runs once in the frame, after the read", () => {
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
