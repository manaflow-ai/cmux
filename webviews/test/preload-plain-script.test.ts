// scripts/cloud-ergonomics.ts (cmuxterm-hq's cloud-ergonomics-linux probe) runs test/preload.ts as a plain
// `bun` script, outside `bun test`. A test-runner hook registered at preload time (beforeAll, afterEach) throws
// there, and the probe wrote no report: the lazy-chunk beforeAll until #61310, the perf budget gate's afterEach
// from 2026-12-01. This loads the preload the way the script does and fails on any such hook.
import { expect, test } from "bun:test";
import { join } from "node:path";

test("test/preload.ts loads as a plain script, outside bun test", () => {
  const env: Record<string, string | undefined> = { ...process.env };
  delete env.NODE_ENV;
  const webviews = join(import.meta.dir, "..");
  const run = Bun.spawnSync({
    cmd: [process.execPath, "-e", 'await import("./test/preload.ts"); console.log("preload loaded");'],
    cwd: webviews,
    env,
    stdout: "pipe",
    stderr: "pipe",
  });
  const out = `${run.stdout.toString()}${run.stderr.toString()}`;
  expect(out).not.toContain("outside of the test runner");
  expect(run.exitCode).toBe(0);
  expect(out).toContain("preload loaded");
}, 60_000);
