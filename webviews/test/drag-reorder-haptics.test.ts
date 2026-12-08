import { afterEach, expect, test } from "bun:test";
import { DragReorderHaptics, installDragReorderHaptics, type DragReorderPattern } from "../src/ui/dragReorderHaptics";

// A page's drag-to-reorder ticks the trackpad once each time its drop slot moves (the native rule,
// CmuxNextDesign DragReorderHaptics.swift): never for the drag's first slot, never while it stays,
// never for leaving every target; the tap is the app's, through the page host's built-in op.

afterEach(() => installDragReorderHaptics(null));

function recorder() {
  const played: DragReorderPattern[] = [];
  return { played, play: (pattern: DragReorderPattern) => void played.push(pattern) };
}

test("the first slot is quiet and each new slot ticks once", () => {
  const { played, play } = recorder();
  const haptics = new DragReorderHaptics<number>(undefined, undefined, play);
  for (const slot of [2, 2, 3, 3, 4, 3]) haptics.update(slot);
  expect(played).toEqual(["alignment", "alignment", "alignment"]);
});

test("leaving every target and coming back to the same slot is quiet", () => {
  const { played, play } = recorder();
  const haptics = new DragReorderHaptics<number>(undefined, undefined, play);
  haptics.update(1);
  haptics.update(null);
  haptics.update(undefined);
  haptics.update(1);
  expect(played).toEqual([]);
  haptics.update(0);
  expect(played).toEqual(["alignment"]);
});

test("reset starts the next drag quiet", () => {
  const { played, play } = recorder();
  const haptics = new DragReorderHaptics<number>(undefined, undefined, play);
  haptics.update(0);
  haptics.update(1);
  haptics.reset();
  haptics.update(5);
  expect(played).toEqual(["alignment"]);
});

test("a change of depth is the caller's levelChange", () => {
  const { played, play } = recorder();
  const haptics = new DragReorderHaptics<{ depth: number; index: number }>(
    (slot) => `${slot.depth}|${slot.index}`,
    (previous, next) => (previous.split("|")[0] === next.split("|")[0] ? "alignment" : "levelChange"),
    play,
  );
  haptics.update({ depth: 0, index: 0 });
  haptics.update({ depth: 0, index: 1 });
  haptics.update({ depth: 1, index: 0 });
  expect(played).toEqual(["alignment", "levelChange"]);
});

test("the default tap goes to the host's installed call, and to nothing without one", () => {
  const silent = new DragReorderHaptics<number>();
  silent.update(0);
  expect(silent.update(1)).toBe("alignment"); // no host: nothing to call, no throw
  const sent: DragReorderPattern[] = [];
  installDragReorderHaptics((pattern) => void sent.push(pattern));
  const haptics = new DragReorderHaptics<number>();
  haptics.update(0);
  haptics.update(1);
  expect(sent).toEqual(["alignment"]);
});
