import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// vault-e2e.yml checks out only scripts/ (sparse) and runs vault-e2e.ts, which imports cloud-journey.ts. Since
// #75731 cloud-journey.ts read tests/fixtures/model-stub/codex_stub_config.py at import time, so every run of that
// workflow died before its first step: "ENOENT: no such file or directory, open
// '.../e2e/tests/fixtures/model-stub/codex_stub_config.py'" (run 48653170939). Importing it needs scripts/cmux-next
// only; a fixture is read when the step that uses it runs.
test("cloud-journey.ts imports from a checkout that has scripts/cmux-next and no tests/", () => {
  const root = mkdtempSync(join(tmpdir(), "journey-sparse-"));
  try {
    const dir = join(root, "scripts", "cmux-next");
    mkdirSync(dir, { recursive: true });
    for (const name of readdirSync(import.meta.dir)) if (name.endsWith(".ts")) copyFileSync(join(import.meta.dir, name), join(dir, name));
    const r = spawnSync(process.execPath, ["-e", `await import(${JSON.stringify(join(dir, "cloud-journey.ts"))})`], { cwd: root, encoding: "utf8" });
    expect(r.stderr).not.toContain("ENOENT");
    expect(r.status).toBe(0);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
