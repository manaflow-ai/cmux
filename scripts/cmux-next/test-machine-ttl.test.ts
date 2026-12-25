import { describe, expect, test } from "bun:test";
import { TEST_MACHINE_TTL_S, testMachineTtl } from "./cloud-journey";

describe("synthetic Cloud machine TTL", () => {
  test("adds the six-hour TTL to CI-owned synthetic names", () => {
    for (const name of ["auto journey aj-123", "autocloud sync probe", "cmux-test-chief-123", "cmux-test-exec-abc", "cloud fork placement x 1", "cloud count probe x 1", "selftest run owner", "two-owner-a", "cmuxnp kvmz t1 abc", "rfd0080-abc"]) {
      expect(testMachineTtl({ name, size: { cpu: 2 } }, { GITHUB_ACTIONS: "true" })).toEqual({ name, size: { cpu: 2 }, ttl_seconds: TEST_MACHINE_TTL_S });
    }
  });

  test("leaves user-facing, local, and explicitly configured creates unchanged", () => {
    const devloop = { name: "cloud devloop personal", size: { cpu: 4 } };
    expect(testMachineTtl(devloop, { GITHUB_ACTIONS: "true" })).toBe(devloop);
    expect(testMachineTtl({ name: "auto journey aj-123" }, {})).toEqual({ name: "auto journey aj-123", ttl_seconds: TEST_MACHINE_TTL_S });
    const explicit = { name: "auto journey aj-123", ttl_seconds: 900 };
    expect(testMachineTtl(explicit, { GITHUB_ACTIONS: "true" })).toBe(explicit);
  });
});
