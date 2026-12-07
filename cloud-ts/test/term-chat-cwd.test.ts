import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, realpathSync } from "node:fs";
import { join } from "node:path";
import type { FromControl } from "@cloud-ts/protocol";
import { termCwd, resolveTermCwd } from "../apps/machine/src/term-cwd.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A chat's terminal opens where the chat's agent works on the machine: the folder brought for it, or the chat's
// own folder when it has none. It opened at the machine's home (the terminal named a machine, never a chat), so
// the header's Terminal of a chat started in a folder showed `~` and not the folder.

const dataDir = tempDir("test-term-chat-cwd");
let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "1";
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-term" });
  client = new CloudClient({ baseUrl: app.url, token: "tok-term" });
}, 60_000);
afterAll(() => {
  app.stop();
  removeDir(dataDir);
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 60_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(10)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

/** A chat that has answered once. */
async function chat(body: Record<string, unknown> = {}) {
  const { thread } = await client.call<{ thread: { id: string } }>("POST", "/v1/threads", { agent: "echo", prompt: "Reply with exactly: ok", ...body });
  await until(() => app.control.events(thread.id, 0).some((e) => e.ev.t === "turn_end"));
  return app.control.getThread(thread.id)!;
}

/** Opens a terminal as the bridge's `term` does and returns the folder its shell is in. */
async function shellFolder(machineId: string, threadId?: string, opened?: () => Promise<void>): Promise<string> {
  const termId = `t_${crypto.randomUUID().slice(0, 12)}`;
  let out = "";
  const errors: string[] = [];
  const live = client.live((m: FromControl) => {
    if (m.op === "term.data" && m.termId === termId) out += Buffer.from(m.data, "base64").toString();
    else if (m.op === "error") errors.push(m.message);
  });
  try {
    live.send({ op: "term.open", machineId, termId, cols: 200, rows: 24, ...(threadId ? { threadId } : {}) });
    await opened?.();
    // The typed line is echoed with `$(pwd)` in it; the shell's own answer has the path.
    live.send({ op: "term.input", termId, data: Buffer.from('echo "CWD=$(pwd)="\n').toString("base64") });
    const m = await until(() => {
      if (errors.length) throw new Error(errors.join("; "));
      return /CWD=(\/[^=$"]*)=/.exec(out);
    });
    return realpathSync(m[1]!);
  } finally {
    live.send({ op: "term.close", termId });
    live.close();
  }
}

test("a chat started in a folder of the machine: its terminal opens in that folder, every time; a bare machine terminal at home", async () => {
  const folder = join(dataDir, "picked", "site");
  mkdirSync(folder, { recursive: true });
  const t = await chat({ cwd: folder });
  expect(t.cwd).toBe(folder);
  const agentIn = realpathSync((await app.control.exec(t.machineId!, ["pwd"], t.cwd!)).stdout.trim());
  expect(await shellFolder(t.machineId!, t.id)).toBe(agentIn);
  // A second terminal of the chat is there too.
  expect(await shellFolder(t.machineId!, t.id)).toBe(agentIn);
  // No chat named: the machine's home, as before.
  expect(await shellFolder(t.machineId!)).not.toBe(agentIn);
}, 120_000);

test("a chat with no folder: the plane learns the folder the machine made for it, and the terminal opens there", async () => {
  const t = await chat();
  // The machine said where the session works; before, the thread's folder stayed unknown.
  expect(t.cwd).toBeTruthy();
  expect(t.cwd).toContain(t.sessionId);
  expect(await shellFolder(t.machineId!, t.id)).toBe(realpathSync(t.cwd!));
}, 120_000);

test("a chat of another machine places nothing, and one that does not exist is not an error", async () => {
  const a = await chat({ cwd: (mkdirSync(join(dataDir, "picked", "a"), { recursive: true }), join(dataDir, "picked", "a")) });
  const b = await chat();
  expect(b.machineId).not.toBe(a.machineId);
  expect(await shellFolder(b.machineId!, a.id)).not.toBe(realpathSync(a.cwd!));
  expect(await shellFolder(b.machineId!, "th_nope")).not.toBe(realpathSync(a.cwd!));
}, 120_000);

test("a machine asleep wakes for its chat's terminal, which opens in the chat's folder", async () => {
  const folder = join(dataDir, "picked", "sleeper");
  mkdirSync(folder, { recursive: true });
  const t = await chat({ cwd: folder });
  await app.control.pauseMachine(t.machineId!);
  expect(app.control.getMachine(t.machineId!)!.state).toBe("paused");
  expect(await shellFolder(t.machineId!, t.id)).toBe(realpathSync(folder));
  expect(app.control.getMachine(t.machineId!)!.state).toBe("ready");
}, 120_000);

test("a terminal asked for on a link that dropped before the machine answered is asked for again on the next link, once", async () => {
  const folder = join(dataDir, "picked", "flap");
  mkdirSync(folder, { recursive: true });
  const t = await chat({ cwd: folder });
  // A machine just woken may dial twice: the first link takes the open and goes. Here the first open is lost.
  const link = await app.control.waitLink(t.machineId!);
  const send = link.send.bind(link);
  const opens: string[] = [];
  link.send = (m) => {
    if (m.op === "term.open" && opens.push(m.termId) === 1) return;
    send(m);
  };
  try {
    const hello = () => app.control.onMachineMessage(t.machineId!, link, { op: "hello", machineId: t.machineId!, version: 0, warm: {} } as never);
    // The machine says hello on its next link: the open goes again, and the shell is in the chat's folder.
    const found = await shellFolder(t.machineId!, t.id, async () => {
      await until(() => opens.length === 1);
      hello();
      await until(() => opens.length === 2);
    });
    expect(found).toBe(realpathSync(folder));
    expect(opens.length).toBe(2);
    // Answered: a later hello asks for nothing.
    hello();
    await Bun.sleep(50);
    expect(opens.length).toBe(2);
  } finally {
    link.send = send;
  }
}, 120_000);

test("termCwd: the first place that is a folder, home when none is", async () => {
  const home = join(dataDir, "home");
  mkdirSync(join(home, "chats", "c1"), { recursive: true });
  expect(await termCwd(home, [undefined, join(home, "gone"), join(home, "chats", "c1")])).toBe(join(home, "chats", "c1"));
  expect(await termCwd(home, ["~/chats/c1"])).toBe(join(home, "chats", "c1"));
  expect(await termCwd(home, ["chats/c1"])).toBe(join(home, "chats", "c1"));
  expect(await termCwd(home, [join(home, "gone"), null])).toBe(home);
  expect(await termCwd(home, [])).toBe(home);
});

test("resolveTermCwd: resolves asynchronously and passes over a stalled path (dead projection) within its timeout", async () => {
  const home = join(dataDir, "home-async");
  mkdirSync(join(home, "chats", "c2"), { recursive: true });
  expect(await resolveTermCwd(home, [join(home, "gone"), "~/chats/c2"])).toBe(join(home, "chats", "c2"));
  // A stalled projected mount never blocks forever: past timeoutMs, it moves on to the next candidate or home.
  const t0 = Date.now();
  const stuck = join(home, "stalled-nfs");
  const got = await resolveTermCwd(home, [stuck, join(home, "chats", "c2")], {
    timeoutMs: 60,
    stat: async (p) => {
      if (p === stuck) return new Promise(() => {});
      return { isDirectory: () => p === join(home, "chats", "c2") };
    },
  });
  expect(got).toBe(join(home, "chats", "c2"));
  expect(Date.now() - t0).toBeLessThan(1_000);
  // With no healthy candidate, falls back to home.
  const fallback = await resolveTermCwd(home, [stuck], {
    timeoutMs: 60,
    stat: () => new Promise(() => {}),
  });
  expect(fallback).toBe(home);
});
