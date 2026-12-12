import { expect, test } from "bun:test";
import { chmodSync, mkdirSync, readdirSync, readFileSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { ProjectedEntry } from "@cloud-ts/protocol/ext/folder";
import { machineGitConfig, ProjectionError, ProjectionSource } from "../packages/client/src/projection.ts";
import { git, tmp } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A linked worktree (`git worktree add`), projected. Its `.git` is a file that names a directory
// of the person's computer; the machine is shown a `.git` directory put together from the
// worktree's own git directory and the repository's, so git works there. What the machine sees
// is written out here as the machine would hold it (every listing asked, every file read), and
// git runs in that copy: the person's repository is never written.

/** Everything `src` serves, written under `to`: what a machine that read all of it holds. */
async function materialize(src: ProjectionSource, to: string) {
  const walk = async (rel: string) => {
    const listing = await src.list(rel, 1_000_000, [""]);
    const entries = listing.dirs[rel] as ProjectedEntry[];
    for (const e of entries) {
      const p = rel ? `${rel}/${e.n}` : e.n;
      const at = join(to, p);
      if (e.t === "d") {
        mkdirSync(at, { recursive: true });
        await walk(p);
      } else if (e.t === "l") symlinkSync(e.l!, at);
      else {
        mkdirSync(dirname(at), { recursive: true });
        const chunks: Uint8Array[] = [];
        for (let off = 0; off < e.s; ) {
          const b = src.read(p, off, e.s - off);
          if (!b.length) break;
          chunks.push(b);
          off += b.length;
        }
        writeFileSync(at, Buffer.concat(chunks));
        chmodSync(at, e.m);
      }
    }
    return entries;
  };
  return walk("");
}

/** Every file below `dir` with its size and time: a repository nothing wrote to has the same after as before. */
function fingerprint(dir: string): string {
  // Not `stat -f`: on Linux that is the filesystem's free space, not the file's size and time.
  return readdirSync(dir, { recursive: true, withFileTypes: true })
    .filter((e) => e.isFile())
    .map((e) => {
      const full = join(e.parentPath, e.name);
      const st = statSync(full);
      return `${full} ${st.size} ${st.mtimeMs}`;
    })
    .sort()
    .join("\n");
}

test("a linked worktree: the machine sees a whole `.git`, git works in it, and the repository here is not written", async () => {
  const dir = tmp("cloud-ts-projection-wt-");
  try {
    const repo = join(dir, "repo");
    mkdirSync(repo);
    git(repo, "init", "-q", "-b", "main");
    writeFileSync(join(repo, "a.txt"), "one\n");
    git(repo, "add", "a.txt");
    git(repo, "commit", "-qm", "first");
    // Another worktree beside the projected one: nothing of it goes to the machine.
    git(repo, "worktree", "add", "-q", "-b", "other", join(dir, "other"));
    const wt = join(dir, "wt");
    git(repo, "worktree", "add", "-q", "-b", "feature", wt);
    writeFileSync(join(wt, "b.txt"), "two\n");
    git(wt, "add", "b.txt");
    git(wt, "commit", "-qm", "second");
    writeFileSync(join(wt, "a.txt"), "one, changed\n");
    writeFileSync(join(wt, "new.txt"), "untracked\n");
    expect(readFileSync(join(wt, ".git"), "utf8")).toStartWith(`gitdir: ${repo}/.git/worktrees/wt`);
    const before = fingerprint(join(repo, ".git"));

    const src = new ProjectionSource(wt);
    const machine = join(dir, "machine");
    mkdirSync(machine);
    const top = await materialize(src, machine);
    // `.git` is a directory to the machine, with the worktree's own HEAD and index and the repository's objects and refs.
    expect(top.find((e) => e.n === ".git")?.t).toBe("d");
    const dot = (await src.list(".git", 1_000_000, [""])).dirs[".git"]!.map((e) => e.n);
    expect(dot).toEqual(expect.arrayContaining(["HEAD", "index", "objects", "refs", "config"]));
    // What only says where this computer keeps things is left out, and so are the other worktrees.
    for (const n of ["commondir", "gitdir", "worktrees"]) {
      expect(dot).not.toContain(n);
      expect(() => src.read(`.git/${n}`, 0, 100)).toThrow(ProjectionError);
    }
    await expect(src.list(".git/worktrees")).rejects.toThrow(ProjectionError);
    expect(() => src.read(".git/worktrees/other/HEAD", 0, 100)).toThrow(ProjectionError);
    expect(() => src.read(".git/../../other/a.txt", 0, 100)).toThrow(ProjectionError);
    expect(new TextDecoder().decode(src.read(".git/HEAD", 0, 100))).toBe("ref: refs/heads/feature\n");

    // On the machine: the branch, its history, what changed, and a commit of its own.
    expect(git(machine, "rev-parse", "--abbrev-ref", "HEAD")).toBe("feature");
    expect(git(machine, "log", "--format=%s")).toBe("second\nfirst");
    expect(git(machine, "status", "--porcelain")).toBe("M a.txt\n?? new.txt");
    expect(git(machine, "diff", "--stat")).toContain("a.txt");
    git(machine, "add", "-A");
    git(machine, "commit", "-qm", "third, on the machine");
    expect(git(machine, "log", "--format=%s")).toBe("third, on the machine\nsecond\nfirst");
    expect(git(machine, "status", "--porcelain")).toBe("");
    expect(git(machine, "branch", "--list", "--format=%(refname:short)").split("\n").sort()).toEqual(["feature", "main", "other"]);

    // Here: nothing was written, and the worktree is where it was.
    expect(fingerprint(join(repo, ".git"))).toBe(before);
    expect(git(wt, "log", "--format=%s")).toBe("second\nfirst");
    expect(git(wt, "status", "--porcelain")).toBe("M a.txt\n?? new.txt");
  } finally {
    removeDir(dir);
  }
});

test("a folder of worktrees (where agents start, each making its own): every worktree in it is a working repository on the machine", async () => {
  const dir = tmp("cloud-ts-projection-wt-");
  try {
    // The remote the person pushes to, and a repository outside the folder whose worktrees are inside it.
    const remote = join(dir, "remote.git");
    git(dir, "init", "-q", "--bare", "-b", "main", remote);
    const outside = join(dir, "outside");
    mkdirSync(outside);
    git(outside, "init", "-q", "-b", "main");
    writeFileSync(join(outside, "a.txt"), "one\n");
    git(outside, "add", "a.txt");
    git(outside, "commit", "-qm", "first");
    git(outside, "remote", "add", "origin", remote);
    git(outside, "push", "-q", "origin", "main");
    // A remote helper only this computer has (a git gate): the machine has no `git-remote-<vcs>`, and pushes without it.
    git(outside, "config", "remote.origin.vcs", "nowhere-gate-76180");
    // The folder: a clone of its own, a worktree of that clone, and a worktree of the repository outside.
    const hq = join(dir, "hq");
    mkdirSync(hq);
    git(dir, "clone", "-q", remote, join(hq, "clone"));
    git(join(hq, "clone"), "worktree", "add", "-q", "-b", "inner", join(hq, "wt-inner"));
    git(outside, "worktree", "add", "-q", "-b", "feature", join(hq, "wt-outer"));
    expect(readFileSync(join(hq, "wt-inner", ".git"), "utf8")).toStartWith(`gitdir: ${hq}/clone/.git/worktrees/wt-inner`);
    expect(readFileSync(join(hq, "wt-outer", ".git"), "utf8")).toStartWith(`gitdir: ${outside}/.git/worktrees/wt-outer`);
    const before = [fingerprint(join(outside, ".git")), fingerprint(join(hq, "clone", ".git"))];

    const src = new ProjectionSource(hq);
    // The folder itself is no repository: its `.git` is nobody's.
    expect((await src.list("", 1_000_000, [""])).dirs[""]!.some((e) => e.n === ".git")).toBe(false);
    const machine = join(dir, "machine");
    mkdirSync(machine);
    await materialize(src, machine);
    for (const wt of ["wt-inner", "wt-outer"]) {
      expect((await src.list(wt, 1_000_000, [""])).dirs[wt]!.find((e) => e.n === ".git")?.t).toBe("d");
      const dot = (await src.list(`${wt}/.git`, 1_000_000, [""])).dirs[`${wt}/.git`]!.map((e) => e.n);
      expect(dot).toEqual(expect.arrayContaining(["HEAD", "index", "objects", "refs", "config"]));
      for (const n of ["commondir", "gitdir", "worktrees"]) expect(dot).not.toContain(n);
      expect(() => src.read(`${wt}/.git/commondir`, 0, 100)).toThrow(ProjectionError);
    }
    expect(new TextDecoder().decode(src.read("wt-outer/.git/HEAD", 0, 100))).toBe("ref: refs/heads/feature\n");

    // The repository's config as the machine sees it: no helper of this computer's, the rest as it is.
    const shownConfig = readFileSync(join(machine, "wt-outer", ".git", "config"), "utf8");
    expect(shownConfig).not.toContain("nowhere-gate-76180");
    expect(shownConfig).toContain(`url = ${remote}`);
    expect(readFileSync(join(outside, ".git", "config"), "utf8")).toContain("vcs = nowhere-gate-76180");
    // On the machine: each worktree is on its branch, and an agent branches, commits and pushes from it.
    expect(git(join(machine, "wt-inner"), "rev-parse", "--abbrev-ref", "HEAD")).toBe("inner");
    const work = join(machine, "wt-outer");
    expect(git(work, "rev-parse", "--abbrev-ref", "HEAD")).toBe("feature");
    expect(git(work, "status", "--porcelain")).toBe("");
    git(work, "switch", "-q", "-c", "fix-on-the-machine");
    writeFileSync(join(work, "fix.txt"), "fixed\n");
    git(work, "add", "fix.txt");
    git(work, "commit", "-qm", "fix, on the machine");
    git(work, "push", "-q", "origin", "HEAD:refs/heads/fix-on-the-machine");
    expect(git(remote, "log", "--format=%s", "fix-on-the-machine")).toBe("fix, on the machine\nfirst");

    // Here: neither repository was written.
    expect([fingerprint(join(outside, ".git")), fingerprint(join(hq, "clone", ".git"))]).toEqual(before);
    expect(git(join(hq, "wt-outer"), "status", "--porcelain")).toBe("");
  } finally {
    removeDir(dir);
  }
});

test("a repository's own folder and a folder with no repository are served as they are", async () => {
  const dir = tmp("cloud-ts-projection-wt-");
  try {
    const repo = join(dir, "repo");
    mkdirSync(repo);
    git(repo, "init", "-q", "-b", "main");
    writeFileSync(join(repo, "a.txt"), "one\n");
    git(repo, "add", "a.txt");
    git(repo, "commit", "-qm", "first");
    const src = new ProjectionSource(repo);
    expect((await src.list("", 10)).dirs[""]!.find((e) => e.n === ".git")?.t).toBe("d");
    expect(new TextDecoder().decode(src.read(".git/HEAD", 0, 100))).toBe("ref: refs/heads/main\n");
    // A `.git` file that names nothing git keeps here stays the file it is.
    const plain = join(dir, "plain");
    mkdirSync(plain);
    writeFileSync(join(plain, ".git"), "gitdir: /nowhere/at/all\n");
    const p = new ProjectionSource(plain);
    expect((await p.list("", 10)).dirs[""]!.find((e) => e.n === ".git")?.t).toBe("f");
    expect(new TextDecoder().decode(p.read(".git", 0, 100))).toBe("gitdir: /nowhere/at/all\n");
  } finally {
    removeDir(dir);
  }
});

test("a directory named like a credential is served when git tracks files in it, and left here when it does not", async () => {
  const dir = tmp("cloud-ts-projection-wt-");
  try {
    const repo = join(dir, "repo");
    mkdirSync(join(repo, "Sources", "Credentials"), { recursive: true });
    mkdirSync(join(repo, "local", "credentials"), { recursive: true });
    git(repo, "init", "-q", "-b", "main");
    writeFileSync(join(repo, "Sources", "Credentials", "Refresher.swift"), "struct Refresher {}\n");
    writeFileSync(join(repo, "Sources", "Credentials", "id_rsa"), "an untracked key\n");
    writeFileSync(join(repo, "local", "credentials", "token"), "secret\n");
    writeFileSync(join(repo, ".gitignore"), "local/\nid_rsa\n");
    git(repo, "add", ".gitignore", "Sources/Credentials/Refresher.swift");
    git(repo, "commit", "-qm", "first");
    const src = new ProjectionSource(repo);
    // Before its directory is listed, nothing below such a name is read.
    expect(() => src.read("Sources/Credentials/Refresher.swift", 0, 100)).toThrow(ProjectionError);
    const machine = join(dir, "machine");
    mkdirSync(machine);
    await materialize(src, machine);
    expect(readFileSync(join(machine, "Sources", "Credentials", "Refresher.swift"), "utf8")).toBe("struct Refresher {}\n");
    expect(git(machine, "status", "--porcelain")).toBe("");
    // What git does not track stays here: the key beside the tracked file, and the untracked directory whole.
    expect((await src.list("Sources/Credentials", 100, [""])).dirs["Sources/Credentials"]!.map((e) => e.n)).toEqual(["Refresher.swift"]);
    expect((await src.list("local", 100, [""])).dirs.local!.map((e) => e.n)).toEqual([]);
    expect(() => src.read("local/credentials/token", 0, 100)).toThrow(ProjectionError);
    expect(() => src.read("Sources/Credentials/id_rsa", 0, 100)).toThrow(ProjectionError);
  } finally {
    removeDir(dir);
  }
});

test("a repository's config reaches the machine without a remote helper of this computer's", () => {
  const text = '[core]\n\tbare = false\n[remote "origin"]\n\turl = https://github.com/o/r.git\n\tvcs = ghgate\n[branch "vcs"]\n\tvcs = kept\n';
  expect(machineGitConfig(text)).toBe('[core]\n\tbare = false\n[remote "origin"]\n\turl = https://github.com/o/r.git\n[branch "vcs"]\n\tvcs = kept\n');
  expect(machineGitConfig('[remote "origin"]\n\turl = x\n')).toBeNull();
});

test("what git is still writing in a repository's objects never reaches the machine", async () => {
  const dir = tmp("cloud-ts-projection-wt-");
  try {
    const repo = join(dir, "repo");
    mkdirSync(repo);
    git(repo, "init", "-q", "-b", "main");
    writeFileSync(join(repo, "a.txt"), "one\n");
    git(repo, "add", "a.txt");
    git(repo, "commit", "-qm", "first");
    git(repo, "gc", "-q");
    const pack = join(repo, ".git", "objects", "pack");
    // A repack in progress here: its pack and index under temporary names.
    for (const n of [".tmp-16210-pack-774b.pack", ".tmp-16210-pack-774b.idx", "tmp_pack_Ab12"]) writeFileSync(join(pack, n), "partial");
    writeFileSync(join(repo, ".git", "objects", "tmp_obj_x1"), "partial");
    const src = new ProjectionSource(repo);
    await src.list("", 1_000_000, [""]);
    const listed = (await src.list(".git/objects/pack", 1_000_000, [""])).dirs[".git/objects/pack"]!.map((e) => e.n);
    expect(listed.some((n) => n.endsWith(".pack"))).toBe(true);
    expect(listed.filter((n) => n.startsWith(".tmp-") || n.startsWith("tmp_"))).toEqual([]);
    expect((await src.list(".git/objects", 1_000_000, [""])).dirs[".git/objects"]!.map((e) => e.n)).not.toContain("tmp_obj_x1");
    expect(() => src.read(".git/objects/pack/.tmp-16210-pack-774b.pack", 0, 10)).toThrow(ProjectionError);
    // A file named so outside a repository's objects is the folder's own.
    writeFileSync(join(repo, ".tmp-notes"), "mine\n");
    expect(new TextDecoder().decode(src.read(".tmp-notes", 0, 10))).toBe("mine\n");
  } finally {
    removeDir(dir);
  }
});
