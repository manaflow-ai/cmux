import { afterAll, expect, mock, test } from "bun:test";
import * as nodeFs from "node:fs";
import { join } from "node:path";
import type { Ext, FromMachine } from "@cloud-ts/protocol";
import type { MachineApi } from "../apps/machine/src/ext/types.ts";
import { removeDir, tempDir } from "./tmp.ts";

// cmux#76271: a Cloud chat whose panel said Awake answered every prompt with "This chat's machine did not answer"
// after a minute, and kept doing so. A chat's projected folder is an NFSv4 mount whose file server is the machine
// agent itself (ext/projection-nfs4.ts), on its one thread. The agent looked paths up in that folder synchronously
// (a Files request's realpathSync, a terminal's statSync): the kernel waited for the file server, the file server
// waited for the thread, and the link, its pings, every exec and every prompt waited behind them until the mount gave
// up. Reproduced on a real machine: one `files/stat` of a projected file, and a concurrent exec answered
// cloud_machine_unreachable, as did every one for minutes after.
//
// Here the projected folder is a folder the kernel answers for only while this thread is free, as the real one is:
// a synchronous call into it is a deadlock (written down, and this thread held as the mount would hold it), and a
// timer stands for the file server, which must keep being served while the agent's requests run. Each request below
// is one the person's app sends to a chat on a projected folder: Files (stat, list, read), a terminal in the chat's
// folder, and the chat's session started there.

const real = { ...nodeFs };
const root = tempDir("projected-loop");
const home = join(root, "home");
const projected = join(home, "chats", "folders", "s_1", "repo");
real.mkdirSync(join(projected, "src"), { recursive: true });
real.writeFileSync(join(projected, "src", "a.txt"), "hello\n");

/** Synchronous calls that reached into the projected folder: each would have held the machine's thread. */
const deadlocks: string[] = [];
const inProjected = (p: unknown) => {
  const s = p instanceof URL ? p.pathname : typeof p === "string" ? p : Buffer.isBuffer(p) ? p.toString() : "";
  return s === projected || s.startsWith(`${projected}/`);
};
const held = new Int32Array(new SharedArrayBuffer(4));
const trapped = (name: string, f: (...a: never[]) => unknown) =>
  Object.assign(
    (...a: never[]) => {
      if (inProjected(a[0])) {
        deadlocks.push(`${name} ${String(a[0]).slice(projected.length) || "/"}`);
        // The kernel waits for the file server, which is this thread: held as the mount holds it.
        Atomics.wait(held, 0, 0, 150);
      }
      return f(...a);
    },
    f,
  );
const SYNC = ["realpathSync", "statSync", "lstatSync", "existsSync", "accessSync", "readdirSync", "readFileSync", "openSync", "mkdirSync", "rmdirSync", "opendirSync"] as const;
const traps = Object.fromEntries(SYNC.map((k) => [k, trapped(k, real[k] as (...a: never[]) => unknown)]));
mock.module("node:fs", () => ({ ...real, ...traps, default: { ...real, ...traps } }));

const { fsExt } = await import("../apps/machine/src/ext/fs.ts");
const { termExt } = await import("../apps/machine/src/ext/term.ts");
const { termCwd, resolveTermCwd } = await import("../apps/machine/src/term-cwd.ts");
const { EchoHost } = await import("../apps/machine/src/agents/echo.ts");

afterAll(() => {
  termExt.shutdown?.();
  fsExt.shutdown?.();
  removeDir(root);
});

const replies: Array<{ req: Ext; body: unknown }> = [];
const api: MachineApi = {
  machineId: "m_test",
  home,
  chatsDir: join(home, "chats"),
  send: (_m: FromMachine) => {},
  sendBin: () => true,
  reply: (req, body) => void replies.push({ req, body }),
  sessions: new Map(),
  endSession: () => {},
};

/** Runs `f` with the file server's stand-in beside it: the longest this thread went without serving it, in ms. */
async function served(f: () => Promise<unknown>): Promise<number> {
  let last = performance.now();
  let worst = 0;
  const server = setInterval(() => {
    const now = performance.now();
    worst = Math.max(worst, now - last);
    last = now;
  }, 5);
  try {
    await f();
    await Bun.sleep(20);
  } finally {
    clearInterval(server);
  }
  return Math.max(worst, performance.now() - last);
}

const ask = async (type: string, body: unknown) => {
  const req = { op: "ext", ns: fsExt.ns, type, id: `rq_${type}_${replies.length}`, body } as Ext;
  await fsExt.handle(req, api);
  return replies.find((r) => r.req === req)?.body as Record<string, unknown> | undefined;
};

test("Files requests for a chat's projected folder leave the machine's thread free for the folder's file server", async () => {
  let stat: Record<string, unknown> | undefined;
  let list: Record<string, unknown> | undefined;
  let made: Record<string, unknown> | undefined;
  const worst = await served(async () => {
    stat = await ask("stat", { path: join(projected, "src", "a.txt") });
    list = await ask("list", { path: join(projected, "src") });
    made = await ask("mkdir", { path: join(projected, "out") });
  });
  expect(stat).toMatchObject({ name: "a.txt", type: "file", size: 6 });
  expect((list?.entries as Array<{ name: string }>).map((e) => e.name)).toEqual(["a.txt"]);
  expect(made).toMatchObject({ name: "out", type: "dir" });
  expect(deadlocks).toEqual([]);
  expect(worst).toBeLessThan(120);
});

test("a terminal opened in a chat's projected folder starts there without holding the machine's thread", async () => {
  deadlocks.length = 0;
  let cwd = "";
  let info: { cwd?: string } | undefined;
  const worst = await served(async () => {
    cwd = await termCwd(home, [projected]);
    expect(await resolveTermCwd(home, [projected])).toBe(projected);
    const req = { op: "ext", ns: termExt.ns, type: "open", id: "rq_term", body: { termId: "t_projected", cwd: projected, cmd: ["/bin/sh", "-c", "exit 0"] } } as Ext;
    await termExt.handle(req, api);
    info = (replies.find((r) => r.req === req)?.body as { info?: { cwd?: string } } | undefined)?.info;
  });
  expect(cwd).toBe(projected);
  expect(info?.cwd).toBe(projected);
  expect(deadlocks).toEqual([]);
  expect(worst).toBeLessThan(120);
});

test("a chat's session starts in its projected folder without holding the machine's thread", async () => {
  deadlocks.length = 0;
  let started = false;
  const worst = await served(async () => {
    const { session } = await new EchoHost(api.chatsDir).start({ sessionId: "s_1", cwd: projected }, () => {});
    started = !!session;
    session.close();
  });
  expect(started).toBe(true);
  expect(deadlocks).toEqual([]);
  expect(worst).toBeLessThan(120);
});
