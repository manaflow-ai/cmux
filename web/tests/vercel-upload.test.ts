import { expect, test } from "bun:test";
import { execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

// The Vercel CLI filters its upload with ignore@4.0.6 (bundled in the vercel
// package); the vercel-cli-ignore devDependency pins the same version, so this test sees the
// upload exactly as `vercel deploy` from the repository root builds it.
import ignore from "vercel-cli-ignore";

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const execFileAsync = promisify(execFile);

/** The tracked files under `paths` (the whole repository when empty). */
async function trackedFiles(...paths: string[]): Promise<string[]> {
  const { stdout } = await execFileAsync("git", ["ls-files", "-z", ...paths], {
    cwd: repoRoot,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  return stdout.split("\0").filter(Boolean);
}

test("vercel deploy uploads every file the web build reads, under the CLI's file limit", async () => {
  const matcher = ignore().add(readFileSync(resolve(repoRoot, ".vercelignore"), "utf8"));
  const uploaded = (await trackedFiles()).filter((file: string) => !matcher.ignores(file));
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
  const missing = (await trackedFiles("web")).filter(
    (file: string) => !file.startsWith("web/tests/") && !kept.has(file),
  );
  expect(missing).toEqual([]);
  expect(kept.has("web/scripts/export-next-docs.ts")).toBe(true);

  // The deployments API refuses an upload of more than 15,000 files.
  expect(uploaded.length).toBeLessThan(15_000);
});
