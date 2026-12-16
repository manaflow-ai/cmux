// Every machine size on the server's ladder, against every plan's ceiling: the memory a pick names boots that size's
// exact vCPUs, memory and disk; a plan admits exactly the sizes at or below its ceiling and offers the rest locked
// with an upgrade, never a smaller size in their place.
import { describe, expect, test } from "bun:test";
import {
  lockedMemoryOptionsMbForPlan,
  maxDiskMbForPlan,
  maxMemoryMbForPlan,
  maxVcpusForPlan,
  memoryOptionsMbForPlan,
  upgradePlanForMemory,
  VM_MEMORY_OPTIONS_MB,
} from "../services/vms/entitlements";
import { pickVmImageSizeForMemory, VM_IMAGE_SIZES, type VmImageSizeName } from "../services/vms/images/sizes";

/** cmux-platform domain/Sizes.ts MACHINE_SIZES: vCPU, memory GiB, disk GiB. */
const LADDER: Record<VmImageSizeName, readonly [number, number, number]> = {
  sm: [2, 4, 16],
  md: [4, 8, 32],
  lg: [8, 16, 64],
  lgx: [12, 24, 96],
  xl: [16, 32, 128],
  "2xl": [32, 64, 128],
};

const env = {};

describe("the size ladder", () => {
  test("every size has the platform's shape, in ladder order", () => {
    expect(VM_IMAGE_SIZES.map((size) => size.name)).toEqual(Object.keys(LADDER) as VmImageSizeName[]);
    for (const size of VM_IMAGE_SIZES) {
      const [cpu, memoryGib, diskGib] = LADDER[size.name];
      expect([size.cpu, size.memoryMb, size.storageMb]).toEqual([cpu, memoryGib * 1024, diskGib * 1024]);
    }
  });

  test("every offered memory picks exactly its size, never a smaller one", () => {
    expect(VM_MEMORY_OPTIONS_MB).toEqual(VM_IMAGE_SIZES.map((size) => size.memoryMb));
    for (const size of VM_IMAGE_SIZES) expect(pickVmImageSizeForMemory(size.memoryMb)?.name).toBe(size.name);
  });

  test("a memory between two sizes boots the larger, and one past the ladder boots none", () => {
    for (const [index, size] of VM_IMAGE_SIZES.entries()) {
      const below = (VM_IMAGE_SIZES[index - 1]?.memoryMb ?? 0) + 1;
      expect(pickVmImageSizeForMemory(below)?.name).toBe(size.name);
    }
    expect(pickVmImageSizeForMemory(65536 + 1)).toBeNull();
  });
});

const PLANS: ReadonlyArray<{ plan: string; largest: VmImageSizeName; diskGib: number }> = [
  { plan: "pro", largest: "lg", diskGib: 128 },
  { plan: "max", largest: "2xl", diskGib: 256 },
];

describe.each(PLANS)("plan $plan (largest $largest)", ({ plan, largest, diskGib }) => {
  const cap = VM_IMAGE_SIZES.findIndex((size) => size.name === largest);

  test("its ceiling is its largest size's row", () => {
    const row = VM_IMAGE_SIZES[cap]!;
    expect(maxMemoryMbForPlan(plan, env)).toBe(row.memoryMb);
    expect(maxVcpusForPlan(plan, env)).toBe(row.cpu);
    expect(maxDiskMbForPlan(plan, env)).toBe(diskGib * 1024);
  });

  for (const [index, size] of VM_IMAGE_SIZES.entries()) {
    test(`${size.name}: ${index <= cap ? "offered" : "locked, with an upgrade"}`, () => {
      const offered = memoryOptionsMbForPlan(plan, env).includes(size.memoryMb);
      const locked = lockedMemoryOptionsMbForPlan(plan, env);
      expect(offered).toBe(index <= cap);
      expect(locked.memoryOptionsMb.includes(size.memoryMb)).toBe(index > cap);
      // Past the ceiling the person is sent to the plan that has it (asked only once the plan refused the size,
      // routeHelpers VmMemoryPlanError); Max has the whole ladder, so it is never sent anywhere.
      if (index > cap) expect(upgradePlanForMemory(size.memoryMb, plan, env)).toBe("max");
      if (plan === "max") expect(upgradePlanForMemory(size.memoryMb, plan, env)).toBeNull();
      // Each size's own disk is within the plan's disk.
      if (index <= cap) expect(size.storageMb).toBeLessThanOrEqual(maxDiskMbForPlan(plan, env));
    });
  }
});
