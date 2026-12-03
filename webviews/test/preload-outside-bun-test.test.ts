// scripts/cloud-ergonomics.ts (cmuxterm-hq's cloud-ergonomics-linux probe) loads test/preload.ts as a
// plain script. A test-runner hook the preload registers outside `bun test` throws there, and the probe
// writes no report: the lazy-chunk beforeAll did (cmux#61310), then the perf budget gate's afterEach.
// This runs the preload the way the probe does and fails on any such hook.
import { expect, test } from "bun:test";
import { join } from "node:path";

test("test/preload.ts loads as a plain script, outside bun test", () => {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) if (value !== undefined && key !== "NODE_ENV") env[key] = value;
  const run = Bun.spawnSync([process.execPath, join(import.meta.dir, "preload.ts")], {
    cwd: join(import.meta.dir, ".."),
    env,
    stdout: "pipe",
    stderr: "pipe",
  });
  const stderr = run.stderr.toString();
  expect({ exitCode: run.exitCode, outsideRunner: /outside of the test runner/.test(stderr) }).toEqual({
    exitCode: 0,
    outsideRunner: false,
  });
}, 60_000);
