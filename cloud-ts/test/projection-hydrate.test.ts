import { afterAll, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ProjectionFetch } from "@cloud-ts/protocol/ext/folder";
import { type HydrateOptions, type HydratedTree, hydrateSettings, hydrateTier, startHydration } from "../apps/machine/src/ext/projection-hydrate.ts";
import { type Fetcher, ProjectedTree } from "../apps/machine/src/ext/projection.ts";
import { ProjectionError, ProjectionSource } from "../packages/client/src/projection.ts";
import { tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A projected folder ends up on the machine whole: once the chat is running, what nothing read yet is
// fetched behind it (projection-hydrate.ts), so reads stop costing a round trip to the person's
// computer and a computer that goes away takes nothing with it.
//
// The regression: only what was read (and a little fetched ahead) was ever on the machine. A chat whose
// computer closed its lid failed every read of a file it had not opened before, with EIO.

const dir = tempReal("cloud-ts-projection-hydrate-");
const sources: ProjectionSource[] = [];
afterAll(() => {
  for (const s of sources) s.stopWatching();
  removeDir(dir);
});

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function until(f: () => boolean | Promise<boolean>, ms = 8000): Promise<boolean> {
  for (const end = Date.now() + ms; Date.now() < end; ) {
    if (await f()) return true;
    await sleep(10);
  }
  return false;
}

const BIG = 700 * 1024; // three blocks: fetched by itself, a run at a time
const big = (seed: number) => {
  const b = Buffer.alloc(BIG);
  for (let i = 0; i < b.length; i++) b[i] = (i * 31 + seed) & 0xff;
  return b;
};

/** A checkout: sources, a file past a block, git objects, dependency output. */
function checkout(name: string): { f: string; src: ProjectionSource; paths: string[] } {
  const f = join(dir, name);
  for (const d of ["src/deep", ".git/objects/pack", ".git/refs/heads", "node_modules/pkg/lib", "docs"]) mkdirSync(join(f, d), { recursive: true });
  const files: Record<string, string | Buffer> = {
    "README.md": "# readme\n",
    "src/main.ts": "export const main = 1;\n",
    "src/deep/util.ts": "export const util = 2;\n",
    "docs/big.bin": big(1),
    ".git/HEAD": "ref: refs/heads/main\n",
    ".git/refs/heads/main": `${"a".repeat(40)}\n`,
    ".git/objects/pack/pack-1.pack": big(2),
    "node_modules/pkg/index.js": "module.exports = 3;\n",
    "node_modules/pkg/lib/x.js": "module.exports = 4;\n",
  };
  for (const [p, data] of Object.entries(files)) writeFileSync(join(f, p), data);
  const src = new ProjectionSource(f);
  sources.push(src);
  return { f, src, paths: Object.keys(files) };
}

function treeOver(src: ProjectionSource, name: string) {
  const asked: ProjectionFetch[] = [];
  let down = false;
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    if (down) return Response.json({ code: "EIO" }, { status: 503 });
    try {
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    } catch (e) {
      return Response.json({ code: e instanceof ProjectionError ? e.code : "EIO" }, { status: 404 });
    }
  };
  const cacheDir = join(dir, "cache", name);
  return { tree: new ProjectedTree(src.projection(), fetcher, cacheDir), asked, cacheDir, setDown: (v: boolean) => (down = v) };
}

/** Fast clocks, a disk with room, and a file server nobody is calling. */
const quick = (cacheDir: string, more: Partial<HydrateOptions> = {}): HydrateOptions => ({
  cacheDir,
  ops: () => 0,
  env: { CLOUD_TS_PROJECTION_HYDRATE_RATE: "0" },
  disk: () => ({ free: 1e12, total: 1e12 }),
  startMaxMs: 0,
  quietMs: 30,
  pollMs: 5,
  awayRetryMs: 20,
  retryMs: 5,
  maintainMs: 15,
  ...more,
});

