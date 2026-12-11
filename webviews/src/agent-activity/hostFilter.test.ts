import { expect, test } from "bun:test";
import { hostFilterSender } from "./hostFilter";

function fakeTimers() {
  let next = 1;
  const due = new Map<number, () => void>();
  return {
    timers: {
      setTimeout: (run: () => void) => {
        const id = next++;
        due.set(id, run);
        return id;
      },
      clearTimeout: (id: unknown) => void due.delete(id as number),
    },
    runAll() {
      const runs = [...due.values()];
      due.clear();
      for (const run of runs) run();
    },
    pending: () => due.size,
  };
}

test("a burst of keystrokes sends only its last value, after the quiet", () => {
  const clock = fakeTimers();
  const sent: string[] = [];
  const filter = hostFilterSender((value) => sent.push(value), 200, clock.timers);
  for (const value of ["c", "cl", "cla", "clau", "claud", "claude"]) filter.update(value);
  expect(sent).toEqual([]);
  expect(clock.pending()).toBe(1);
  clock.runAll();
  expect(sent).toEqual(["claude"]);
});

test("flush sends a pending value now; an unchanged value is not sent again", () => {
  const clock = fakeTimers();
  const sent: string[] = [];
  const filter = hostFilterSender((value) => sent.push(value), 200, clock.timers);
  filter.update("x");
  filter.flush();
  expect(sent).toEqual(["x"]);
  expect(clock.pending()).toBe(0);
  filter.update("x");
  clock.runAll();
  expect(sent).toEqual(["x"]);
  filter.update("");
  filter.flush();
  expect(sent).toEqual(["x", ""]);
});

test("cancel drops a pending value", () => {
  const clock = fakeTimers();
  const sent: string[] = [];
  const filter = hostFilterSender((value) => sent.push(value), 200, clock.timers);
  filter.update("y");
  filter.cancel();
  clock.runAll();
  filter.flush();
  expect(sent).toEqual([]);
});
