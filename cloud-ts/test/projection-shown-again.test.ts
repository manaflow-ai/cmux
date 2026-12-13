import { afterAll, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { MachineFolderProjectRequest } from "@cloud-ts/protocol/ext/folder";
import { folder } from "../apps/machine/src/ext/folder.ts";
import { projectFolder, projectionRecords, showAgain, startProjectionRemounts } from "../apps/machine/src/ext/projection.ts";
import type { MachineApi } from "../apps/machine/src/ext/types.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A linked folder is a mount served by the machine's agent. When the agent starts anew (a hosted machine's wake
// installs and restarts it) the mount stays with nothing behind it: `ls` in the chat's folder waited 30 s and
// failed, the chat's harness was started there and never answered, and a prompt sent after a pause was shown and
// never replied to. The agent now writes down what it showed and shows it again when it starts.

const home = tempDir("projection-shown-again");
afterAll(() => removeDir(home));
const api = { home, chatsDir: join(home, "chats") } as MachineApi;

function record(id: string, sessionId: string, o: { chat?: boolean; raw?: string } = {}) {
  const b: MachineFolderProjectRequest = { sessionId, id, projection: { v: 1, name: "proj", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } } };
  mkdirSync(join(home, ".cloud-ts", "projection", id), { recursive: true });
  writeFileSync(join(home, ".cloud-ts", "projection", id, "request.json"), o.raw ?? JSON.stringify(b));
  if (o.chat !== false) mkdirSync(join(home, "chats", "folders", sessionId), { recursive: true });
  return b;
}

test("every folder the agent showed is shown again; one whose chat is gone, or whose record is unreadable, is left alone", async () => {
  expect(projectionRecords(home)).toEqual([]);
  const a = record("fd_aaaaaaaa0001", "s_a");
  const b = record("fd_bbbbbbbb0002", "s_b");
  record("fd_cccccccc0003", "s_gone", { chat: false });
  record("fd_dddddddd0004", "s_d", { raw: "{not json" });
  // A record that names another folder than the one it lies in is nobody's.
  record("fd_eeeeeeee0005", "s_e", { raw: JSON.stringify({ ...a, id: "fd_other" }) });
  expect(projectionRecords(home).map((r) => r.id).sort()).toEqual([a.id, b.id, "fd_cccccccc0003"].sort());

  const asked: string[] = [];
  const said: string[] = [];
  const shown = await showAgain(
    api,
    async (r) => {
      asked.push(r.id);
      if (r.id === a.id) throw new Error("mount failed");
    },
    (l) => said.push(l),
  );
  // One that fails says so and does not stop the others.
  expect(asked.sort()).toEqual([a.id, b.id].sort());
  expect(shown).toBe(1);
  expect(said).toEqual([`projection ${a.id}: not shown again: mount failed`]);
});

