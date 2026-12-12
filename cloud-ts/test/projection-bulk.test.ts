import { afterAll, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ProjectionBulk, ProjectionFetch } from "@cloud-ts/protocol/ext/folder";
import { type Fetcher, ProjectedTree, eagerFile } from "../apps/machine/src/ext/projection.ts";
import { ProjectionError, ProjectionSource } from "../packages/client/src/projection.ts";
import { tmp as tempReal } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// What git and an agent read the first time they look at a projected folder comes in a few questions, not one
// per file: a repository's loose refs and a tree's instruction files were each a round trip to the person's
// computer, and a chat on a repository with thousands of branches waited most of a minute for its first answer.

const dir = tempReal("cloud-ts-projection-bulk-");
afterAll(() => removeDir(dir));

/** A folder shaped like a checkout an agent starts in: loose refs, skills, instructions, sources, a credential. */
function checkout(name: string, refs = 300): string {
  const f = join(dir, name);
  for (const d of [".git/refs/heads", ".git/refs/remotes/origin/feat", ".git/objects/pack", ".git/logs", "skills/one", "skills/two", ".claude/commands", "src", "node_modules/pkg"]) mkdirSync(join(f, d), { recursive: true });
  writeFileSync(join(f, ".git", "HEAD"), "ref: refs/heads/main\n");
  writeFileSync(join(f, ".git", "config"), "[core]\n");
  writeFileSync(join(f, ".git", "logs", "HEAD"), "log\n");
  writeFileSync(join(f, ".git", "objects", "pack", "pack-1.idx"), "idx\n");
  writeFileSync(join(f, ".git", "refs", "heads", "main"), `${"a".repeat(40)}\n`);
  for (let i = 0; i < refs; i++) writeFileSync(join(f, ".git", "refs", "remotes", "origin", i % 3 ? `b${i}` : `feat/b${i}`), `${String(i).padStart(40, "0")}\n`);
  writeFileSync(join(f, "CLAUDE.md"), "# rules\n");
  writeFileSync(join(f, ".gitignore"), "node_modules\n");
  writeFileSync(join(f, "skills", "one", "SKILL.md"), "one\n");
  writeFileSync(join(f, "skills", "two", "SKILL.md"), "two\n");
  writeFileSync(join(f, ".claude", "settings.json"), "{}\n");
  writeFileSync(join(f, ".claude", "commands", "go.md"), "go\n");
  writeFileSync(join(f, ".claude", ".env"), "TOKEN=1\n");
  writeFileSync(join(f, "src", "main.ts"), "export {};\n");
  writeFileSync(join(f, "node_modules", "pkg", "CLAUDE.md"), "not this one\n");
  return f;
}

function treeOver(src: ProjectionSource, name: string, o: { bulk?: boolean } = {}) {
  const asked: ProjectionFetch[] = [];
  const fetcher: Fetcher = async (ask) => {
    asked.push(ask);
    // An older computer: it knows `list` and `read`, and answers anything else EIO.
    if (ask.op === "bulk" && o.bulk === false) return Response.json({ code: "EIO" }, { status: 502 });
    try {
      const a = await src.answer(ask);
      return "json" in a ? Response.json(a.json) : new Response(a.bytes as unknown as BodyInit);
    } catch (e) {
      return Response.json({ code: e instanceof ProjectionError ? e.code : "EIO" }, { status: 404 });
    }
  };
  return { tree: new ProjectedTree(src.projection(), fetcher, join(dir, "cache", name)), asked };
}

const text = async (tree: ProjectedTree, path: string) => {
  let at = tree.root as Awaited<ReturnType<ProjectedTree["children"]>> extends Map<string, infer N> ? N : never;
  for (const part of path.split("/")) at = (await tree.children(at)).get(part)!;
  return new TextDecoder().decode(await tree.read(at, 0, 1 << 20));
};

test("which files are fetched before they are read", () => {
  expect(eagerFile([".git"], "HEAD", 21)).toBe(true);
  expect(eagerFile([".git", "refs", "remotes", "origin"], "main", 41)).toBe(true);
  expect(eagerFile(["sub", ".git", "worktrees", "w"], "HEAD", 41)).toBe(true);
  expect(eagerFile([".git", "objects", "pack"], "pack-1.idx", 1000)).toBe(false);
  expect(eagerFile([".git", "logs"], "HEAD", 100)).toBe(false);
  expect(eagerFile([".git"], "packed-refs", 5_000_000)).toBe(false);
  expect(eagerFile([], "CLAUDE.md", 100)).toBe(true);
  expect(eagerFile(["vendor", "lib"], ".git", 34)).toBe(true);
  expect(eagerFile(["skills", "x"], "SKILL.md", 100)).toBe(true);
  expect(eagerFile([".claude", "commands"], "go.md", 100)).toBe(true);
  expect(eagerFile(["src"], "main.ts", 100)).toBe(false);
  expect(eagerFile(["node_modules", "pkg"], "CLAUDE.md", 100)).toBe(false);
  expect(eagerFile([], "CLAUDE.md", 0)).toBe(false);
});

