import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FOLDER_NS, type FolderProjection, type MachineFolderProjectRequest, folderHome, folderHomeParts } from "@cloud-ts/protocol/ext/folder";
import { chatFolderPath } from "../apps/machine/src/ext/home-path.ts";
import { ProjectionSource } from "../packages/client/src/projection.ts";
import { foldersFeature } from "../server/control/src/features/folders.ts";
import { BunSql } from "../server/control/src/sql.ts";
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

test("POST /v1/folders/:id keeps a valid projection home path and drops an invalid one", async () => {
  const dir = tmp("cloud-ts-folder-route-home-");
  const sql = new BunSql(join(dir, "db.sqlite"));
  const sent: MachineFolderProjectRequest[] = [];
  const appended: unknown[] = [];
  const f = foldersFeature();
  const ctx = {
    sql,
    control: {
      append: (_tid: string, ev: unknown) => appended.push(ev),
      updateThread: () => {},
      machineToken: () => "tok",
    },
    requestMachine: async (_mid: string, ns: string, type: string, body: unknown) => {
      if (ns === FOLDER_NS && type === "project") sent.push(body as MachineFolderProjectRequest);
      return { cwd: "/home/cmux/manaflow/site", ms: 1, transport: "nfs4" };
    },
  };
  f.init!(ctx as never);
  const put = f.routes!(ctx as never)["POST /v1/folders/:id"]!;
  const callPut = async (id: string, projection: FolderProjection) => {
    const req = Object.assign(
      new Request(`http://localhost/v1/folders/${id}`, { method: "POST", body: JSON.stringify({ projection }) }),
      { params: { id } },
    );
    const res = await (put as (req: Request, rc: unknown) => Promise<Response>)(req, { principal: { userId: "u_1" }, url: new URL(req.url) });
    expect(res.status).toBe(200);
  };
  const runBefore = async (id: string, name: string) => {
    await f.beforeSessionStart!(
      {
        thread: { id: `th_${id}`, sessionId: `s_${id}`, createdBy: "u_1" } as never,
        machine: { id: "m_1" } as never,
        req: { folder: { id, name, projected: true } } as never,
      },
      ctx as never,
    );
  };
  try {
    await callPut("fd_good1234", { v: 1, name: "site", home: "manaflow/site", root: { n: "", t: "d", m: 0o755, s: 0, mt: 1 }, fold: true });
    await runBefore("fd_good1234", "site");
    expect(sent.at(-1)?.projection.home).toBe("manaflow/site");
    expect(sent.at(-1)?.projection.fold).toBe(true);

    await callPut("fd_bad12345", { v: 1, name: "etc", home: "../etc", root: { n: "", t: "d", m: 0o755, s: 0, mt: 1 } });
    await runBefore("fd_bad12345", "etc");
    expect(sent.at(-1)?.projection.home).toBeUndefined();

    await callPut("fd_dot12345", { v: 1, name: "ssh", home: ".ssh/keys", root: { n: "", t: "d", m: 0o755, s: 0, mt: 1 } });
    await runBefore("fd_dot12345", "ssh");
    expect(sent.at(-1)?.projection.home).toBeUndefined();
  } finally {
    sql.db.close();
    removeDir(dir);
  }
});
