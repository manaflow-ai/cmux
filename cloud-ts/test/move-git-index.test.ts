import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { snapshot } from "../packages/client/src/move-git.ts";
import { removeDir, tempDir } from "./tmp.ts";

test("an edit of the same length, in the tick its file was committed, is in the snapshot", async () => {
  const repo = tempDir("move-git-index");
  try {
    const git = (...a: string[]) => {
      const r = spawnSync("git", ["-c", "user.name=t", "-c", "user.email=t@example.com", ...a], { cwd: repo, encoding: "utf8" });
      expect(r.status).toBe(0);
      return r.stdout;
    };
    const file = join(repo, "a.txt");
    // One tick for the commit and the edit, set by hand: git then has only the file's time and length to go by.
    const tick = new Date("2026-01-01T00:00:00Z");
    git("init", "-q", "-b", "main");
    git("config", "core.trustctime", "false");
    writeFileSync(file, "one\n");
    utimesSync(file, tick, tick);
    git("add", ".");
    git("commit", "-qm", "one");
    writeFileSync(file, "two\n");
    utimesSync(file, tick, tick);
    utimesSync(join(repo, ".git/index"), tick, tick);
    const s = await snapshot(repo);
    expect(git("show", `${s.worktree}:a.txt`)).toBe("two\n");
  } finally {
    removeDir(repo);
  }
}, 30_000);