test("a repository's loose refs and a tree's instruction files come in a few questions, before anything reads them", async () => {
  const src = new ProjectionSource(checkout("eager"));
  const { tree, asked } = treeOver(src, "eager");
  const top = await tree.children(tree.root);
  // Git opens its directory: the listing brings what is below it, and the small files in it are asked for at once.
  await tree.children(top.get(".git")!);
  await tree.settled();
  const bulks = asked.filter((a) => a.op === "bulk");
  expect(bulks.length).toBeGreaterThan(0);
  expect(bulks.length).toBeLessThanOrEqual(4);
  const named = new Set(bulks.flatMap((b) => (b.op === "bulk" ? b.paths : [])));
  expect(named.has(".git/HEAD")).toBe(true);
  expect(named.has(".git/refs/remotes/origin/b1")).toBe(true);
  expect(named.has(".git/refs/remotes/origin/feat/b0")).toBe(true);
  expect(named.has("CLAUDE.md")).toBe(true);
  expect(named.has("skills/one/SKILL.md")).toBe(true);
  expect(named.has(".claude/commands/go.md")).toBe(true);
  // Not what is read by offset or never, not sources, not a dependency's files, and never a credential.
  for (const no of [".git/objects/pack/pack-1.idx", ".git/logs/HEAD", "src/main.ts", "node_modules/pkg/CLAUDE.md", ".claude/.env"]) expect(named.has(no)).toBe(false);

  // Git reads every ref, the agent its skills: nothing more is asked of the computer.
  const before = asked.length;
  for (let i = 0; i < 300; i++) expect(await text(tree, `.git/refs/remotes/origin/${i % 3 ? `b${i}` : `feat/b${i}`}`)).toBe(`${String(i).padStart(40, "0")}\n`);
  expect(await text(tree, ".git/HEAD")).toBe("ref: refs/heads/main\n");
  expect(await text(tree, "skills/two/SKILL.md")).toBe("two\n");
  expect(await text(tree, "CLAUDE.md")).toBe("# rules\n");
  expect(asked.length).toBe(before);
  expect(tree.stats.bulkFiles).toBeGreaterThanOrEqual(300);
});

test("a second read in a directory brings its other small files in one question", async () => {
  const f = join(dir, "sweep");
  mkdirSync(join(f, "docs"), { recursive: true });
  for (let i = 0; i < 40; i++) writeFileSync(join(f, "docs", `n${i}.md`), `note ${i}\n`);
  const { tree, asked } = treeOver(new ProjectionSource(f), "sweep");
  expect(await text(tree, "docs/n0.md")).toBe("note 0\n");
  expect(await text(tree, "docs/n1.md")).toBe("note 1\n");
  await tree.settled();
  for (let i = 2; i < 40; i++) expect(await text(tree, `docs/n${i}.md`)).toBe(`note ${i}\n`);
  expect(asked.filter((a) => a.op === "read").length).toBe(2);
  expect(asked.filter((a) => a.op === "bulk").length).toBe(1);
});

test("a computer that does not know the question is asked for each file, as before", async () => {
  const src = new ProjectionSource(checkout("old", 12));
  const { tree, asked } = treeOver(src, "old", { bulk: false });
  await tree.children((await tree.children(tree.root)).get(".git")!);
  await tree.settled();
  // Refused: after the second refusal it is never asked that way again.
  expect(asked.filter((a) => a.op === "bulk").length).toBeGreaterThanOrEqual(1);
  for (let i = 0; i < 12; i++) expect(await text(tree, `.git/refs/remotes/origin/${i % 3 ? `b${i}` : `feat/b${i}`}`)).toBe(`${String(i).padStart(40, "0")}\n`);
  expect(await text(tree, "CLAUDE.md")).toBe("# rules\n");
  await tree.settled();
  expect(asked.filter((a) => a.op === "bulk").length).toBeLessThanOrEqual(2);
  expect(asked.filter((a) => a.op === "read").length).toBeGreaterThanOrEqual(13);
});

test("the computer answers many files by the rules of one: nothing hidden, nothing outside, and no more than an answer holds", () => {
  const f = checkout("rules", 3);
  writeFileSync(join(dir, "outside.txt"), "not yours\n");
  writeFileSync(join(f, "big.bin"), Buffer.alloc(3_000_000, 1));
  writeFileSync(join(f, "big2.bin"), Buffer.alloc(300_000, 2));
  const src = new ProjectionSource(f);
  const get = (paths: string[]) => src.bulk(paths) as ProjectionBulk;
  const a = get(["CLAUDE.md", ".claude/.env", "../outside.txt", "src", "nope", ".git/HEAD"]);
  expect(Object.keys(a.files).sort()).toEqual([".git/HEAD", "CLAUDE.md"]);
  expect(Buffer.from(a.files["CLAUDE.md"]!, "base64").toString()).toBe("# rules\n");
  // A big file comes as its first piece only; the machine reads the rest by itself.
  expect(Buffer.from(get(["big.bin"]).files["big.bin"]!, "base64").length).toBe(256 * 1024);
  // Past what one answer holds the rest is left out, not cut short.
  const many = get(Array.from({ length: 20 }, () => "big2.bin").map((p, i) => (i ? p : "CLAUDE.md")));
  expect(Object.keys(many.files).sort()).toEqual(["CLAUDE.md", "big2.bin"]);
});
