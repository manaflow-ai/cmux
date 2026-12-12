/**
 * A person's start that the provider holds open (upstream/live.ts START_HEDGE_MS) no longer waits for the call's whole
 * 120 s bound. Past the bound (20 ms here) the VM is read: running answers at once, still paused or stopped sends the
 * start once more with the first still open, and a start the provider answers in time is unchanged.
 */
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";

type Harness = Awaited<ReturnType<typeof makeHarness>>;
const TEAM = "team_alpha";

let h: Harness;
/** Lets go of every start held open, so no test leaves a call hanging. */
let releases: Array<() => void> = [];
beforeEach(async () => { h = await makeHarness(); releases = []; });
afterEach(async () => {
  for (const release of releases) release();
  h.upstream.hooks.beforeStart = null;
  await h.dispose();
});

/** Holds the next `count` starts open until the test ends (the VM's state does not change while one is held). */
const holdStarts = (count: number) => {
  let left = count;
  h.upstream.hooks.beforeStart = async () => {
    if (left <= 0) return null;
    left -= 1;
    await new Promise<void>((resolve) => releases.push(resolve));
    return new Response("error code: 524", { status: 524 });
  };
};
const starts = () => h.upstream.callsTo("POST", /^\/v5\/vms\/[^/]+\/start$/);
const start = (key: string, vmId: string) => h.request(`/v1/vms/${vmId}/start`, bearer(key), { method: "POST" });
const stateOf = async (response: Response) => String(Reflect.get(Object(await response.json()), "state"));

describe("a person's start the provider holds open", () => {
  it("answers once the VM reads running, without waiting for the held call", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    holdStarts(1);
    // The provider runs the VM while it still holds the call open.
    const fake = h.upstream.vms.get(vm.upstreamId);
    if (fake === undefined) throw new Error("no fake VM");
    const begun = Date.now();
    const pending = start(key, vm.vmId);
    await new Promise((resolve) => setTimeout(resolve, 5));
    fake.state = "running";
    const response = await pending;
    expect(response.status).toBe(200);
    expect(await stateOf(response)).toBe("running");
    expect(Date.now() - begun).toBeLessThan(5_000);
    // It read the VM and sent no second start to a VM that was up.
    expect(starts()).toHaveLength(1);
  });

  it("sends the start once more while the VM still reads paused, and answers with that start", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    holdStarts(1);
    const response = await start(key, vm.vmId);
    expect(response.status).toBe(200);
    expect(await stateOf(response)).toBe("running");
    expect(starts()).toHaveLength(2);
    expect(h.upstream.vms.get(vm.upstreamId)?.state).toBe("running");
  });

  it("sends one resend only, and answers when a read shows the VM up", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "stopped");
    holdStarts(2);
    const fake = h.upstream.vms.get(vm.upstreamId);
    if (fake === undefined) throw new Error("no fake VM");
    const pending = start(key, vm.vmId);
    // Both starts are held; the VM comes up later, read on the next pass.
    for (let wait = 0; wait < 200 && starts().length < 2; wait += 1) await new Promise((resolve) => setTimeout(resolve, 5));
    expect(starts()).toHaveLength(2);
    fake.state = "running";
    const response = await pending;
    expect(response.status).toBe(200);
    expect(await stateOf(response)).toBe("running");
    expect(starts()).toHaveLength(2);
  });

  it("is unchanged when the provider answers in time: one call, no read", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    const response = await start(key, vm.vmId);
    expect(response.status).toBe(200);
    expect(await stateOf(response)).toBe("running");
    expect(starts()).toHaveLength(1);
    expect(h.upstream.callsTo("GET", new RegExp(`^/v5/vms/${vm.upstreamId}$`))).toHaveLength(0);
  });

  it("keeps a refusal the provider answers in time a refusal, with no resend", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    h.upstream.fail("start", 409);
    expect((await start(key, vm.vmId)).status).toBe(409);
    expect(starts()).toHaveLength(1);
  });
});

describe("a person's start stuck behind the provider's own state", () => {
  it("resends once when the VM reads starting past the bound", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    const fake = h.upstream.vms.get(vm.upstreamId);
    if (fake === undefined) throw new Error("no fake VM");
    holdStarts(1);
    // The provider reads `starting` and never finishes the first start; the resend takes.
    fake.state = "starting";
    const response = await start(key, vm.vmId);
    expect(response.status).toBe(200);
    expect(await stateOf(response)).toBe("running");
    expect(starts()).toHaveLength(2);
  });

  it("resends while a pause is in flight, and once more when that pause lands", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    const fake = h.upstream.vms.get(vm.upstreamId);
    if (fake === undefined) throw new Error("no fake VM");
    fake.state = "pausing";
    // The first start hangs; the resend sent while pausing is refused 409; the pause then lands and the third takes.
    let n = 0;
    h.upstream.hooks.beforeStart = async () => {
      n += 1;
      if (n === 1) {
        await new Promise<void>((resolve) => releases.push(resolve));
        return new Response("error code: 524", { status: 524 });
      }
      if (n === 2) {
        fake.state = "paused";
        return Response.json({ message: "the VM is pausing" }, { status: 409 });
      }
      return null;
    };
    const response = await start(key, vm.vmId);
    expect(response.status).toBe(200);
    expect(await stateOf(response)).toBe("running");
    expect(starts()).toHaveLength(3);
  });

  it("sends one resend only while the VM stays starting", async () => {
    const key = await h.addKey(TEAM, ["vm:write"]);
    const vm = h.addVm(TEAM, "paused");
    const fake = h.upstream.vms.get(vm.upstreamId);
    if (fake === undefined) throw new Error("no fake VM");
    fake.state = "starting";
    holdStarts(3);
    const pending = start(key, vm.vmId);
    for (let wait = 0; wait < 100; wait += 1) await new Promise((resolve) => setTimeout(resolve, 5));
    expect(starts()).toHaveLength(2);
    fake.state = "running";
    expect((await pending).status).toBe(200);
    expect(starts()).toHaveLength(2);
  });
});
