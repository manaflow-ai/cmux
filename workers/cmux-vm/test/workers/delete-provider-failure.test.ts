/** A delete the provider answers with a failure: the VM is read once, so one that is gone ends and one that is not stays. */
import { afterEach, beforeEach, expect, it } from "vitest";
import { bearer } from "../support/endpoints.ts";
import { makeHarness } from "../support/harness.ts";

let h: Awaited<ReturnType<typeof makeHarness>>;
beforeEach(async () => { h = await makeHarness(); });
afterEach(async () => { await h.dispose(); });

const machine = async () => {
  const key = await h.addKey("team_alpha", ["vm:read", "vm:write"]);
  const vm = await (await h.request("/v1/vms", bearer(key), { method: "POST", body: {} })).json<{ id: string }>();
  return { id: vm.id, remove: async () => (await h.request(`/v1/vms/${vm.id}`, bearer(key), { method: "DELETE" })).status };
};

it("ends a delete the provider fails for a VM that is already gone", async () => {
  const vm = await machine();
  h.upstream.fail("delete", 500);
  h.upstream.fail("get", 404);
  expect(await vm.remove()).toBe(204);
  expect(h.isDeleted(vm.id)).toBe(true);
});

it("keeps the failure while the VM is still there or cannot be read, and the next delete ends it", async () => {
  const vm = await machine();
  h.upstream.fail("delete", 503);
  expect(await vm.remove()).toBe(503);
  h.upstream.fail("delete", 500);
  h.upstream.fail("get", 500);
  expect(await vm.remove()).toBe(503);
  expect(h.isDeleted(vm.id)).toBe(false);
  expect(await vm.remove()).toBe(204);
  expect(h.isDeleted(vm.id)).toBe(true);
});
