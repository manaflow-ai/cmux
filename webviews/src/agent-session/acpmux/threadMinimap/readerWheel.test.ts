// l10n-allow-file: test names only.
// The rail's hover card goes away when the reader wheels the transcript, and stays for the rail's own
// wheel (readerWheel.ts; Leo: "bro the text getting overly hidden bug is here again").
import { expect, test } from "bun:test";
import { hideOnReaderWheel, ReaderQuiet } from "./readerWheel";

function wheel(fields: { deltaX?: number; deltaY?: number; ctrlKey?: boolean }) {
  return Object.assign(new Event("wheel"), { deltaX: 0, deltaY: 0, ctrlKey: false, clientX: 0, clientY: 0, ...fields });
}

test("a wheel that scrolls the transcript hides the card", () => {
  const scroller = new EventTarget();
  let hidden = 0;
  let where: { x: number; y: number } | undefined;
  const stop = hideOnReaderWheel(scroller, (at) => {
    hidden += 1;
    where = at;
  });
  scroller.dispatchEvent(Object.assign(wheel({ deltaY: 40 }), { clientX: 12, clientY: 300 }));
  expect(where).toEqual({ x: 12, y: 300 });
  scroller.dispatchEvent(wheel({ deltaY: -12 }));
  expect(hidden).toBe(2);
  stop();
  scroller.dispatchEvent(wheel({ deltaY: 40 }));
  expect(hidden).toBe(2);
});

test("a pinch or a sideways wheel leaves the card", () => {
  const scroller = new EventTarget();
  let hidden = 0;
  hideOnReaderWheel(scroller, () => (hidden += 1));
  scroller.dispatchEvent(wheel({ deltaY: 40, ctrlKey: true }));
  scroller.dispatchEvent(wheel({ deltaX: 30, deltaY: 4 }));
  expect(hidden).toBe(0);
});

test("the rail's own wheel (its list or strip) keeps the card following the pointer", () => {
  const scroller = new EventTarget();
  let hidden = 0;
  hideOnReaderWheel(
    scroller,
    () => (hidden += 1),
    () => true,
  );
  scroller.dispatchEvent(wheel({ deltaY: 40 }));
  expect(hidden).toBe(0);
});

test("the card stays away through the pointer event a settled scroll sends, and comes back on a move", () => {
  const quiet = new ReaderQuiet();
  expect(quiet.moved(10, 10)).toBe(true);
  quiet.hold({ x: 12, y: 300 });
  expect(quiet.quiet).toBe(true);
  // Chromium's pointer event after the scroll, at the same spot.
  expect(quiet.moved(12, 300)).toBe(false);
  expect(quiet.moved(13, 301)).toBe(false);
  expect(quiet.quiet).toBe(true);
  expect(quiet.moved(12, 306)).toBe(true);
  expect(quiet.quiet).toBe(false);
  expect(quiet.moved(12, 306)).toBe(true);
});
