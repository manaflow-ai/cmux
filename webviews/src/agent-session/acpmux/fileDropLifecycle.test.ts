import { expect, test } from "bun:test";
import { STALE_DRAG_CHECK_MS, installFileDropLifecycle } from "../../chat/transcript/attachments";
import { landingDeadlineMs } from "../../chat/transcript/composer/dropOverlayState";

// A fake window whose interval the test runs by hand.
function fakeView() {
  const ticks = new Map<number, () => void>();
  let next = 1;
  const view = Object.assign(new EventTarget(), {
    setInterval: (run: () => void, ms: number) => {
      expect(ms).toBe(STALE_DRAG_CHECK_MS);
      ticks.set(next, run);
      return next++;
    },
    clearInterval: (id: number) => ticks.delete(id),
  });
  return { view: view as unknown as Window, tick: () => [...ticks.values()].forEach((run) => run()), ticks };
}

function fileDrag(type: string) {
  const event = new Event(type, { cancelable: true }) as DragEvent;
  Object.defineProperty(event, "dataTransfer", { value: { types: ["Files"], items: [], files: [] } });
  return event;
}

function install() {
  const target = new EventTarget() as unknown as Document;
  const { view, tick, ticks } = fakeView();
  const active: boolean[] = [];
  const remove = installFileDropLifecycle(
    () => {},
    (on) => active.push(on),
    target,
    view,
  );
  return { target, tick, ticks, active, remove };
}

test("a drag whose dragleave never comes ends after two quiet checks", () => {
  const { target, tick, ticks, active } = install();
  target.dispatchEvent(fileDrag("dragenter"));
  target.dispatchEvent(fileDrag("dragenter"));
  target.dispatchEvent(fileDrag("dragleave"));
  expect(active.at(-1)).toBe(true);
  tick();
  expect(active.at(-1)).toBe(true);
  tick();
  expect(active.at(-1)).toBe(false);
  expect(ticks.size).toBe(0);
});

test("a check that runs right after a long task never ends a drag still sending dragovers", () => {
  const { target, tick, active } = install();
  target.dispatchEvent(fileDrag("dragenter"));
  for (let round = 0; round < 5; round++) {
    tick();
    target.dispatchEvent(fileDrag("dragover"));
  }
  expect(active.includes(false)).toBe(false);
});

test("a drag that leaves, drops or is torn down stops its check", () => {
  for (const end of ["dragleave", "drop", "remove"]) {
    const { target, ticks, remove } = install();
    target.dispatchEvent(fileDrag("dragenter"));
    expect(ticks.size).toBe(1);
    if (end === "remove") remove();
    else target.dispatchEvent(fileDrag(end));
    expect(ticks.size).toBe(0);
  }
});

test("a landing waits for its fade plus a margin, ends now with no animation, and never waits long", () => {
  expect(landingDeadlineMs("acpmux-drop-land", "0.18s")).toBe(430); // motion-allow: parser input, not a duration this file chooses
  expect(landingDeadlineMs("acpmux-drop-land", "180ms")).toBe(430); // motion-allow: parser input, not a duration this file chooses
  expect(landingDeadlineMs("a, b", "0.1s, 240ms")).toBe(490); // motion-allow: parser input, not a duration this file chooses
  expect(landingDeadlineMs("none", "0s")).toBeNull();
  expect(landingDeadlineMs("", "")).toBeNull();
  expect(landingDeadlineMs("acpmux-drop-land", "30s")).toBe(2000);
});
