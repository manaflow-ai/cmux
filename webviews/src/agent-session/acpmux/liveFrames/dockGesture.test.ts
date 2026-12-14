import { test } from "bun:test";
import assert from "node:assert/strict";
import { DockGesture } from "./dockGesture";

function target(allow: "capture" | "throw" | "ignore" = "capture") {
  const captured = new Set<number>();
  return {
    setPointerCapture(id: number) {
      if (allow === "throw") throw new Error("pointer gone");
      if (allow === "capture") captured.add(id);
    },
    hasPointerCapture(id: number) {
      return captured.has(id);
    },
    releasePointerCapture(id: number) {
      captured.delete(id);
    },
  };
}

const pointer = (currentTarget: ReturnType<typeof target>, pointerId: number, clientX = 0, clientY = 0) => ({
  currentTarget,
  pointerId,
  clientX,
  clientY,
});

test("ordinary drag produces incremental deltas and ends", () => {
  const drag = new DockGesture();
  const header = target();
  assert.equal(drag.begin("move", pointer(header, 1, 10, 20)), true);
  assert.deepEqual(drag.track(pointer(header, 1, 15, 30)), { kind: "move", dx: 5, dy: 10 });
  assert.deepEqual(drag.track(pointer(header, 1, 19, 32)), { kind: "move", dx: 4, dy: 2 });
  drag.end(pointer(header, 1));
  assert.equal(header.hasPointerCapture(1), false);
  assert.equal(drag.track(pointer(header, 1)), undefined);
});

test("second pointer cannot replace a drag or start a resize", () => {
  const drag = new DockGesture();
  const header = target();
  const grip = target();
  drag.begin("move", pointer(header, 1));
  assert.equal(drag.begin("resize", pointer(grip, 2, 99, 99)), false);
  assert.equal(grip.hasPointerCapture(2), false);
  assert.deepEqual(drag.track(pointer(header, 1, 3, 4)), { kind: "move", dx: 3, dy: 4 });
});

test("unrelated pointer motion cannot move or resize the preview", () => {
  const drag = new DockGesture();
  const grip = target();
  drag.begin("resize", pointer(grip, 1));
  assert.equal(drag.track(pointer(grip, 2, 100, 100)), undefined);
  assert.deepEqual(drag.track(pointer(grip, 1, 3, 4)), { kind: "resize", dx: 3, dy: 4 });
});

test("unrelated pointer end leaves the owning gesture active", () => {
  const drag = new DockGesture();
  const header = target();
  drag.begin("move", pointer(header, 1));
  drag.end(pointer(header, 2));
  assert.deepEqual(drag.track(pointer(header, 1, 3, 4)), { kind: "move", dx: 3, dy: 4 });
});

test("motion and cancellation from a different element are ignored", () => {
  const drag = new DockGesture();
  const header = target();
  const grip = target();
  drag.begin("move", pointer(header, 1));
  assert.equal(drag.track(pointer(grip, 1, 100, 100)), undefined);
  drag.end(pointer(grip, 1));
  assert.deepEqual(drag.track(pointer(header, 1, 3, 4)), { kind: "move", dx: 3, dy: 4 });
});

test("capture loss stops motion even before the loss event arrives", () => {
  const drag = new DockGesture();
  const header = target();
  drag.begin("move", pointer(header, 1));
  header.releasePointerCapture(1);
  assert.equal(drag.track(pointer(header, 1, 100, 100)), undefined);
  drag.end(pointer(header, 1));
  assert.equal(drag.begin("move", pointer(header, 2)), true);
  assert.deepEqual(drag.track(pointer(header, 2, 3, 4)), { kind: "move", dx: 3, dy: 4 });
});

test("late loss from a removed grip cannot cancel a new drag", () => {
  const drag = new DockGesture();
  const grip = target();
  const header = target();
  drag.begin("resize", pointer(grip, 1));
  grip.releasePointerCapture(1);
  assert.equal(drag.begin("move", pointer(header, 2)), true);
  drag.end(pointer(grip, 1));
  assert.deepEqual(drag.track(pointer(header, 2, 3, 4)), { kind: "move", dx: 3, dy: 4 });
});

test("failed and silently refused capture leave no active gesture", () => {
  for (const behavior of ["throw", "ignore"] as const) {
    const drag = new DockGesture();
    const header = target(behavior);
    assert.equal(drag.begin("move", pointer(header, 1)), false);
    assert.equal(drag.track(pointer(header, 1, 100, 100)), undefined);
  }
});
