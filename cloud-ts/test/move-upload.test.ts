import { expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type BlobIO, MOVE_PARALLEL, pool, sha256, uploadFiles } from "../packages/client/src/move-git.ts";
import { MOVE_CHUNK_BYTES } from "@cloud-ts/protocol/ext/move";

function fakeStore(have: string[] = []) {
  const stored = new Map<string, Uint8Array>();
  let missingCalls = 0;
  let inFlight = 0;
  let peak = 0;
  const io: BlobIO = {
    missing: async (shas) => {
      missingCalls++;
      return shas.filter((s) => !have.includes(s) && !stored.has(s));
    },
    put: async (sha, data) => {
      peak = Math.max(peak, ++inFlight);
      await new Promise((r) => setTimeout(r, 5));
      inFlight--;
      stored.set(sha, data.slice());
    },
    get: async (sha) => stored.get(sha)!,
  };
  return { io, stored, calls: () => missingCalls, peak: () => peak };
}

test("uploadFiles asks once for every file and sends each missing chunk once, several at a time", async () => {
  const dir = mkdtempSync(join(tmpdir(), "move-upload-"));
  try {
    const big = Buffer.alloc(MOVE_CHUNK_BYTES * 4 + 10);
    big.forEach((_, i) => (big[i] = i % 251));
    const a = join(dir, "a");
    const b = join(dir, "b");
    const empty = join(dir, "empty");
    writeFileSync(a, big);
    writeFileSync(b, Buffer.from("small side file"));
    writeFileSync(empty, "");
    const store = fakeStore();
    const refs = await uploadFiles(store.io, [a, b, empty]);
    expect(store.calls()).toBe(1);
    expect(refs.map((r) => r.size)).toEqual([big.length, 15, 0]);
    expect(refs[2]!.chunks).toEqual([]);
    expect(store.peak()).toBeGreaterThan(1);
    expect(store.peak()).toBeLessThanOrEqual(MOVE_PARALLEL);
    // What is stored rebuilds the file, chunk by chunk.
    const back = Buffer.concat(refs[0]!.chunks.map((s) => store.stored.get(s)!));
    expect(back.equals(big)).toBe(true);
    for (const [sha, d] of store.stored) expect(sha256(d)).toBe(sha);
    // A repeat sends nothing.
    const again = fakeStore([...store.stored.keys()]);
    await uploadFiles(again.io, [a, b]);
    expect(again.stored.size).toBe(0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("pool keeps results in order, honors the limit, and stops on the first failure", async () => {
  let live = 0;
  let peak = 0;
  const out = await pool([1, 2, 3, 4, 5, 6, 7], 3, async (n) => {
    peak = Math.max(peak, ++live);
    await new Promise((r) => setTimeout(r, 3));
    live--;
    return n * 2;
  });
  expect(out).toEqual([2, 4, 6, 8, 10, 12, 14]);
  expect(peak).toBe(3);
  await expect(pool([1, 2, 3], 1, async (n) => { if (n === 2) throw new Error("boom"); return n; })).rejects.toThrow("boom");
});
