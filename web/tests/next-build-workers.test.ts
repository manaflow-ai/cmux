import { describe, expect, test } from "bun:test";
import { MAX_BUILD_WORKERS, buildWorkerCount } from "../build-workers";

describe("buildWorkerCount", () => {
  test("a 191-core runner gets the cap, not 190 workers", () => {
    expect(buildWorkerCount({}, 191)).toBe(MAX_BUILD_WORKERS);
  });
  test("small machines keep one core free, never below 1", () => {
    expect(buildWorkerCount({}, 4)).toBe(3);
    expect(buildWorkerCount({}, 1)).toBe(1);
  });
  test("NEXT_BUILD_CPUS overrides; junk is ignored", () => {
    expect(buildWorkerCount({ NEXT_BUILD_CPUS: "2" }, 191)).toBe(2);
    expect(buildWorkerCount({ NEXT_BUILD_CPUS: "x" }, 191)).toBe(MAX_BUILD_WORKERS);
  });
});
