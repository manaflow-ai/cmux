// l10n-allow-file: test fixtures, not shipped UI.
import { expect, test } from "bun:test";
import { cloudV2SetupServed, watchCloudV2Setup } from "./cloudV2SetupWatch";

const state = (claude?: boolean) => ({
  families: claude === undefined ? {} : { claude },
  runnableFamilies: ["claude", "codex"],
});

test("the host's answer says whether the family is served, or nothing", () => {
  expect(cloudV2SetupServed(state(true), "claude")).toBe(true);
  expect(cloudV2SetupServed(state(false), "claude")).toBe(false);
  expect(cloudV2SetupServed(state(true), "codex")).toBeUndefined();
  expect(cloudV2SetupServed(undefined, "claude")).toBeUndefined();
  expect(cloudV2SetupServed({ families: { toString: true } }, "toString")).toBe(true);
  expect(cloudV2SetupServed({ families: {} }, "toString")).toBeUndefined();
});

function harness(answers: unknown[]) {
  let check = () => {};
  let connected = 0;
  let stopped = 0;
  let reads = 0;
  const stop = watchCloudV2Setup("claude", {
    read: () => {
      const answer = answers[Math.min(reads++, answers.length - 1)];
      return answer instanceof Error ? Promise.reject(answer) : Promise.resolve(answer);
    },
    connected: () => connected++,
    listen: (run) => {
      check = run;
      return () => stopped++;
    },
    every: () => () => stopped++,
  });
  const tick = async () => {
    check();
    await Promise.resolve();
    await Promise.resolve();
  };
  return { tick, stop, connected: () => connected, stopped: () => stopped, reads: () => reads };
}

test("a connection added after the card showed ends the wait once", async () => {
  const watch = harness([state(false), state(false), state(true)]);
  await Promise.resolve();
  await watch.tick();
  expect(watch.connected()).toBe(0);
  await watch.tick();
  expect(watch.connected()).toBe(1);
  expect(watch.stopped()).toBe(2);
  await watch.tick();
  expect(watch.connected()).toBe(1);
  expect(watch.reads()).toBe(3);
});

test("a family served when the start was refused is not the answer until it was seen unserved", async () => {
  const watch = harness([state(true), state(true), state(false), state(true)]);
  await Promise.resolve();
  await watch.tick();
  expect(watch.connected()).toBe(0);
  await watch.tick();
  await watch.tick();
  expect(watch.connected()).toBe(1);
});

test("a failed or silent read says nothing, and a stopped watch reads no more", async () => {
  const watch = harness([state(false), new Error("down"), state(), state(true)]);
  await Promise.resolve();
  await watch.tick();
  await watch.tick();
  expect(watch.connected()).toBe(0);
  watch.stop();
  await watch.tick();
  expect(watch.connected()).toBe(0);
  expect(watch.reads()).toBe(3);
});
