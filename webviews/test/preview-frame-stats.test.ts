import { test } from "bun:test";
import { strict as assert } from "node:assert";
import { createPreviewFrameWindow, startPreviewFrameStats } from "../src/agent-session/acpmux-preview/previewFrameStats";

function frames() {
  const queued = new Map<number, FrameRequestCallback>();
  let nextId = 0;
  let now = 0;
  return {
    request: (callback: FrameRequestCallback) => {
      const id = nextId++;
      queued.set(id, callback);
      return id;
    },
    cancel: (id: number) => {
      queued.delete(id);
    },
    advance: (delta = 10) => {
      now += delta;
      const batch = [...queued];
      queued.clear();
      for (const [, callback] of batch) callback(now);
    },
    pending: () => queued.size,
    peek: () => [...queued.values()][0],
    now: () => now,
  };
}

test("cleanup cancels the initial frame, including handle zero", () => {
  const f = frames();
  const stop = startPreviewFrameStats(() => assert.fail("published after stop"), f.request, f.cancel, 0);
  assert.equal(f.pending(), 1);
  stop();
  stop();
  assert.equal(f.pending(), 0);
  f.advance();
});

test("cleanup cancels the latest frame after multiple reschedules", () => {
  const f = frames();
  const published: string[] = [];
  const stop = startPreviewFrameStats((sample) => published.push(sample), f.request, f.cancel, 0);
  for (let i = 0; i < 4; i++) {
    f.advance();
    assert.equal(f.pending(), 1);
  }
  stop();
  assert.equal(f.pending(), 0);
  for (let i = 0; i < 60; i++) f.advance();
  assert.deepEqual(published, ["100 FPS · 10.00 ms"]);
});

test("a callback already selected before cleanup cannot publish or rearm", () => {
  const f = frames();
  const stop = startPreviewFrameStats(() => assert.fail("published after stop"), f.request, f.cancel, 0);
  const stale = f.peek();
  assert.ok(stale);
  stop();
  stale(10);
  assert.equal(f.pending(), 0);
});

test("cleanup during publication does not rearm the loop", () => {
  const f = frames();
  const stop = startPreviewFrameStats(() => stop(), f.request, f.cancel, 0);
  f.advance();
  assert.equal(f.pending(), 0);
});

test("publication uses only the latest 60 frame durations", () => {
  const f = frames();
  const published: string[] = [];
  const stop = startPreviewFrameStats((sample) => published.push(sample), f.request, f.cancel, 0);
  for (let i = 0; i < 61; i++) f.advance(10);
  for (let i = 0; i < 60; i++) f.advance(20);
  assert.equal(published.length, 5);
  assert.equal(published[0], "100 FPS · 10.00 ms");
  assert.equal(published.at(-1), "50 FPS · 20.00 ms");
  stop();
});

test("a new measurement starts with a fresh sampling window and clock", () => {
  const f = frames();
  const published: string[] = [];
  const publish = (sample: string) => published.push(sample);
  const first = startPreviewFrameStats(publish, f.request, f.cancel, 0);
  f.advance(10);
  first();
  f.advance(5000);
  const second = startPreviewFrameStats(publish, f.request, f.cancel, f.now());
  f.advance(20);
  assert.deepEqual(published, ["100 FPS · 10.00 ms", "50 FPS · 20.00 ms"]);
  second();
  assert.equal(f.pending(), 0);
});

test("sample storage stays bounded even when the rolling mean would still be correct", () => {
  const window = createPreviewFrameWindow();
  for (let i = 0; i < 10_000; i++) {
    window.add(i < 9_940 ? 10 : 20);
    assert.equal(window.size, Math.min(i + 1, 60));
  }
  assert.equal(window.average(), 20);
});