type AnyNode = Parameters<ProjectedTree["read"]>[0];
async function nodeAt(tree: ProjectedTree, path: string): Promise<AnyNode> {
  let at: AnyNode = tree.root;
  for (const part of path.split("/")) at = (await tree.children(at)).get(part)!;
  return at;
}
const bytesAt = async (tree: ProjectedTree, path: string) => Buffer.from(await tree.read(await nodeAt(tree, path), 0, 1 << 22));

test("settings: on by default, off by a word, caps by number", () => {
  expect(hydrateSettings({}).on).toBe(true);
  expect(hydrateSettings({}).maxBytes).toBe(8 * 1024 * 1024 * 1024);
  for (const v of ["0", "off", "false", "no", " OFF "]) expect(hydrateSettings({ CLOUD_TS_PROJECTION_HYDRATE: v }).on).toBe(false);
  expect(hydrateSettings({ CLOUD_TS_PROJECTION_HYDRATE: "1" }).on).toBe(true);
  expect(hydrateSettings({ CLOUD_TS_PROJECTION_HYDRATE_BYTES: "1000", CLOUD_TS_PROJECTION_HYDRATE_RATE: "0" })).toEqual({ on: true, maxBytes: 1000, rate: 0 });
  expect(hydrateSettings({ CLOUD_TS_PROJECTION_HYDRATE_BYTES: "lots" }).maxBytes).toBe(8 * 1024 * 1024 * 1024);
});

test("the folder's own files come first, then git's objects, then dependency and build output", () => {
  expect(hydrateTier([], "src", 0)).toBe(0);
  expect(hydrateTier([], ".git", 0)).toBe(0);
  expect(hydrateTier([".git"], "refs", 0)).toBe(0);
  expect(hydrateTier([".git"], "objects", 0)).toBe(1);
  expect(hydrateTier([".git", "modules", "sub"], "objects", 0)).toBe(1);
  expect(hydrateTier([".git", "objects"], "pack", 1)).toBe(1);
  expect(hydrateTier(["src"], "objects", 0)).toBe(0);
  expect(hydrateTier([], "node_modules", 0)).toBe(2);
  expect(hydrateTier(["node_modules", "pkg"], "lib", 2)).toBe(2);
  expect(hydrateTier(["crates", "a"], "target", 0)).toBe(2);
});

test("the whole folder comes down behind the chat, and reads then need no computer", async () => {
  const { f, src, paths } = checkout("whole");
  const { tree, asked, cacheDir, setDown } = treeOver(src, "whole");
  const h = startHydration(tree, quick(cacheDir));
  expect(await until(() => h.stats().state === "done")).toBe(true);
  const s = h.stats();
  expect(s.files).toBe(paths.length);
  expect(s.skipped).toBe(0);
  expect(s.bytes).toBeGreaterThanOrEqual(2 * BIG);
  // Dependency output was asked for after everything else, git's objects after the folder's own files.
  const order = asked.flatMap((a) => (a.op === "bulk" ? a.paths : a.op === "read" ? [a.path] : []));
  const first = (p: string) => order.findIndex((x) => x === p);
  expect(first("src/deep/util.ts")).toBeGreaterThanOrEqual(0);
  expect(first(".git/objects/pack/pack-1.pack")).toBeGreaterThan(first("src/deep/util.ts"));
  expect(first(".git/objects/pack/pack-1.pack")).toBeGreaterThan(first("docs/big.bin"));
  expect(first("node_modules/pkg/lib/x.js")).toBeGreaterThan(first(".git/objects/pack/pack-1.pack"));
  // The computer goes away: every file still reads, whole.
  setDown(true);
  const before = asked.length;
  expect((await bytesAt(tree, "src/deep/util.ts")).toString()).toBe("export const util = 2;\n");
  expect((await bytesAt(tree, "node_modules/pkg/lib/x.js")).toString()).toBe("module.exports = 4;\n");
  expect((await bytesAt(tree, "docs/big.bin")).equals(big(1))).toBe(true);
  expect((await bytesAt(tree, ".git/objects/pack/pack-1.pack")).equals(big(2))).toBe(true);
  expect(asked.slice(before).filter((a) => a.op === "read" || a.op === "bulk" || a.op === "list")).toEqual([]);
  h.stop();
  await h.done;
  void f;
});

