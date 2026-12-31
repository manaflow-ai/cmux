// A Send waits on the chat's handoff read; one acpmux never answers held it forever after relaunch
// (connection-reconnect-chat). `readyWithin` ends the wait.
import { expect, test } from "bun:test";
import { HandoffClient } from "./client";

test("an unanswered handoff read ends the wait, not ready", async () => {
  const client = new HandoffClient(() => new Promise(() => {}), () => {});
  client.select("s-1");
  const started = Date.now();
  expect(await client.readyWithin(20)).toBe(false);
  expect(Date.now() - started).toBeLessThan(1000);
});

test("an answered handoff read is ready at once", async () => {
  const client = new HandoffClient(async () => null, () => {});
  client.select("s-1");
  expect(await client.readyWithin(60_000)).toBe(true);
  expect(client.state.ready).toBe(true);
});

test("a refused handoff read is not ready", async () => {
  const client = new HandoffClient(async () => {
    throw new Error("closed");
  }, () => {});
  client.select("s-1");
  expect(await client.readyWithin(60_000)).toBe(false);
});
