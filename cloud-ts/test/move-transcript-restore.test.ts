import { afterAll, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { restoreTranscript, sha256 } from "../packages/client/src/move-git.ts";

const root = mkdtempSync(join(tmpdir(), "move-transcript-restore-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));

const rel = "2026/12/12/rollout-s1.jsonl";
const data = Buffer.from("cloud turns\n");
const files = [{ kind: "session" as const, rel, blob: { size: data.length, chunks: [sha256(data)] } }];

function restore(home: string, get: () => Promise<Uint8Array>) {
  return restoreTranscript({ get, put: async () => {}, missing: async () => [] }, "codex", home, root, files);
}

test("overlapping restores of the same Codex transcript keep the local backup", async () => {
  const home = join(root, "overlap");
  const dest = join(home, ".codex", "sessions", rel);
  mkdirSync(dirname(dest), { recursive: true });
  writeFileSync(dest, "local turns\n");

  const downloading = Promise.withResolvers<void>();
  const release = Promise.withResolvers<Uint8Array>();
  const first = restore(home, () => {
    downloading.resolve();
    return release.promise;
  });

  let second: string[];
  try {
    await downloading.promise;
    second = await restore(home, async () => data);
  } finally {
    release.resolve(data);
  }

  expect(second).toEqual([dest]);
  expect(await first).toEqual([]);
  expect(readFileSync(dest)).toEqual(data);
  expect(readFileSync(`${dest}.before-cloud-copy`, "utf8")).toBe("local turns\n");
  expect(readdirSync(dirname(dest)).sort()).toEqual(["rollout-s1.jsonl", "rollout-s1.jsonl.before-cloud-copy"]);
});

test("a failed transcript download leaves the local transcript ready for another restore", async () => {
  const home = join(root, "retry");
  const dest = join(home, ".codex", "sessions", rel);
  mkdirSync(dirname(dest), { recursive: true });
  writeFileSync(dest, "local turns\n");

  await expect(restore(home, async () => Buffer.from("damaged chunk"))).rejects.toThrow(/damaged/);
  expect(readFileSync(dest, "utf8")).toBe("local turns\n");
  expect(readdirSync(dirname(dest))).toEqual(["rollout-s1.jsonl"]);

  expect(await restore(home, async () => data)).toEqual([dest]);
  expect(readFileSync(dest)).toEqual(data);
  expect(readFileSync(`${dest}.before-cloud-copy`, "utf8")).toBe("local turns\n");
});
