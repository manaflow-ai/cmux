import { expect, test } from "bun:test";
import { createContext, runInContext } from "node:vm";
import { startFrameWindow, stopFrameWindow } from "../bench/frameWindow";

test("a closed frame window cannot add frames or work to the next window", () => {
  const frames = new Map<number, FrameRequestCallback>();
  const messages: Array<() => void> = [];
  let nextFrame = 0;
  let clock = 0;
  const context = createContext({
    window: { __longTasks: [] },
    requestAnimationFrame(callback: FrameRequestCallback) {
      frames.set(++nextFrame, callback);
      return nextFrame;
    },
    cancelAnimationFrame(id: number) {
      frames.delete(id);
    },
    MessageChannel: class {
      port1 = { onmessage() {}, close() {} };
      port2 = { postMessage: () => messages.push(this.port1.onmessage) };
    },
    performance: { now: () => clock },
  });
  // Match page.evaluate, which sends the function source without its surrounding module.
  const evaluate = <T>(callback: () => T): T => runInContext(`(${callback.toString()})()`, context);
  const fireFrame = (time: number) => {
    const callbacks = [...frames.values()];
    frames.clear();
    clock = time;
    for (const callback of callbacks) callback(time);
  };

  evaluate(startFrameWindow);
  fireFrame(10);
  const first = evaluate(stopFrameWindow);
  expect(frames.size).toBe(0);

  evaluate(startFrameWindow);
  clock = 17;
  messages.shift()!(); // The first window's message finished during the second window.
  fireFrame(20);
  clock = 22;
  messages.shift()!();
  const second = evaluate(stopFrameWindow);

  expect(first.frames).toEqual([10]);
  expect(first.work).toEqual([]);
  expect(second.frames).toEqual([20]);
  expect(second.work).toEqual([2]);
  expect(frames.size).toBe(0);
});