test("nothing is fetched while the chat is using the folder", async () => {
  const { src } = checkout("yield");
  const { tree, asked, cacheDir } = treeOver(src, "yield");
  // In use means: each time the hydrator looks, there were calls since it last did. (Calls made by a timer come late on
  // a loaded computer, and that is a pause.)
  let ops = 0;
  let busy = true;
  const h = startHydration(tree, quick(cacheDir, { ops: () => (busy ? (ops += 1_000_000) : ops), quietMs: 60 }));
  await sleep(250);
  // The kernel has been calling the whole time: not one question was asked for the hydrator.
  expect(asked).toEqual([]);
  expect(h.stats().state).toBe("paused");
  expect(h.stats().bytes).toBe(0);
  busy = false;
  expect(await until(() => h.stats().state === "done")).toBe(true);
  // A call in the middle of a pass stops it before its next question.
  const again = checkout("yield-mid");
  const t = treeOver(again.src, "yield-mid");
  let ops2 = 0;
  let hold = false;
  const h2 = startHydration(t.tree, quick(t.cacheDir, { ops: () => (hold ? (ops2 += 1_000_000) : ops2), quietMs: 80 }));
  expect(await until(() => t.asked.length > 0)).toBe(true);
  hold = true;
  expect(await until(() => ["paused", "done"].includes(h2.stats().state))).toBe(true);
  await sleep(120); // past any question already on its way
  const during = t.asked.length;
  await sleep(150);
  expect(t.asked.length).toBe(during);
  expect(["paused", "done"]).toContain(h2.stats().state);
  hold = false;
  expect(await until(() => h2.stats().state === "done")).toBe(true);
  h.stop();
  h2.stop();
  await Promise.all([h.done, h2.done]);
});

test("an agent that only waits does not hold the rest of the folder back", async () => {
  // An idle Claude Code asks for attributes in its folder a few times a second for as long as it lives. Counted
  // as use, that left the hydrator paused for the whole chat (seen on a hosted machine: 122 files, then nothing).
  const { src } = checkout("idle");
  const { tree, cacheDir } = treeOver(src, "idle");
  let ops = 0;
  const idle = setInterval(() => ops++, 100); // 10 calls a second
  const h = startHydration(tree, quick(cacheDir, { ops: () => ops, quietMs: 200, pollMs: 100, idleRate: 30 }));
  expect(await until(() => h.stats().state === "done")).toBe(true);
  expect(h.stats().files).toBeGreaterThan(0);
  clearInterval(idle);
  h.stop();
  await h.done;
});

test("it stops at the byte cap, and never fills the disk past headroom", async () => {
  const { src } = checkout("cap");
  const capped = treeOver(src, "cap");
  const cap = 300 * 1024;
  const h = startHydration(capped.tree, quick(capped.cacheDir, { env: { CLOUD_TS_PROJECTION_HYDRATE_BYTES: String(cap), CLOUD_TS_PROJECTION_HYDRATE_RATE: "0" } }));
  expect(await until(() => h.stats().state === "partial")).toBe(true);
  expect(h.stats().reason).toBe("bytes");
  expect(h.stats().bytes).toBeLessThanOrEqual(cap);
  // The small files of the folder itself came before the cap was met. (Which folder in it is next is the disk's order.)
  expect(capped.asked.some((a) => a.op === "bulk" && a.paths.includes("README.md"))).toBe(true);
  h.stop();

  const full = treeOver(src, "disk");
  const GIB = 1024 * 1024 * 1024;
  const h2 = startHydration(full.tree, quick(full.cacheDir, { disk: () => ({ free: 2 * GIB - 1, total: 10 * GIB }) }));
  expect(await until(() => h2.stats().state === "partial")).toBe(true);
  expect(h2.stats().reason).toBe("disk");
  expect(h2.stats().bytes).toBe(0);
  expect(full.asked.filter((a) => a.op === "read" || a.op === "bulk")).toEqual([]);
  h2.stop();
  await Promise.all([h.done, h2.done]);
});

