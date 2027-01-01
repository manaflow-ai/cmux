import { describe, expect, test } from "bun:test";
import { meshDaemonOf, meshListReader, meshPlace, readsMachineList, waitMeshPlace } from "./cloud-journey-asleep";

const awake = { daemons: [{ daemonId: "ins_a", host: "vm-a" }, { daemonId: "ins_b", host: "vm-b" }], asleep: [] };
const asleep = { daemons: [{ daemonId: "ins_b", host: "vm-b" }], asleep: [{ daemonId: "ins_a", host: "vm-a" }] };
const gone = { daemons: [{ daemonId: "ins_b", host: "vm-b" }], asleep: [] };

/** A clock that only the waits move, and a hub that answers `lists` in turn, the last one for good. */
const hub = (...lists: unknown[]) => {
  let at = 0;
  let n = 0;
  return {
    read: async () => lists[Math.min(n++, lists.length - 1)],
    opts: { now: () => at, sleep: async (ms: number) => void (at += ms) },
  };
};

describe("a machine's place in the mesh hub's list", () => {
  test("live, asleep, deleted, and a hub that does not say", () => {
    expect(meshDaemonOf(awake, "vm-a")).toBe("ins_a");
    expect(meshDaemonOf(asleep, "vm-a")).toBeNull();
    expect([awake, asleep, gone, { daemons: [] }].map((list) => meshPlace(list, "ins_a"))).toEqual(["awake", "asleep", "gone", "untold"]);
  });

  test("read with the test accounts, never by production's journey", () => {
    expect(["staging", "prod", "production", "dev", ""].filter(readsMachineList)).toEqual(["staging", "dev"]);
  });

  test("asked of the platform, which has the hub, and never of the Cloud API", async () => {
    const asked: string[] = [];
    const read = meshListReader("dev", async () => "https://platform.test", async (origin, route) => {
      asked.push(origin + route);
      return origin === "https://platform.test" ? { status: 200, body: awake } : { status: 404, body: null };
    });
    expect([await read(), await read()]).toEqual([awake, awake]);
    expect(asked).toEqual(Array(2).fill("https://platform.test/v1/mesh/sessions"));
  });

  test("a platform without a hub is named; any other refusal keeps its code", async () => {
    const answer = (status: number, body: unknown) => meshListReader("staging", async () => "https://platform.test", async () => ({ status, body }))();
    await expect(answer(404, { code: "mesh.not_found" })).rejects.toThrow("staging has no mesh hub");
    await expect(answer(401, { code: "mesh.unauthorized" })).rejects.toThrow('HTTP 401 "mesh.unauthorized"');
  });

  test("a pause is seen once its live row ends", async () => {
    const h = hub(awake, awake, asleep);
    expect(await waitMeshPlace(h.read, "ins_a", "asleep", 60_000, { ...h.opts, never: "gone" })).toEqual({ place: "asleep", ms: 6_000, reads: 3 });
  });

  test("a paused machine that is in neither list for one read fails, though it shows asleep later", async () => {
    const h = hub(awake, gone, asleep);
    await expect(waitMeshPlace(h.read, "ins_a", "asleep", 60_000, { ...h.opts, never: "gone" })).rejects.toThrow("the machine was gone");
  });

  test("a deleted machine that stays listed fails at the end of its time, naming what it saw", async () => {
    const h = hub(awake, asleep);
    await expect(waitMeshPlace(h.read, "ins_a", "gone", 30_000, h.opts)).rejects.toThrow("not gone in the hub's list after 30 s (seen: awake, asleep)");
  });
});
