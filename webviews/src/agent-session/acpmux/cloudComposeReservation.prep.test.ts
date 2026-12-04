import { expect, test } from "bun:test";
import { CloudComposeReservation, cloudPrepIntent } from "./cloudComposeReservation";

// The compose's prep (`cloud.prepareCompose`): what the Send would start with, sent once the compose's machine is
// reserved, so the host copies the folder there and warms its agent before the Send.

function harness(reserve: () => Promise<unknown> = async () => ({})) {
  const calls: [string, Record<string, unknown>][] = [];
  let sequence = 0;
  const call = async (method: string, params: Record<string, unknown>) => {
    calls.push([method, params]);
    return method === "cloud.reserve" ? reserve() : {};
  };
  const reservation = new CloudComposeReservation(
    call,
    { now: () => 0, schedule: () => () => undefined },
    () => `compose-${++sequence}`,
  );
  return { reservation, calls, preps: () => calls.filter(([method]) => method === "cloud.prepareCompose") };
}

const settle = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve();
};

const intent = { cwd: "/Users/me/app", harness: "claude", model: "opus", mode: "default" };

test("a prep goes once the compose's machine is reserved, with the reserve's key", async () => {
  const h = harness();
  h.reservation.prepare(intent);
  await settle();
  expect(h.preps()).toEqual([]); // nothing reserved yet: nothing to prepare
  h.reservation.selected();
  await settle();
  expect(h.calls.map(([method]) => method)).toEqual(["cloud.reserve", "cloud.prepareCompose"]);
  expect(h.preps()).toEqual([["cloud.prepareCompose", { composeKey: "compose-1", ...intent }]]);
});

test("an unchanged intent goes once; another folder or agent goes again", async () => {
  const h = harness();
  h.reservation.selected();
  await settle();
  h.reservation.prepare(intent);
  h.reservation.prepare({ ...intent });
  await settle();
  h.reservation.prepare({ ...intent });
  await settle();
  expect(h.preps().length).toBe(1);
  h.reservation.prepare({ ...intent, model: "sonnet" });
  await settle();
  h.reservation.prepare({ ...intent, cwd: "/Users/me/other" });
  await settle();
  expect(h.preps().map(([, params]) => [params.cwd, params.model])).toEqual([
    ["/Users/me/app", "opus"],
    ["/Users/me/app", "sonnet"],
    ["/Users/me/other", "opus"],
  ]);
});

test("a failed reserve sends no prep, and the next answered reserve does", async () => {
  let fail = true;
  const h = harness(async () => {
    if (fail) throw { code: "unavailable" };
    return {};
  });
  h.reservation.selected();
  h.reservation.prepare(intent);
  await settle();
  expect(h.preps()).toEqual([]);
  fail = false;
  h.reservation.reset();
  h.reservation.selected();
  await settle();
  expect(h.preps()).toEqual([["cloud.prepareCompose", { composeKey: "compose-2", ...intent }]]);
});

test("no prep after the Send took the key, or after the compose let its machine go", async () => {
  const h = harness();
  h.reservation.selected();
  await settle();
  expect(h.reservation.handoff(undefined, "send-1")).toBe("compose-1");
  h.reservation.prepare(intent);
  await settle();
  expect(h.preps()).toEqual([]);

  const g = harness();
  g.reservation.selected();
  await settle();
  g.reservation.abandon();
  g.reservation.prepare(intent);
  await settle();
  expect(g.preps()).toEqual([]);
});

test("only a Mac folder is prepared: no folder, a repository or a relative path is not", () => {
  const agent = { harness: "claude", model: "opus", mode: "default", effort: "high", account: "route-1" };
  expect(cloudPrepIntent({ folder: { cwd: "/Users/me/app" }, agent })).toEqual({ cwd: "/Users/me/app", ...agent });
  expect(cloudPrepIntent({ folder: { home: true }, agent })).toBeUndefined();
  expect(cloudPrepIntent({ folder: { cwd: "github:o/n" }, agent })).toBeUndefined();
  expect(cloudPrepIntent({ folder: { cwd: "rel/app" }, agent })).toBeUndefined();
  // Unset fields stay out of the intent, so an unchanged pick compares equal.
  expect(cloudPrepIntent({ folder: { cwd: "/a" }, agent: {} })).toEqual({ cwd: "/a" });
});
