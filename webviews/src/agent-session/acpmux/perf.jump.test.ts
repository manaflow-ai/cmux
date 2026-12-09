import { afterEach, expect, test } from "bun:test";
import { AcpmuxPerf, isToLatestKey, JUMP_TIMEOUT_MS, jumpSummary } from "./perf";

// Go-to-latest keys timed by the page (AcpmuxPerf.timeJump, goal jump-to-bottom-instant): from the key's timeStamp to
// after the first painted frame whose view shows the chat's latest row, then to the frame it rests at the end.

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let now = 0;
let frames: (() => void)[] = [];
let messages: (() => void)[] = [];

class TestChannel {
  port1: { onmessage: (() => void) | null; close: () => void } = { onmessage: null, close: () => {} };
  port2 = { postMessage: () => messages.push(() => this.port1.onmessage?.()) };
}

function install() {
  for (const key of ["requestAnimationFrame", "MessageChannel", "performance", "scheduler"]) saved.set(key, scope[key]);
  now = 0;
  frames = [];
  messages = [];
  delete scope.scheduler;
  Object.assign(scope, {
    requestAnimationFrame: (callback: () => void) => frames.push(callback),
    MessageChannel: TestChannel,
    performance: { now: () => now },
  });
}

afterEach(() => {
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function page() {
  const listeners = new Set<(event: unknown) => void>();
  return {
    addEventListener: (_type: string, listener: (event: unknown) => void) => listeners.add(listener),
    removeEventListener: (_type: string, listener: (event: unknown) => void) => listeners.delete(listener),
    fire: (event: unknown) => Array.from(listeners).forEach((listener) => listener(event)),
  };
}

const key = (
  timeStamp: number,
  init: { key?: string; metaKey?: boolean; shiftKey?: boolean; field?: boolean } = {},
) => ({
  timeStamp,
  key: init.key ?? "End",
  metaKey: init.metaKey ?? false,
  shiftKey: init.shiftKey ?? false,
  target: { closest: (selector: string) => (init.field && selector.includes("contenteditable") ? {} : null) },
});
const frame = (at: number) => {
  now = at;
  frames.splice(0).forEach((callback) => callback());
  messages.splice(0).forEach((callback) => callback());
};

test("End outside a field times the key to the frame the latest row shows, then to rest", () => {
  install();
  const target = page();
  const perf = new AcpmuxPerf();
  perf.enable(target as unknown as Document);
  let view = { visible: false, settled: false };
  perf.latestProbe = () => view;
  now = 2;
  target.fire(key(1));
  frame(9);
  view = { visible: true, settled: false };
  frame(25);
  view = { visible: true, settled: true };
  frame(41);
  expect(perf.jumps).toEqual([{ frames: 3, to_visible: 24, to_settled: 40 }]);
  expect(perf.jumpsAfter(0)).toHaveLength(1);
  expect(perf.jumpsAfter(1)).toHaveLength(0);
  const report = jumpSummary(perf.jumps);
  expect(report.shown).toBe(1);
  expect(report.to_visible?.p95_ms).toBe(24);
  expect(report.to_settled?.p50_ms).toBe(40);
});

test("a key in the composer, Shift-End and plain keys are not jumps", () => {
  install();
  const target = page();
  const perf = new AcpmuxPerf();
  perf.enable(target as unknown as Document);
  perf.latestProbe = () => ({ visible: true, settled: true });
  target.fire(key(0, { field: true }));
  target.fire(key(0, { shiftKey: true }));
  target.fire(key(0, { key: "a" }));
  frame(16);
  expect(perf.jumpsPushed).toBe(0);
  expect(isToLatestKey({ key: "ArrowDown", metaKey: true, shiftKey: false })).toBe(true);
  expect(isToLatestKey({ key: "ArrowDown", metaKey: false, shiftKey: false })).toBe(false);
});

test("a jump whose latest row never shows times out and is not counted as shown", () => {
  install();
  const target = page();
  const perf = new AcpmuxPerf();
  perf.enable(target as unknown as Document);
  perf.latestProbe = () => ({ visible: false, settled: false });
  target.fire(key(0));
  for (let at = 16; at <= JUMP_TIMEOUT_MS + 32 && perf.jumpsPushed === 0; at += 16) frame(at);
  expect(perf.jumps[0]?.timed_out).toBe(true);
  const report = jumpSummary(perf.jumps);
  expect(report).toMatchObject({ jumps: 1, shown: 0, timed_out: 1, to_visible: null });
});
