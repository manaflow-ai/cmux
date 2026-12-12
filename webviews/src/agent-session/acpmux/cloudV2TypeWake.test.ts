import { expect, test } from "bun:test";
import { CLOUD_V2_TYPE_WAKE_EVERY_MS, CloudV2TypeWake } from "./cloudV2TypeWake";

function fixture(ask?: (sessionId: string) => Promise<unknown> | undefined) {
  const asks: string[] = [];
  const signals: string[] = [];
  const clock = { at: 1_000 };
  const wake = new CloudV2TypeWake(
    {
      ask: (sessionId, signal) => {
        asks.push(sessionId);
        signals.push(signal);
        return ask ? ask(sessionId) : Promise.resolve();
      },
    },
    () => clock.at,
  );
  return { asks, signals, clock, wake };
}

test("the first key of a draft asks once; more keys within the window ask nothing", () => {
  const { asks, clock, wake } = fixture();
  wake.typed("h", "s1");
  wake.typed("he", "s1");
  clock.at += CLOUD_V2_TYPE_WAKE_EVERY_MS - 1;
  wake.typed("hel", "s1");
  expect(asks).toEqual(["s1"]);
  clock.at += 1;
  wake.typed("hell", "s1");
  expect(asks).toEqual(["s1", "s1"]);
});

test("nothing typed, or no chat: no ask", () => {
  const { asks, wake } = fixture();
  wake.typed("", "s1");
  wake.typed("   ", "s1");
  wake.typed("hello", undefined);
  expect(asks).toEqual([]);
});

test("each chat has its own window", () => {
  const { asks, wake } = fixture();
  wake.typed("a", "s1");
  wake.typed("a", "s2");
  wake.typed("ab", "s2");
  wake.typed("ab", "s1");
  expect(asks).toEqual(["s1", "s2"]);
});

test("an ask that fails, throws or cannot be made is silent and does not ask on every key", async () => {
  const rejected = fixture(() => Promise.reject(new Error("no route")));
  rejected.wake.typed("a", "s1");
  rejected.wake.typed("ab", "s1");
  await Promise.resolve();
  expect(rejected.asks).toEqual(["s1"]);
  const thrown = fixture(() => {
    throw new Error("no bridge");
  });
  expect(() => thrown.wake.typed("a", "s1")).not.toThrow();
  const none = fixture(() => undefined);
  expect(() => none.wake.typed("a", "s1")).not.toThrow();
});

test("focusing the prompt asks before the first key; keys in the window then ask nothing", () => {
  const { asks, signals, clock, wake } = fixture();
  wake.focused("s1");
  wake.typed("h", "s1");
  wake.focused("s1");
  expect(asks).toEqual(["s1"]);
  expect(signals).toEqual(["focus"]);
  clock.at += CLOUD_V2_TYPE_WAKE_EVERY_MS;
  wake.typed("he", "s1");
  expect(signals).toEqual(["focus", "typing"]);
});

test("a focus with no chat asks nothing", () => {
  const { asks, wake } = fixture();
  wake.focused(undefined);
  expect(asks).toEqual([]);
});
