import { afterAll, expect, test } from "bun:test";
import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ProjectionFetch } from "@cloud-ts/protocol/ext/folder";
import { type Fetcher, FRESH_MS, ProjectedTree } from "../apps/machine/src/ext/projection.ts";
import { ProjectionError, ProjectionSource } from "../packages/client/src/projection.ts";
import { tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// RFD 0206, Cloud v2: what a chat's machine does when the computer's folder it was projected from is deleted.
// This pins today's behavior; the RFD records it as a decided gap. The machine reads the folder and never writes
// it (the protocol has `list`, `read`, `bulk` and `changes`, nothing else), so nothing on the computer can be
// touched. On the machine the folder lists as empty: every name is gone and the bytes kept of the computer's
// files are dropped. What the agent wrote lives in the overlay's upper directory, which this tree never sees and
// which is never sent anywhere; it stays on the machine, with no way back to a computer.

const dir = tempReal("cloud-ts-projection-source-deleted-");
const sources: ProjectionSource[] = [];
afterAll(() => {
  for (const s of sources) s.stopWatching();
  removeDir(dir);
});

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function until(f: () => Promise<boolean>, ms = 8000): Promise<boolean> {
  for (const end = Date.now() + ms; Date.now() < end; ) {
    if (await f()) return true;
    await sleep(40);
  }
  return false;
}

test("the computer's folder deleted: the machine lists it empty, drops the bytes it kept, and sends nothing back", async () => {
  const f = join(dir, "folder");
  mkdirSync(join(f, "src", "deep"), { recursive: true });
  writeFileSync(join(f, "a.txt"), "one\n");
  writeFileSync(join(f, "src", "b.txt"), "b\n");
  writeFileSync(join(f, "src", "deep", "c.txt"), "c\n");
  const src = new ProjectionSource(f);
  sources.push(src);
  const asked: ProjectionFetch[] = [];
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    try {
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    } catch (e) {
      return Response.json({ code: e instanceof ProjectionError ? e.code : "EIO" }, { status: 404 });
    }
  };
  const cache = join(dir, "cache");
  const tree = new ProjectedTree(src.projection(), fetcher, cache);
  const freshen = async () => {
    await sleep(FRESH_MS + 20);
    await tree.fresh();
    await (tree as unknown as { polling: Promise<void> | null }).polling;
  };

  const top = await tree.children(tree.root);
  const a = top.get("a.txt")!;
  const srcDir = top.get("src")!;
  const b = (await tree.children(srcDir)).get("b.txt")!;
  const deep = (await tree.children(srcDir)).get("deep")!;
  const c = (await tree.children(deep)).get("c.txt")!;
  expect(new TextDecoder().decode(await tree.read(b, 0, 100))).toBe("b\n");
  expect(existsSync(join(cache, String(b.ino)))).toBe(true); // the machine keeps the computer's bytes it read
  await freshen(); // the watch begins

  rmSync(f, { recursive: true });
  expect(
    await until(async () => {
      await freshen();
      return (await tree.children(tree.root)).size === 0;
    }),
  ).toBe(true);
  // Every name under the folder is gone, and the bytes kept of its files are dropped.
  expect([a.gone, srcDir.gone, b.gone, deep.gone, c.gone]).toEqual([true, true, true, true, true]);
  expect(existsSync(join(cache, String(b.ino)))).toBe(false);
  // Nothing was ever sent to the computer but questions: no write, no delete, no copy back.
  expect([...new Set(asked.map((q) => q.op))].every((op) => ["list", "read", "bulk", "changes"].includes(op))).toBe(true);
}, 60_000);
