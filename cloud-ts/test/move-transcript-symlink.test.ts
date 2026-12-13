import { afterAll, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { claudeProjectDir, claudeRestoreDir, restoreTranscript } from "../packages/client/src/move-git.ts";

// Bring Back wrote a Claude transcript under the folder named from the cwd as given (/tmp/x -> -tmp-x), while
// Claude Code reads the one named from its real working directory (/private/tmp/x on macOS -> -private-tmp-x).
const root = realpathSync(mkdtempSync(join(tmpdir(), "move-transcript-symlink-")));
afterAll(() => rmSync(root, { recursive: true, force: true }));
const real = join(root, "real", "repo");
mkdirSync(real, { recursive: true });
const link = join(root, "link");
symlinkSync(join(root, "real"), link);
const linked = join(link, "repo");

const io = (blobs: Map<string, Uint8Array>) => ({ get: async (sha: string) => blobs.get(sha)!, put: async () => {}, has: async () => [] }) as never;

async function restore(home: string, body: string) {
  const data = new TextEncoder().encode(body);
  const sha = new Bun.CryptoHasher("sha256").update(data).digest("hex");
  const files = [{ kind: "session" as const, rel: "s1.jsonl", blob: { size: data.length, chunks: [sha] } }];
  return restoreTranscript(io(new Map([[sha, data]])), "claude", home, linked, files as never);
}

test("a symlinked cwd lands where Claude reads it: the real path's project folder", async () => {
  const home = join(root, "home-a");
  const written = await restore(home, "cloud turns\n");
  const want = join(claudeProjectDir(home, real), "s1.jsonl");
  expect(written).toEqual([want]);
  expect(readFileSync(want, "utf8")).toBe("cloud turns\n");
  expect(existsSync(join(claudeProjectDir(home, linked), "s1.jsonl"))).toBe(false);
});

test("a folder that already holds the session wins and keeps the old copy aside", async () => {
  const home = join(root, "home-b");
  const held = join(home, ".claude", "projects", "-some-other-spelling");
  mkdirSync(held, { recursive: true });
  writeFileSync(join(held, "s1.jsonl"), "before the move\n");
  expect(claudeRestoreDir(home, linked, "s1.jsonl")).toBe(held);
  await restore(home, "cloud turns\n");
  expect(readFileSync(join(held, "s1.jsonl"), "utf8")).toBe("cloud turns\n");
  expect(readFileSync(join(held, "s1.jsonl.before-cloud-copy"), "utf8")).toBe("before the move\n");
});

test("a cwd that is not here keeps its given spelling", () => {
  const home = join(root, "home-c");
  expect(claudeRestoreDir(home, "/nowhere/repo")).toBe(claudeProjectDir(home, "/nowhere/repo"));
});
