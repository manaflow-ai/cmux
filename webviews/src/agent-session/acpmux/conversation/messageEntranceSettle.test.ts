// Leo: "this chat your messages unloaded for some reason even though your tool calls were kept"
// (ask-d6ce8760ec). A message's entrance settles once, so its text never rests at opacity 0.
import { expect, test } from "bun:test";
import { MESSAGE_ENTERED_ATTRIBUTE, settleMessageEntrance, type SettleTimers } from "./messageEntranceSettle";

type FakeAnimation = { animationName: string; playState: string };

function fakeRow(animations: FakeAnimation[] = []) {
  const target = new EventTarget();
  const attributes = new Set<string>();
  const row = Object.assign(target, {
    hasAttribute: (name: string) => attributes.has(name),
    setAttribute: (name: string) => void attributes.add(name),
    getAnimations: () => animations,
  });
  return { row: row as unknown as HTMLElement, attributes, animations };
}

function fakeTimers() {
  const pending = new Map<number, () => void>();
  let next = 0;
  const timers: SettleTimers = {
    set: (run) => {
      next += 1;
      pending.set(next, run);
      return next;
    },
    clear: (handle) => void pending.delete(handle as number),
  };
  const fire = () => {
    for (const [id, run] of [...pending]) {
      pending.delete(id);
      run();
    }
  };
  return { timers, pending, fire };
}

const animationEvent = (type: string, animationName: string) => Object.assign(new Event(type), { animationName });

test("a stalled entrance is marked entered when its time is up", () => {
  const { row, attributes } = fakeRow([{ animationName: "cv-message-enter", playState: "paused" }]);
  const { timers, fire } = fakeTimers();
  settleMessageEntrance(row, timers);
  expect(attributes.has(MESSAGE_ENTERED_ATTRIBUTE)).toBe(false);
  fire();
  expect(attributes.has(MESSAGE_ENTERED_ATTRIBUTE)).toBe(true);
});

test("an entrance that ends marks the row at once and drops its timer", () => {
  const animations: FakeAnimation[] = [{ animationName: "cv-message-enter", playState: "running" }];
  const { row, attributes } = fakeRow(animations);
  const { timers, pending } = fakeTimers();
  settleMessageEntrance(row, timers);
  // Another of the row's animations ending is not its entrance.
  row.dispatchEvent(animationEvent("animationend", "cv-fresh-ink"));
  expect(attributes.has(MESSAGE_ENTERED_ATTRIBUTE)).toBe(false);
  animations[0]!.playState = "finished";
  row.dispatchEvent(animationEvent("animationend", "cv-message-enter"));
  expect(attributes.has(MESSAGE_ENTERED_ATTRIBUTE)).toBe(true);
  expect(pending.size).toBe(0);
});

test("a cancelled entrance marks the row: started again it would draw from opacity 0", () => {
  const { row, attributes } = fakeRow([{ animationName: "cv-send-pop", playState: "running" }]);
  const { timers } = fakeTimers();
  settleMessageEntrance(row, timers);
  row.dispatchEvent(animationEvent("animationcancel", "cv-send-pop"));
  expect(attributes.has(MESSAGE_ENTERED_ATTRIBUTE)).toBe(true);
});

test("unmounted first, the row is left alone", () => {
  const { row, attributes } = fakeRow();
  const { timers, pending } = fakeTimers();
  const cancel = settleMessageEntrance(row, timers);
  cancel();
  expect(pending.size).toBe(0);
  row.dispatchEvent(animationEvent("animationcancel", "cv-message-enter"));
  expect(attributes.has(MESSAGE_ENTERED_ATTRIBUTE)).toBe(false);
});
