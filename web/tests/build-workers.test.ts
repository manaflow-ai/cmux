import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { buildWorkerCount, cgroupMemoryMax, parseMemoryMax } from "../build-workers";

const GIB = 1024 ** 3;

describe("next build workers under a cgroup memory cap", () => {
  test("no cap keeps Next's default", () => {
    expect(buildWorkerCount(null, 64)).toBeUndefined();
  });

  test("a 14 GiB cmux-linux slot on a many-core host holds 12 workers, not 63", () => {
    expect(buildWorkerCount(14 * GIB, 64)).toBe(12);
  });

  test("a cap that holds Next's default keeps it", () => {
    expect(buildWorkerCount(64 * GIB, 16)).toBeUndefined();
  });

  test("a tiny cap still builds with one worker", () => {
    expect(buildWorkerCount(1 * GIB, 8)).toBe(1);
  });

  test("memory.max values", () => {
    expect(parseMemoryMax("max\n")).toBeNull();
    expect(parseMemoryMax(`${14 * GIB}\n`)).toBe(14 * GIB);
    expect(parseMemoryMax("")).toBeNull();
  });

  test("the tightest memory.max between this cgroup and the root wins", () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "cgroup-"));
    fs.mkdirSync(path.join(root, "runner.slice/job.scope"), { recursive: true });
    fs.writeFileSync(path.join(root, "runner.slice/memory.max"), `${14 * GIB}\n`);
    fs.writeFileSync(path.join(root, "runner.slice/job.scope/memory.max"), "max\n");
    const self = path.join(root, "self-cgroup");
    fs.writeFileSync(self, "0::/runner.slice/job.scope\n");
    expect(cgroupMemoryMax(root, self)).toBe(14 * GIB);
    fs.writeFileSync(path.join(root, "runner.slice/memory.max"), "max\n");
    expect(cgroupMemoryMax(root, self)).toBeNull();
    fs.rmSync(root, { recursive: true });
  });
});
