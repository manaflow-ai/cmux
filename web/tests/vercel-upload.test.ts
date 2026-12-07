import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// The Vercel CLI filters its upload with ignore@4.0.6 (bundled in the vercel
// package); the vercel-cli-ignore devDependency pins the same version, so this test sees the
// upload exactly as `vercel deploy` from the repository root builds it.
import ignore from "vercel-cli-ignore";

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../..");

/** The tracked files `vercel deploy` uploads from the repository root. */
function uploadedFiles(): string[] {
  const listed = Bun.spawnSync(["git", "ls-files", "-z"], { cwd: repoRoot });
  expect(listed.exitCode).toBe(0);
  const tracked = listed.stdout.toString().split("\0").filter(Boolean);
  const matcher = ignore().add(readFileSync(resolve(repoRoot, ".vercelignore"), "utf8"));
  return tracked.filter((file) => !matcher.ignores(file));
}

test("vercel deploy uploads every file the web build reads, under the CLI's file limit", () => {
  const uploaded = uploadedFiles();
  const kept = new Set(uploaded);

  // Inputs outside web/ (the shared_inputs of tools/vercel-ignore-build.sh).
  for (const file of [
    "CHANGELOG.md",
    "config/iroh/managed-relay-catalog.json",
    "workers/presence/src/generated/managedRelayCatalog.ts",
  ]) {
    expect(kept.has(file)).toBe(true);
  }

  // Every web/ file except its tests: the docs pages import web/scripts.
  const listed = Bun.spawnSync(["git", "ls-files", "-z", "web"], { cwd: repoRoot });
  const missing = listed.stdout
    .toString()
    .split("\0")
    .filter((file) => file && !file.startsWith("web/tests/") && !kept.has(file));
  expect(missing).toEqual([]);
  expect(kept.has("web/scripts/export-next-docs.ts")).toBe(true);

  // The deployments API refuses an upload of more than 15,000 files.
  expect(uploaded.length).toBeLessThan(15_000);
});
