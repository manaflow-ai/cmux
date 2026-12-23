// l10n-allow-file: test fixtures.
// Metal only: the prompt rail beside the app's transcript is the page's, and what would move the page's unseen transcript moves
// the app's (moveApp.ts, useAppMoves.ts, overTranscript.ts).
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import {
  metalRowsHarness,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { SimBuilder } from "../sim/script";
import { forwardWheel } from "../wheelPassThrough";
import { moveApp } from "./moveApp";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

/** A turn that is over, in a pane whose transcript the app alone draws. */
async function chat(options?: HarnessOptions) {
  const scenario = new SimBuilder("rail", "a chat with a rail")
    .prompt("Water the ferns.")
    .say("Done.")
    .turnEnd()
    .build();
  const pane = (open = await metalRowsHarness(scenario, options));
  pane.dom.window.document.documentElement.dataset.metalTranscript = "solo";
  const rows = () => pane.at(scenario.steps.length - 1);
  return { pane, rows, page: pane.dom.window.document };
}

type Box = { left: number; top: number; right: number; bottom: number };
const boxed = (element: HTMLElement, box: Box) =>
  Object.assign(element, {
    getBoundingClientRect: () => ({ ...box, width: box.right - box.left, height: box.bottom - box.top }) as DOMRect,
  });

test("a jump of the rail goes to the app once it has the row, and a scroll after it takes its place", async () => {
  const { pane, rows } = await chat();
  const [prompt] = await rows();
  const went = () => pane.app.went.splice(0).map(({ go }) => go);
  const move = async (...moves: Parameters<typeof moveApp>[0][]) => {
    await act(async () => moves.forEach((one) => expect(moveApp(one)).toBe(true)));
    await pane.settle();
    return went();
  };
  expect(await move({ rowId: prompt!.row ?? prompt!.id, under: 35, flash: true })).toEqual([
    { row: prompt!.id, under: 35, flash: true },
  ]);
  expect(await move({ rowId: "not-here", under: 35 })).toEqual([]);
  // The reader scrolled on before it was there. What they scroll until the app is told of it adds up.
  expect(await move({ by: 40, glide: true }, { by: 40, glide: true }, { by: -10 })).toEqual([{ by: 70 }]);
  // Side by side the page's transcript is its own.
  pane.dom.window.document.documentElement.dataset.metalTranscript = "split";
  await pane.settle();
  expect(moveApp({ by: 40 })).toBe(false);
});

test("a wheel over what the page draws in its transcript's place scrolls the app's", async () => {
  const { pane, rows, page } = await chat();
  await rows();
  const scroller = page.createElement("div");
  scroller.className = "acpmux-scroll";
  scroller.innerHTML = '<nav class="acpmux-minimap__rail"><i></i></nav>';
  Object.defineProperty(scroller, "clientHeight", { value: 600 });
  page.body.append(scroller);
  const { WheelEvent: Wheel } = pane.dom.window;
  const scope = globalThis as Record<string, unknown>;
  const had = scope.WheelEvent;
  scope.WheelEvent = Wheel;
  const says = async (send: (event: WheelEvent) => void, init: WheelEventInit) => {
    const event = new Wheel("wheel", { bubbles: true, cancelable: true, ...init }) as WheelEvent;
    await act(async () => send(event));
    await pane.settle();
    return [event.defaultPrevented, ...pane.app.went.splice(0).map(({ go }) => go)];
  };
  try {
    const over = (event: WheelEvent) => void scroller.querySelector("i")!.dispatchEvent(event);
    // A trackpad's, a notch of a mouse's (lines), a page's worth.
    expect(await says(over, { deltaY: 12.5 })).toEqual([true, { by: 12.5 }]);
    expect(await says(over, { deltaY: -3, deltaMode: 1 })).toEqual([true, { by: -48, glide: true }]);
    // Sideways or a pinch: not the transcript's.
    expect(await says(over, { deltaX: 20, deltaY: 4 })).toEqual([false]);
    expect(await says(over, { deltaY: 9, ctrlKey: true })).toEqual([false]);
    // Over Jump to latest, whose wheel the page hands to its scroller.
    expect(await says((event) => forwardWheel(scroller, event), { deltaY: 30 })).toEqual([false, { by: 30 }]);
    expect(scroller.scrollTop).toBe(0);
  } finally {
    if (had === undefined) delete scope.WheelEvent;
    else scope.WheelEvent = had;
  }
});

test("the app leaves the rail its place as far as the text, and the ticks that reach into it", async () => {
  const { pane, rows, page } = await chat();
  await rows();
  const scroller = boxed(page.createElement("div"), { left: 0, top: 0, right: 500, bottom: 700 });
  scroller.className = "acpmux-scroll";
  scroller.innerHTML =
    '<nav class="acpmux-minimap"><div class="acpmux-minimap__strip"></div><div class="acpmux-minimap__rail" data-gutter="30"><b class="acpmux-minimap__bar"></b><b class="acpmux-minimap__bar"></b></div></nav>';
  const [strip, rail, near, far] = [...scroller.querySelectorAll<HTMLElement>("nav > div, b")] as [
    HTMLElement,
    HTMLElement,
    HTMLElement,
    HTMLElement,
  ];
  boxed(strip, { left: 0, top: 100, right: 30, bottom: 600 });
  boxed(rail, { left: 10, top: 200, right: 46, bottom: 400 });
  boxed(near, { left: 18, top: 210, right: 44, bottom: 212 });
  boxed(far, { left: 18, top: 220, right: 28, bottom: 222 });
  let frames = 0;
  const { requestAnimationFrame: ask } = pane.dom.window;
  pane.dom.window.requestAnimationFrame = (run) => {
    frames += 1;
    return ask.call(pane.dom.window, run);
  };
  page.body.append(scroller);
  const boxes = async (count: number) =>
    (await pane.over(count)).map(({ left, top, right, bottom }) => [left, top, right, bottom]);
  const rest = [
    [0, 100, 30, 600],
    [10, 200, 30, 400],
  ];
  expect(await boxes(2)).toEqual(rest);
  // It is there for as long as the chat is: nothing measures it each frame.
  const frame = () => act(async () => new Promise<void>((done) => void ask.call(pane.dom.window, () => done())));
  await frame();
  const before = frames;
  for (let count = 0; count < 5; count += 1) await frame();
  expect(frames).toBe(before);

  rail.dataset.hovering = "";
  expect(await boxes(3)).toEqual([...rest, [30, 210, 44, 212]]);
  delete rail.dataset.hovering;
  expect(await boxes(2)).toEqual(rest);
  scroller.remove();
  expect(await boxes(0)).toEqual([]);
});
