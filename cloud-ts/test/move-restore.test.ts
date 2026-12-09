import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type BlobIO, restoreTranscript, stageTranscript, uploadFiles } from "../packages/client/src/move-git.ts";
import { MOVE_CHUNK_BYTES } from "@cloud-ts/protocol/ext/move";

function store() {
  const m = new Map<string, Uint8Array>();
  let gets = 0;
  const io: BlobIO = {
    missing: async (s) => s.filter((x) => !m.has(x)),
    put: async (sha, d) => void m.set(sha, d.slice()),
    get: async (sha) => (gets++, m.get(sha)!),
  };
  return { io, gets: () => gets };
}

const bytes = (n: number, seed: number) => Buffer.from(Array.from({ length: n }, (_, i) => (i * 7 + seed) % 251));

test("a transcript that only grew is fetched for its new chunks alone, and an identical one not at all", async () => {
  const dir = mkdtempSync(join(tmpdir(), "move-restore-"));
  try {
    const home = join(dir, "home");
    const cwd = join(dir, "proj");
    const projDir = join(home, ".claude", "projects", cwd.replace(/[^a-zA-Z0-9]/g, "-"));
    mkdirSync(projDir, { recursive: true });
    const dest = join(projDir, "s.jsonl");
    const old = bytes(MOVE_CHUNK_BYTES * 3, 1);
    writeFileSync(dest, old);
    const grown = Buffer.concat([old, bytes(MOVE_CHUNK_BYTES + 5, 9)]);
    const src = join(dir, "remote.jsonl");
    writeFileSync(src, grown);
    const s = store();
    const [blob] = await uploadFiles(s.io, [src]);
    const files = [{ kind: "session" as const, rel: "s.jsonl", blob: blob! }];
    const written = await restoreTranscript(s.io, "claude", home, cwd, files);
    expect(written).toEqual([dest]);
    expect(s.gets()).toBe(2); // only the two chunks the local copy lacked
    expect(readFileSync(dest).equals(grown)).toBe(true);
    expect(readFileSync(`${dest}.before-cloud-copy`).equals(old)).toBe(true);
    // Identical now: nothing is fetched or written.
    const again = await restoreTranscript(s.io, "claude", home, cwd, files);
    expect(again).toEqual([]);
    expect(s.gets()).toBe(2);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("a staged transcript changes nothing until commit, and discard leaves no trace", async () => {
  const dir = mkdtempSync(join(tmpdir(), "move-stage-"));
  try {
    const home = join(dir, "home");
    const cwd = join(dir, "proj");
    const projDir = join(home, ".claude", "projects", cwd.replace(/[^a-zA-Z0-9]/g, "-"));
    mkdirSync(projDir, { recursive: true });
    const dest = join(projDir, "s.jsonl");
    writeFileSync(dest, "local");
    const src = join(dir, "r");
    writeFileSync(src, "cloud turns");
    const s = store();
    const [blob] = await uploadFiles(s.io, [src]);
    const files = [{ kind: "session" as const, rel: "s.jsonl", blob: blob! }];
    const staged = await stageTranscript(s.io, "claude", home, cwd, files);
    expect(readFileSync(dest, "utf8")).toBe("local");
    staged.discard();
    expect(existsSync(`${dest}.incoming`)).toBe(false);
    expect(readFileSync(dest, "utf8")).toBe("local");
    const again = await stageTranscript(s.io, "claude", home, cwd, files);
    again.commit();
    expect(readFileSync(dest, "utf8")).toBe("cloud turns");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