test("projection remounts run in parallel and only hold their owning session", async () => {
  const isolatedHome = tempDir("projection-remount-ready");
  const isolatedApi = { home: isolatedHome, chatsDir: join(isolatedHome, "chats") } as MachineApi;
  const a = (() => {
    const b: MachineFolderProjectRequest = { sessionId: "s_a", id: "fd_ready000001", projection: { v: 1, name: "a", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } } };
    mkdirSync(join(isolatedHome, ".cloud-ts", "projection", b.id), { recursive: true });
    writeFileSync(join(isolatedHome, ".cloud-ts", "projection", b.id, "request.json"), JSON.stringify(b));
    mkdirSync(join(isolatedHome, "chats", "folders", b.sessionId), { recursive: true });
    return b;
  })();
  const b = (() => {
    const req: MachineFolderProjectRequest = { sessionId: "s_b", id: "fd_ready000002", projection: { v: 1, name: "b", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } } };
    mkdirSync(join(isolatedHome, ".cloud-ts", "projection", req.id), { recursive: true });
    writeFileSync(join(isolatedHome, ".cloud-ts", "projection", req.id, "request.json"), JSON.stringify(req));
    mkdirSync(join(isolatedHome, "chats", "folders", req.sessionId), { recursive: true });
    return req;
  })();
  const c = (() => {
    const req: MachineFolderProjectRequest = { sessionId: a.sessionId, id: "fd_ready000003", projection: { v: 1, name: "a", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } } };
    mkdirSync(join(isolatedHome, ".cloud-ts", "projection", req.id), { recursive: true });
    writeFileSync(join(isolatedHome, ".cloud-ts", "projection", req.id, "request.json"), JSON.stringify(req));
    return req;
  })();
  let releaseA!: () => void;
  const startedA: string[] = [];
  const remounts = startProjectionRemounts(isolatedApi, async (req) => {
    if (req.sessionId === a.sessionId) {
      startedA.push(req.id);
      if (startedA.length === 1) await new Promise<void>((resolve) => (releaseA = resolve));
    }
  });

  await remounts.ready(b.sessionId);
  let aReady = false;
  void remounts.ready(a.sessionId).then(() => (aReady = true));
  expect(aReady).toBe(false);
  expect(startedA).toHaveLength(1);
  releaseA();
  await remounts.ready(a.sessionId);
  expect(aReady).toBe(true);
  expect(startedA).toEqual(expect.arrayContaining([a.id, c.id]));
  removeDir(isolatedHome);
});

test("projectFolder(again) detaches stale dest and lower mounts before mkdir, drops old cache, preserves upper, and shutdown awaits both unmounts", async () => {
  const id = "fd_stale000001";
  const req = record(id, "s_stale");
  const base = join(home, ".cloud-ts", "projection", id);
  const lower = join(base, "lower");
  const upper = join(base, "upper");
  const cache = join(base, "cache");
  const dest = join(api.chatsDir, "folders", "s_stale", "proj");
  mkdirSync(upper, { recursive: true });
  mkdirSync(cache, { recursive: true });
  writeFileSync(join(upper, "agent-edit.txt"), "kept");
  writeFileSync(join(cache, "2"), "orphaned-from-prior-agent");

  // Simulate a Linux stale NFSv4 lower + overlay dest left behind by a killed/restarted agent:
  // touching either path with mkdirSync before `umount -l` throws EEXIST (after blocking on dead NFSv4).
  const stale = new Set([dest, lower]);
  const cmds: string[][] = [];
  let fetched = 0;

  const res = await projectFolder(
    req,
    api,
    async () => {
      fetched++;
      throw new Error("control identity not loaded yet");
    },
    {
      again: true,
      platform: "linux",
      filesystems: async () => "nodev\tnfs4\n",
      execRoot: async (cmd) => {
        cmds.push(cmd);
        if (cmd[0] === "umount" && cmd[1] === "-l" && cmd[2]) stale.delete(cmd[2]);
        return { code: 0, out: "" };
      },
      mkdir: (p) => {
        if (stale.has(p)) {
          const e = new Error(`EEXIST: file already exists, mkdir '${p}'`) as NodeJS.ErrnoException;
          e.code = "EEXIST";
          throw e;
        }
        mkdirSync(p, { recursive: true });
      },
    },
  );

  expect(res.cwd).toBe(dest);
  // Both stale mounts were detached first, in overlay-then-lower order.
  expect(cmds.slice(0, 2)).toEqual([
    ["umount", "-l", dest],
    ["umount", "-l", lower],
  ]);
  // Mounting on restart never stalls on the control plane before mounting.
  expect(fetched).toBe(0);
  // Agent writes in upper survive; orphaned cache blocks from the prior process are cleared.
  expect(readFileSync(join(upper, "agent-edit.txt"), "utf8")).toBe("kept");
  expect(existsSync(join(cache, "2"))).toBe(false);
  expect(existsSync(cache)).toBe(true);

  // Clean shutdown returns a promise that finishes both unmounts before resolving.
  const beforeShutdown = cmds.length;
  await folder.shutdown?.();
  expect(cmds.slice(beforeShutdown)).toEqual([
    ["umount", "-l", dest],
    ["umount", "-l", lower],
  ]);
});
