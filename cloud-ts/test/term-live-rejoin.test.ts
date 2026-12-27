import { afterAll, beforeAll, expect, test } from "bun:test";
import { join } from "node:path";
import type { FromControl, ToMachine } from "@cloud-ts/protocol";
import { CloudClient } from "../packages/client/src/index.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A machine's shell and the socket that holds it. A client killed without a word looks like a lost connection: the
// shell waits for it a while (here a moment; test/term-hold.test.ts has the rest) and then must go. A socket that only dropped (a control plane restart closes every one at once) must not take the shell:
// its client opens the terminal again under the same id and is back in the same shell. And a shell nobody holds
// after such a restart is closed, not left on the machine.

const dataDir = tempDir("test-term-rejoin");
let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
let machineId: string;

beforeAll(async () => {
  process.env.CLOUD_TS_TERM_HAVE_MS = "300";
  process.env.CLOUD_TS_TERM_HOLD_MS = "300";
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-rejoin" });
  client = new CloudClient({ baseUrl: app.url, token: "tok-rejoin" });
  machineId = (await app.control.createMachine({ size: "sm" })).id;
  await app.control.waitLink(machineId);
}, 60_000);
afterAll(() => {
  delete process.env.CLOUD_TS_TERM_HAVE_MS;
  delete process.env.CLOUD_TS_TERM_HOLD_MS;
  app.stop();
  removeDir(dataDir);
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 30_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(10)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}
const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};
const b64 = (s: string) => Buffer.from(s).toString("base64");

/** One live socket and what it was sent. */
function socket() {
  const got: FromControl[] = [];
  const live = client.live((m) => got.push(m));
  const text = (termId: string) =>
    got
      .filter((m) => m.op === "term.data" && m.termId === termId)
      .map((m) => Buffer.from((m as { data: string }).data, "base64").toString())
      .join("");
  /** The pid of the shell behind `termId`, asked under a mark of its own. */
  const pid = async (termId: string, mark: string) => {
    await until(() => app.control.termOwner(termId));
    await until(() => text(termId).length > 0 || undefined, 15_000).catch(() => undefined);
    live.send({ op: "term.input", termId, data: b64(`echo ${mark}-$$-end\n`) });
    return Number(await until(() => text(termId).match(new RegExp(`${mark}-(\\d+)-end`))?.[1]));
  };
  return { live, got, text, pid };
}

test("a client killed without a word takes its shell with it, a moment later", async () => {
  const proc = Bun.spawn([process.execPath, join(import.meta.dir, "../apps/cmux-bridge/src/cli.ts"), "term", "--machine", machineId, "--url", app.url], {
    env: { PATH: process.env.PATH, HOME: process.env.HOME, CMUX_CLOUD_V2_TOKEN: "tok-rejoin", CMUX_CLOUD_V2_STATE: join(dataDir, "bridge"), BUN_OPTIONS: "" },
    stdin: "pipe",
    stdout: "pipe",
    stderr: "ignore",
  });
  proc.stdin.write("echo gone-$$-end\n");
  proc.stdin.flush();
  let out = "";
  const dec = new TextDecoder();
  const reader = proc.stdout.getReader();
  const shell = Number(
    await until(async () => {
      const r = await reader.read();
      if (r.value) out += dec.decode(r.value, { stream: true });
      return out.match(/gone-(\d+)-end/)?.[1];
    }),
  );
  expect(alive(shell)).toBe(true);
  proc.kill(9);
  await proc.exited;
  await until(() => !alive(shell));
}, 60_000);