test("a computer that goes away is waited for, and the walk goes on when it is back", async () => {
  const { src, paths } = checkout("away");
  const { tree, cacheDir, setDown } = treeOver(src, "away");
  setDown(true);
  const h = startHydration(tree, quick(cacheDir));
  expect(await until(() => h.stats().state === "away")).toBe(true);
  await sleep(80);
  expect(h.stats().state).toBe("away");
  expect(h.stats().bytes).toBe(0);
  setDown(false);
  expect(await until(() => h.stats().state === "done")).toBe(true);
  expect(h.stats().files).toBe(paths.length);
  setDown(true);
  expect((await bytesAt(tree, "docs/big.bin")).equals(big(1))).toBe(true);
  h.stop();
  await h.done;
});

test("a file that changes on the computer is fetched again in its new version", async () => {
  const { f, src } = checkout("changed");
  const { tree, cacheDir, setDown } = treeOver(src, "changed");
  const h = startHydration(tree, quick(cacheDir));
  expect(await until(() => h.stats().state === "done")).toBe(true);
  // The tree asks what changed once (the computer watches from then on), then the file is edited there.
  await tree.askNow();
  const passes = h.stats().passes;
  writeFileSync(join(f, "src", "main.ts"), "export const main = 'the new version, longer than the old';\n");
  // The computer's word that something changed reaches the tree (Ext `changed` -> `askNow`); the hydrator walks again.
  expect(
    await until(async () => {
      await tree.askNow();
      return h.stats().passes > passes && h.stats().state === "done" && tree.missing(await nodeAt(tree, "src/main.ts")) === 0;
    }),
  ).toBe(true);
  setDown(true);
  expect((await bytesAt(tree, "src/main.ts")).toString()).toBe("export const main = 'the new version, longer than the old';\n");
  h.stop();
  await h.done;
});

test("the walk stops listing at the tree's entry cap, and says the folder is only partly here", async () => {
  // A tree at 70% of its cap: one directory's entries are held, the other's would have to be asked for.
  type N = AnyNode & { kids?: Map<string, N>; bytes?: number };
  const node = (t: "f" | "d", size = 0): N => ({ ino: 0, t, mode: 0o644, size, mtime: 0, mtimeNs: 0, name: "" }) as unknown as N;
  const held = node("d");
  const unheld = node("d");
  const here = node("f", 10);
  const there = node("f", 10);
  held.kids = new Map([["here.txt", here]]);
  const root = node("d");
  root.kids = new Map([
    ["held", held],
    ["unheld", unheld],
  ]);
  const listedNow = new Set<N>([root, held]);
  const asked: N[] = [];
  const filled: N[] = [];
  const stub: HydratedTree = {
    root,
    cap: 1000,
    stats: { nodes: 700, changed: 0 },
    children: async (d) => {
      asked.push(d as N);
      if (d === unheld) (unheld.kids = new Map([["there.txt", there]])), listedNow.add(unheld);
      return (d as N).kids ?? new Map();
    },
    isAway: () => false,
    askNow: async () => {},
    attached: () => true,
    listed: (d) => listedNow.has(d as N),
    missing: (f) => (filled.includes(f as N) ? 0 : (f as N).size),
    fill: async (files) => (filled.push(...(files as N[])), true),
  };
  const h = startHydration(stub, quick(join(dir, "cache", "stub")));
  expect(await until(() => h.stats().state === "partial")).toBe(true);
  expect(h.stats().reason).toBe("nodes");
  // What is held is made whole; what would make the tree forget something the chat may be using is not asked for.
  expect(filled).toEqual([here]);
  expect(asked).not.toContain(unheld);
  h.stop();
  await h.done;
  // Under the cap the same folder is walked whole.
  stub.stats.nodes = 10;
  const h2 = startHydration(stub, quick(join(dir, "cache", "stub")));
  expect(await until(() => h2.stats().state === "done")).toBe(true);
  expect(filled).toContain(there);
  h2.stop();
  await h2.done;
});

