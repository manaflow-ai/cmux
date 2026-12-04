// https://github.com/manaflow-ai/cmux/issues/65781: "it drags left and right even when im not mouse
// down". A range slider's press ends on its release, and on a release the page never hears (a move
// with no button down, or the window's blur): that one also ends the engine's own thumb drag, which a
// disabled toggle does in WebKit and Chromium alike, and cancels the press on the input.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../test/support/importWithDom";

const { watchRangePress } = await importWithDom(() => import("./rangeRelease"));

let dom: JSDOM | undefined;
afterEach(() => {
  dom?.window.close();
  dom = undefined;
});

function slider() {
  dom = new JSDOM(`<!doctype html><body><input id="r" type="range" min="0" max="100" value="50"></body>`);
  const win = dom.window;
  const input = win.document.getElementById("r") as HTMLInputElement;
  // Every value `disabled` is set to: the toggle that ends the engine's thumb drag.
  const disabledWrites: boolean[] = [];
  const own = Object.getOwnPropertyDescriptor(win.HTMLInputElement.prototype, "disabled")!;
  Object.defineProperty(input, "disabled", {
    get: () => own.get!.call(input),
    set: (value: boolean) => {
      disabledWrites.push(value);
      own.set!.call(input, value);
    },
  });
  const move = (buttons: number) =>
    win.document.dispatchEvent(new win.MouseEvent("mousemove", { bubbles: true, buttons }));
  // The slider's own drag ends on the cancel the lost release sends it.
  const cancels = { count: 0 };
  input.addEventListener("pointercancel", () => cancels.count++);
  return { win, input, disabledWrites, move, cancels };
}

test("a move with no button down after the press is a lost release: the thumb drag ends", () => {
  const { input, disabledWrites, move, cancels } = slider();
  watchRangePress(input);
  // The drag: the button is still down.
  move(1);
  expect(cancels.count).toBe(0);
  expect(disabledWrites).toEqual([]);
  // The release went elsewhere: the next move has no button.
  move(0);
  expect(cancels.count).toBe(1);
  expect(disabledWrites).toEqual([true, false]);
  expect(input.disabled).toBe(false);
  // Ended once: later moves are hover.
  move(0);
  expect(cancels.count).toBe(1);
});

test("a release the page hears ends the watch: later buttonless moves are plain hover", () => {
  const { win, input, disabledWrites, move, cancels } = slider();
  watchRangePress(input);
  input.dispatchEvent(new win.MouseEvent("mouseup", { bubbles: true }));
  move(0);
  expect(cancels.count).toBe(0);
  expect(disabledWrites).toEqual([]);
});

test("the window's blur mid-press is a lost release", () => {
  const { win, input, disabledWrites, cancels } = slider();
  watchRangePress(input);
  win.dispatchEvent(new win.Event("blur"));
  expect(cancels.count).toBe(1);
  expect(disabledWrites).toEqual([true, false]);
});

test("a disabled slider stays disabled", () => {
  const { input, disabledWrites, move, cancels } = slider();
  input.disabled = true;
  disabledWrites.length = 0;
  watchRangePress(input);
  move(0);
  expect(cancels.count).toBe(1);
  expect(disabledWrites).toEqual([]);
  expect(input.disabled).toBe(true);
});