test("a terminal opened again on another socket is the same shell, and the old socket's end leaves it be", async () => {
  const a = socket();
  a.live.send({ op: "term.open", machineId, termId: "t-same", cols: 80, rows: 24 });
  const first = await a.pid("t-same", "one");
  // The client's socket died and its next one asks for the terminal again, before this side saw the first go.
  const b = socket();
  b.live.send({ op: "term.open", machineId, termId: "t-same", cols: 80, rows: 24 });
  await until(() => app.control.termOwner("t-same") && !a.got.some((m) => m.op === "error") && b.live);
  await Bun.sleep(100);
  b.live.send({ op: "term.input", termId: "t-same", data: b64("echo two-$$-end\n") });
  expect(Number(await until(() => b.text("t-same").match(/two-(\d+)-end/)?.[1]))).toBe(first);
  expect(b.got.some((m) => m.op === "error")).toBe(false);
  a.live.close();
  await Bun.sleep(400);
  expect(alive(first)).toBe(true);
  b.live.send({ op: "term.close", termId: "t-same" });
  await until(() => !alive(first));
  b.live.close();
}, 60_000);

test("a terminal closed and asked for again under its id gets a new shell, and no exit in between", async () => {
  const a = socket();
  a.live.send({ op: "term.open", machineId, termId: "t-again", cols: 80, rows: 24 });
  const first = await a.pid("t-again", "one");
  // The old socket's end closed the shell just as the new socket asked for it.
  a.live.send({ op: "term.close", termId: "t-again" });
  a.live.send({ op: "term.open", machineId, termId: "t-again", cols: 80, rows: 24 });
  await until(() => !alive(first));
  const second = await a.pid("t-again", "two");
  expect(second).not.toBe(first);
  expect(a.got.some((m) => m.op === "term.exit")).toBe(false);
  a.live.send({ op: "term.close", termId: "t-again" });
  await until(() => !alive(second));
  a.live.close();
}, 60_000);

test("the exit of a closed shell does not end the terminal opened under its id meanwhile", async () => {
  const a = socket();
  a.live.send({ op: "term.open", machineId, termId: "t-late", cols: 80, rows: 24 });
  const first = await a.pid("t-late", "one");
  // The first shell is gone before the machine hears that the terminal is asked for again, so its exit comes after that.
  const link = (await app.control.waitLink(machineId)) as { send(m: ToMachine): void };
  const send = link.send;
  let order: Promise<unknown> | undefined; // from the open on, everything waits its turn
  link.send = (m) => {
    if (m.op === "term.open") order = until(() => !alive(first)).then(() => Bun.sleep(300));
    if (!order) return send(m);
    order = order.then(() => send(m));
  };
  try {
    a.live.send({ op: "term.close", termId: "t-late" });
    a.live.send({ op: "term.open", machineId, termId: "t-late", cols: 80, rows: 24 });
    const second = await a.pid("t-late", "two");
    expect(second).not.toBe(first);
    expect(a.got.some((m) => m.op === "term.exit")).toBe(false);
    // Its own exit still arrives.
    a.live.send({ op: "term.input", termId: "t-late", data: b64("exit 7\n") });
    expect(await until(() => a.got.find((m) => m.op === "term.exit"))).toMatchObject({ termId: "t-late", code: 7 });
  } finally {
    link.send = send;
    a.live.close();
  }
}, 60_000);

test("after a link comes up again, a shell nobody holds is closed and one that is held stays", async () => {
  const a = socket();
  a.live.send({ op: "term.open", machineId, termId: "t-kept", cols: 80, rows: 24 });
  a.live.send({ op: "term.open", machineId, termId: "t-orphan", cols: 80, rows: 24 });
  const kept = await a.pid("t-kept", "kept");
  const orphan = await a.pid("t-orphan", "orphan");
  // A control plane that started again knows no terminal; the client of one came back, the other's never did.
  (app.control as unknown as { termOwners: Map<string, unknown> }).termOwners.delete("t-orphan");
  (await app.control.waitLink(machineId)).close?.();
  await until(() => !alive(orphan));
  expect(alive(kept)).toBe(true);
  a.live.send({ op: "term.close", termId: "t-kept" });
  await until(() => !alive(kept));
  a.live.close();
}, 60_000);
