import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { folderHome, folderHomeParts } from "@cloud-ts/protocol/ext/folder";
import { chatFolderPath } from "../apps/machine/src/ext/home-path.ts";
import { ProjectionSource } from "../packages/client/src/projection.ts";
import { tmp } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// A Cloud chat's folder is made on the machine at the path it has from home on the person's computer:
// `~/manaflow/cmuxterm-hq` on the Mac is `~/manaflow/cmuxterm-hq` on the machine, not `~/chats/folders/<session>/<name>`.

test("the person's computer says where the folder is from home, and only a path a machine may make", () => {
  expect(folderHome("/Users/me/manaflow/cmuxterm-hq", "/Users/me")).toBe("manaflow/cmuxterm-hq");
  expect(folderHome("/Users/me/manaflow/cmuxterm-hq/", "/Users/me/")).toBe("manaflow/cmuxterm-hq");
  // Home itself, a folder outside it, and one beside it with the same start: nothing.
  expect(folderHome("/Users/me", "/Users/me")).toBeUndefined();
  expect(folderHome("/Volumes/disk/site", "/Users/me")).toBeUndefined();
  expect(folderHome("/Users/meg/site", "/Users/me")).toBeUndefined();
  // The machine's own places are never taken: hidden directories at the top, and `chats`.
  expect(folderHome("/Users/me/.ssh/x", "/Users/me")).toBeUndefined();
  expect(folderHome("/Users/me/chats/x", "/Users/me")).toBeUndefined();
  for (const bad of ["", "/abs", "a/../b", "a//b", "./a", 7, null]) expect(folderHomeParts(bad)).toBeNull();
  expect(folderHomeParts("manaflow/cmuxterm-hq")).toEqual(["manaflow", "cmuxterm-hq"]);
});

test("a projected folder says its path from home", () => {
  const home = tmp("cloud-ts-home-path-");
  try {
    const site = join(home, "manaflow", "site");
    mkdirSync(site, { recursive: true });
    const p = new ProjectionSource(site).projection(home);
    expect(p.home).toBe("manaflow/site");
    expect(p.name).toBe("site");
    // A folder outside home says nothing: the machine makes the chat's own folder.
    expect(new ProjectionSource(site).projection(join(home, "elsewhere")).home).toBeUndefined();
  } finally {
    removeDir(home);
  }
});

test("the machine makes the chat's folder at its path from home when that path is free, and the chat's own folder when not", () => {
  const home = tmp("cloud-ts-home-path-");
  try {
    const chatsDir = join(home, "chats");
    const at = (sessionId: string, from: unknown, name = "cmuxterm-hq") => chatFolderPath({ home, chatsDir, sessionId, name, from });
    const real = join(home, "manaflow", "cmuxterm-hq");
    // Free: taken, with the directories above it made.
    expect(at("s_1", "manaflow/cmuxterm-hq")).toBe(real);
    // The same chat again (its folder restored or shown again): the same path, even with its files there now.
    mkdirSync(real, { recursive: true });
    writeFileSync(join(real, "README.md"), "hi\n");
    expect(at("s_1", "manaflow/cmuxterm-hq")).toBe(real);
    // Another chat of the same folder: that path is the first one's, so its own folder.
    expect(at("s_2", "manaflow/cmuxterm-hq")).toBe(join(chatsDir, "folders", "s_2", "cmuxterm-hq"));
    // Something the machine already has there (a clone of its own): never replaced.
    mkdirSync(join(home, "code", "site"), { recursive: true });
    writeFileSync(join(home, "code", "site", "x"), "mine\n");
    expect(at("s_3", "code/site", "site")).toBe(join(chatsDir, "folders", "s_3", "site"));
    // An empty directory is free.
    mkdirSync(join(home, "code", "empty"), { recursive: true });
    expect(at("s_4", "code/empty", "empty")).toBe(join(home, "code", "empty"));
    // No path from home (a folder outside it, an older computer), or one a machine may not make: the chat's own folder.
    expect(at("s_5", undefined, "site")).toBe(join(chatsDir, "folders", "s_5", "site"));
    expect(at("s_6", "../etc", "etc")).toBe(join(chatsDir, "folders", "s_6", "etc"));
    expect(at("s_7", ".ssh", "ssh")).toBe(join(chatsDir, "folders", "s_7", "ssh"));
  } finally {
    removeDir(home);
  }
});
