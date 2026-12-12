import { expect, test } from "bun:test";
import { resolve } from "node:path";
import { stepper } from "../apps/cmux-bridge/src/moves.ts";

// A move's stages are timed in the order they ran, and a stage that threw says so.
test("stepper records each stage in order with its time, and marks a failed one", async () => {
  let t = 0;
  const { step, steps } = stepper(() => t);
  await step("snapshot", async () => void (t += 40));
  await expect(step("to_cloud", async () => { t += 7; throw new Error("boom"); })).rejects.toThrow("boom");
  expect(steps).toEqual([{ step: "snapshot", ms: 40 }, { step: "to_cloud", ms: 7, failed: true }]);
});

test("move --json returns stage timing with a failed move", async () => {
  const path = `/tmp/cloud-move-${crypto.randomUUID()}`;
  const cli = resolve(import.meta.dir, "../apps/cmux-bridge/src/cli.ts");
  const proc = Bun.spawn([process.execPath, cli, "move", "--session", "test", "--on", "cloud", "--json", "--socket", `${path}/socket`], {
    env: { CMUX_CLOUD_V2_URL: "http://127.0.0.1:1", CMUX_CLOUD_V2_STATE: `${path}/state` },
    stdout: "pipe",
    stderr: "inherit",
  });
  const [body, exit] = await Promise.all([new Response(proc.stdout).json(), proc.exited]);
  expect(exit).toBe(1);
  expect(body).toMatchObject({
    error: { code: "failed", message: expect.stringContaining("agent daemon is not reachable") },
    steps: [{ step: "local_get", ms: expect.any(Number), failed: true }],
    totalMs: expect.any(Number),
  });
});
