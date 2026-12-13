import { afterAll, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { PROJECTED_GIT_CONFIG } from "../apps/machine/src/ext/projection.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A projected directory's modified time does not move when the person's computer adds a file to it. Git's
// untracked cache takes an unmoved time as "nothing was added here", so `git status` on the machine left out a
// file that `ls` showed (seen twice on 2026-12-06; the machine image turns the cache on). The machine turns it off.

const dir = tempDir("projection-git-config");
afterAll(() => removeDir(dir));

const git = (args: string[], config: readonly (readonly [string, string])[] = []) =>
  execFileSync("git", [...config.flatMap(([k, v]) => ["-c", `${k}=${v}`]), ...args], {
    cwd: dir,
    encoding: "utf8",
    env: { ...process.env, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" },
  });

test("a file added under a directory whose time did not move is in `git status` with the machine's settings", () => {
  git(["init", "-q", "."]);
  git(["config", "user.email", "t@example.com"]);
  git(["config", "user.name", "t"]);
  mkdirSync(join(dir, "src"));
  writeFileSync(join(dir, "src", "a.txt"), "a\n");
  git(["add", "."]);
  git(["commit", "-q", "-m", "one"]);
  // The image's setting: the cache on, and filled by a first status.
  // (Whether this hides the file depends on the file system: git also compares a directory's size, which moves
  // on some and not on the machine's projected mount. So this proves the settings show the file, here and there.)
  const image = [
    ["core.untrackedCache", "true"],
    ["core.checkStat", "minimal"],
    ["core.trustctime", "false"],
  ] as const;
  git(["update-index", "--untracked-cache"], image);
  git(["status", "--short"], image);
  git(["status", "--short"], image);
  // The person's computer adds a file; the directory's time here stays what it was.
  const before = statSync(join(dir, "src"));
  writeFileSync(join(dir, "src", "new.txt"), "new\n");
  utimesSync(join(dir, "src"), before.atime, before.mtime);
  const rootBefore = statSync(dir);
  utimesSync(dir, rootBefore.atime, rootBefore.mtime);

  expect(git(["status", "--short"], PROJECTED_GIT_CONFIG)).toContain("src/new.txt");
  expect(Object.fromEntries(PROJECTED_GIT_CONFIG)["core.untrackedCache"]).toBe("false");
});
