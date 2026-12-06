import { afterAll, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ProjectionFetch } from "@cloud-ts/protocol/ext/folder";
import { type Fetcher, ProjectedTree, gitMap } from "../apps/machine/src/ext/projection.ts";
import { ProjectionError, ProjectionSource } from "../packages/client/src/projection.ts";
import { tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// `git status` asks about every tracked file by its name, many at once, and opens no directory on the way: with
// nothing to say where it goes next, each directory it reached was a question of its own to the person's computer
// (860 questions and 14 s before an agent's first word, in a checkout of 4,000 files beside other checkouts).
// The folder's own listing now brings every directory git tracks something in.

const dir = tempReal("cloud-ts-projection-tracked-");
afterAll(() => removeDir(dir));

const git = (cwd: string, ...args: string[]) => execFileSync("git", ["-C", cwd, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", ...args], { stdio: "pipe" });

/** A checkout whose tracked files are deep and few, beside much more that is not tracked (other checkouts, output). */
function checkout(name: string): { root: string; tracked: string[] } {
  const root = join(dir, name);
  const tracked: string[] = [];
  for (let a = 0; a < 6; a++)
    for (let b = 0; b < 5; b++) {
      const d = `pkg${a}/src/deep/er/mod${b}`;
      mkdirSync(join(root, d), { recursive: true });
      writeFileSync(join(root, d, "file.ts"), `export const v = ${a * 10 + b};\n`);
      tracked.push(d);
    }
  // What is not tracked is wide and shallow: nearest-first, it would fill an answer before the tracked depths.
  for (let i = 0; i < 400; i++) {
    mkdirSync(join(root, `a-other${i}`, "x"), { recursive: true });
    writeFileSync(join(root, `a-other${i}`, "x", "f"), "x");
  }
  git(root, "init", "-q");
  for (let a = 0; a < 6; a++) git(root, "add", `pkg${a}`);
  git(root, "commit", "-q", "-m", "one");
  return { root, tracked };
}

function treeOver(src: ProjectionSource, name: string) {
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
  return { tree: new ProjectedTree(src.projection(), fetcher, join(dir, "cache", name)), asked };
}

test("the folder's own listing brings every directory git tracks something in", async () => {
  const { root, tracked } = checkout("seed");
  const src = new ProjectionSource(root);
  // A small answer: without the tracked directories first, the 400 beside them take all of it.
  const first = await src.list("", 600);
  for (const d of tracked) expect(Object.keys(first.dirs)).toContain(d);
  expect(first.dirs[""]!.map((e) => e.n)).toContain("pkg0");
  expect(src.stats.tracked).toBeGreaterThanOrEqual(tracked.length);
  // Each is there once, with its entries.
  expect(first.dirs["pkg3/src/deep/er/mod2"]!.map((e) => e.n)).toEqual(["file.ts"]);
});

test("a machine that looks at every tracked file after the first listing asks nothing more", async () => {
  const { root, tracked } = checkout("stat");
  const src = new ProjectionSource(root);
  const { tree, asked } = treeOver(src, "stat");
  await tree.children(tree.root);
  const lists = () => asked.filter((a) => a.op === "list").length;
  const before = lists();
  // As git's stat of each tracked file goes: by name from the top, no directory opened.
  await Promise.all(
    tracked.map(async (d) => {
      let at = tree.root as Awaited<ReturnType<ProjectedTree["children"]>> extends Map<string, infer N> ? N : never;
      for (const part of d.split("/")) at = (await tree.children(at)).get(part)!;
      expect([...(await tree.children(at)).keys()]).toEqual(["file.ts"]);
    }),
  );
  expect(lists()).toBe(before);
});

test("a folder that is not a checkout is listed as before", async () => {
  const root = join(dir, "plain");
  mkdirSync(join(root, "a", "b"), { recursive: true });
  writeFileSync(join(root, "a", "b", "f"), "x");
  const src = new ProjectionSource(root);
  const first = await src.list("");
  expect(Object.keys(first.dirs).sort()).toEqual(["", "a", "a/b"]);
  expect(src.stats.tracked).toBe(0);
});

// The first question about what changed said "anything may have": the machine then read again, one question
// each, every directory it had just been sent. A machine that began with nothing while the watch was on is
// told only what changed since.
test("a machine that just began is not told to read again everything it was sent", async () => {
  const { root, tracked } = checkout("fresh");
  const src = new ProjectionSource(root);
  src.watchFolder();
  try {
    const { tree, asked } = treeOver(src, "fresh");
    await tree.children(tree.root);
    await tree.askNow();
    const lists = () => asked.filter((a) => a.op === "list").length;
    const before = lists();
    for (const d of tracked) {
      let at = tree.root as Awaited<ReturnType<ProjectedTree["children"]>> extends Map<string, infer N> ? N : never;
      for (const part of d.split("/")) at = (await tree.children(at)).get(part)!;
      await tree.children(at);
    }
    expect(lists()).toBe(before);
    expect(tree.stats.relists).toBe(0);

    // What does change after that is still said, by its directory.
    const first = src.changes("");
    expect(first.all).toBeUndefined();
    writeFileSync(join(root, "pkg1/src/deep/er/mod1", "new.ts"), "export {};\n");
    let said: string[] = [];
    for (let i = 0; i < 100 && !said.length; i++) {
      await Bun.sleep(50);
      const c = src.changes(first.at);
      expect(c.all).toBeUndefined();
      said = c.dirs ?? [];
    }
    expect(said).toContain("pkg1/src/deep/er/mod1");
  } finally {
    src.stopWatching();
  }
});

test("the poll that comes before the folder's listing does not make the next one say everything changed", async () => {
  const { root } = checkout("poll-first");
  const src = new ProjectionSource(root);
  try {
    // Nothing held yet: "anything" is right, and costs nothing.
    const a = src.changes("");
    expect(a.all).toBe(true);
    await src.list("");
    expect(src.changes(a.at).all).toBeUndefined();
  } finally {
    src.stopWatching();
  }
});

test("without the watch, a machine that begins is still told anything may have changed", async () => {
  const { root } = checkout("no-watch");
  const src = new ProjectionSource(root);
  try {
    await src.list("");
    expect(src.changes("").all).toBe(true);
  } finally {
    src.stopWatching();
  }
});

// git looks things up in a pack's index and the commit graph a page here and a page there: forty questions one
// after another (8 s) for the first `git status` and `git log` of a big repository. Such a file comes whole.
test("which files are git's maps", () => {
  expect(gitMap(".git/objects/pack/pack-1f.idx")).toBe(true);
  expect(gitMap(".git/objects/pack/multi-pack-index")).toBe(true);
  expect(gitMap(".git/objects/info/commit-graph")).toBe(true);
  expect(gitMap(".git/objects/info/commit-graphs/graph-ab.graph")).toBe(true);
  expect(gitMap(".git/modules/sub/objects/pack/pack-1f.idx")).toBe(true);
  expect(gitMap("vendor/x/.git/objects/pack/pack-1f.idx")).toBe(true);
  expect(gitMap(".git/objects/pack/pack-1f.pack")).toBe(false);
  expect(gitMap(".git/objects/pack/pack-1f.rev")).toBe(false);
  expect(gitMap("src/objects/pack/pack-1f.idx")).toBe(false);
  expect(gitMap(".git/index")).toBe(false);
});

test("a pack's index is brought whole at its first read, a pack is not", async () => {
  const root = join(dir, "maps");
  mkdirSync(join(root, ".git", "objects", "pack"), { recursive: true });
  const bytes = new Uint8Array(3 * 1024 * 1024 + 123);
  for (let i = 0; i < bytes.length; i++) bytes[i] = (i * 31) & 0xff;
  writeFileSync(join(root, ".git", "objects", "pack", "pack-1f.idx"), bytes);
  writeFileSync(join(root, ".git", "objects", "pack", "pack-1f.pack"), bytes);
  const src = new ProjectionSource(root);
  const { tree, asked } = treeOver(src, "maps");
  const at = async (path: string) => {
    let n = tree.root as Awaited<ReturnType<ProjectedTree["children"]>> extends Map<string, infer N> ? N : never;
    for (const part of path.split("/")) n = (await tree.children(n)).get(part)!;
    return n;
  };
  const reads = (name: string) => asked.filter((a) => a.op === "read" && a.path.endsWith(name));
  const covered = (name: string) => reads(name).reduce((n, a) => n + (a.op === "read" ? a.len : 0), 0);

  const idx = await at(".git/objects/pack/pack-1f.idx");
  const page = await tree.read(idx, 1_500_000, 4096);
  expect([...page]).toEqual([...bytes.subarray(1_500_000, 1_504_096)]);
  // All of it was asked for, in a few questions.
  expect(covered("pack-1f.idx")).toBeGreaterThanOrEqual(bytes.length);
  const questions = reads("pack-1f.idx").length;
  expect(questions).toBeLessThanOrEqual(4);
  // Pages anywhere else in it ask nothing more.
  for (const off of [0, 300_000, 2_900_000, bytes.length - 100]) {
    const got = await tree.read(idx, off, 100);
    expect([...got]).toEqual([...bytes.subarray(off, off + 100)]);
  }
  expect(reads("pack-1f.idx").length).toBe(questions);
  expect(tree.stats.whole).toBe(1);

  // A pack is read where it is asked for: nothing of it comes that no read wanted.
  const pack = await at(".git/objects/pack/pack-1f.pack");
  await tree.read(pack, 1_500_000, 4096);
  expect(covered("pack-1f.pack")).toBeLessThan(1024 * 1024);
});