test("turned off, it asks nothing", async () => {
  const { src } = checkout("off");
  const { tree, asked, cacheDir } = treeOver(src, "off");
  const h = startHydration(tree, quick(cacheDir, { env: { CLOUD_TS_PROJECTION_HYDRATE: "0" } }));
  await sleep(80);
  expect(h.stats().state).toBe("off");
  expect(asked).toEqual([]);
  h.stop();
  await h.done;
});

test("parking stops outbound fetches immediately and unparking resumes to done", async () => {
  const { src } = checkout("park");
  let parked = false;
  let resume: (() => void) | null = null;
  let waitP = Promise.resolve();
  const park = () => {
    parked = true;
    waitP = new Promise<void>((r) => (resume = r));
  };
  const unpark = () => {
    parked = false;
    resume?.();
    resume = null;
  };
  const asked: ProjectionFetch[] = [];
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    await sleep(20);
    if (parked) throw new Error("machine parked");
    const a = await src.answer(ask);
    return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
  };
  const cacheDir = join(dir, "cache", "park");
  const tree = new ProjectedTree(src.projection(), fetcher, cacheDir);
  const h = startHydration(tree, quick(cacheDir, { parked: () => parked, waitUnpark: () => waitP }));
  expect(await until(() => asked.length >= 1)).toBe(true);
  park();
  await sleep(60);
  const atPark = asked.length;
  await sleep(120);
  // Zero requests while parked (so no reply can arrive at a paused VM and wake it).
  expect(asked.length).toBe(atPark);
  expect(h.stats().state).toBe("paused");
  unpark();
  expect(await until(() => h.stats().state === "done")).toBe(true);
  expect(h.stats().skipped).toBe(0);
  h.stop();
  await h.done;
});

test("hydrator yields during latency-bound foreground walks and reads even when ops/sec stays below idleRate", async () => {
  const { src } = checkout("busy-gate");
  let holdRead!: () => void;
  let readHeld = false;
  const asked: ProjectionFetch[] = [];
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    if (ask.op === "read" && ask.path === "src/main.ts" && !readHeld) {
      readHeld = true;
      await new Promise<void>((r) => (holdRead = r));
    }
    const a = await src.answer(ask);
    return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
  };
  const cacheDir = join(dir, "cache", "busy-gate");
  const tree = new ProjectedTree(src.projection(), fetcher, cacheDir);
  const rootKids = await tree.children(tree.root);
  const srcKids = await tree.children(rootKids.get("src")!);
  const mainFile = srcKids.get("main.ts")!;
  const before = asked.length;

  // ops() stays at 0 (below idleRate=30) to simulate a WAN-latency-bound `find` or `git status`.
  const h = startHydration(tree, quick(cacheDir, { ops: () => 0, quietMs: 70, pollMs: 10 }));

  // 1. Slow directory opens (`find .`) keep hydration paused with zero background fetches.
  const walkTimer = setInterval(() => tree.opened(tree.root), 25);
  await sleep(180);
  expect(h.stats().state).toBe("paused");
  expect(asked.slice(before).filter((a) => a.op === "bulk")).toEqual([]);
  clearInterval(walkTimer);

  // 2. An in-flight foreground read (`git status` waiting on WAN) also holds hydration paused.
  const reading = tree.read(mainFile, 0, 100);
  await sleep(180);
  expect(h.stats().state).toBe("paused");
  expect(asked.slice(before).filter((a) => a.op === "bulk")).toEqual([]);
  holdRead();
  await reading;

  // Once foreground work finishes and `quietMs` elapses, hydration resumes and completes cleanly.
  expect(await until(() => h.stats().state === "done")).toBe(true);
  expect(h.stats().files).toBeGreaterThan(0);
  h.stop();
  await h.done;
});
