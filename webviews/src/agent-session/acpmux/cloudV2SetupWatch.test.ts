// l10n-allow-file: test fixtures, not shipped UI.
import { expect, test } from "bun:test";
import { cloudV2SetupServing, watchCloudV2Setup } from "./cloudV2SetupWatch";

const row = (id: string, more: Record<string, unknown> = {}) => ({
  id,
  families: ["claude"],
  enabled: true,
  signed_in: true,
  serves_cloud: true,
  ...more,
});

test("only connections that are on, signed in and serve Cloud for the family count", () => {
  const answer = {
    connections: [
      row("a"),
      row("off", { enabled: false }),
      row("out", { signed_in: false }),
      row("local", { serves_cloud: false }),
      row("codex", { families: ["codex"] }),
    ],
  };
  expect(cloudV2SetupServing(answer, "claude")).toEqual(["a"]);
  expect(cloudV2SetupServing(answer, "codex")).toEqual(["codex"]);
  expect(cloudV2SetupServing(undefined, "claude")).toEqual([]);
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
  const none = { connections: [row("login", { serves_cloud: false })] };
  const watch = harness([none, none, { connections: [row("login", { serves_cloud: false }), row("token")] }]);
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

test("a connection that was there when the start was refused is not the answer", async () => {
  const same = { connections: [row("expired")] };
  const watch = harness([same]);
  await Promise.resolve();
  await watch.tick();
  await watch.tick();
  expect(watch.connected()).toBe(0);
});

test("a failed read says nothing, and a stopped watch reads no more", async () => {
  const watch = harness([{ connections: [] }, new Error("down"), { connections: [row("token")] }]);
  await Promise.resolve();
  await watch.tick();
  expect(watch.connected()).toBe(0);
  watch.stop();
  await watch.tick();
  expect(watch.connected()).toBe(0);
  expect(watch.reads()).toBe(2);
});
