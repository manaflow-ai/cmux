import { describe, expect, test } from "bun:test";
import { planStaleVmGc } from "../scripts/cmux-vm-image/gc-stale-vms";

const now = Date.parse("2026-11-30T12:00:00Z");
const h = 3600_000;
const at = (ago: number) => new Date(now - ago).toISOString();

describe("stale image VM GC (storage admission refused a smoke, run 46389753506)", () => {
  test("deletes only cmuxnp-dev-vmimg- VMs older than the bound", () => {
    const plan = planStaleVmGc(
      [
        { id: "a", name: "cmuxnp-dev-vmimg-t1-smoke-0", createdAt: at(10 * h) },
        { id: "b", name: "cmuxnp-dev-vmimg-t2-smoke-1", createdAt: at(1 * h) },
        { id: "c", name: "cmux-cloud-user-vm", createdAt: at(100 * h) },
        { id: "d", slug: "cmuxnp-dev-vmimg-sys-abc", created_at: at(7 * h) },
        { id: "e", name: "cmuxnp-dev-vmimg-t3" },
        { id: "f", name: "cmuxnp-prod-vmimg-t4", createdAt: at(50 * h) },
      ],
      { olderMs: 6 * h, now },
    );
    expect(plan.map((vm) => vm.id)).toEqual(["a", "d"]);
  });
});
