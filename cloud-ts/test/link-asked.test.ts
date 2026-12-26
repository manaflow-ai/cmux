import { afterAll, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { connect, createServer, type Socket } from "node:net";
import { join, resolve } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

// A machine's link on which nobody has anything to say. The edge's control plane pings a machine when it needs it, not
// regularly, so one ping and then silence is an ordinary, healthy link: the real machine agent keeps it. One that is
// dead without a close is dialed again, no later than before.

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");
const SILENT_MS = 3_000;

// Each has a control plane, a line and an agent of its own, and mostly waits: all at once.
const stops: (() => void)[] = [];
afterAll(() => {
  for (const s of stops.splice(0).reverse()) s();
});

/** A control plane that answers a hello, and with `ping` pings once; the agent reaches it over a line that can die. */
async function world(o: { ping: boolean; preload?: string }) {
  const w = { hellos: [] as number[], said: 0, asked: 0, dead: false, exit: undefined as number | null | undefined, last: undefined as import("bun").ServerWebSocket<unknown> | undefined };
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    websocket: {
      message(ws, m) {
        const op = typeof m === "string" ? JSON.parse(m).op : "";
        if (op !== "hello") return void w.said++;
        w.hellos.push(performance.now());
        w.last = ws;
        ws.send(JSON.stringify({ op: "link.seq", seq: null }));
        if (o.ping) ws.send(JSON.stringify({ op: "ping", at: 1 }));
      },
      ping: () => void w.asked++,
    },
  });
  stops.push(() => void server.stop(true));
  const held: Socket[] = [];
  const line = createServer((c) => {
    const up = connect(server.port!, "127.0.0.1");
    held.push(c, up);
    // A line that dies takes what is on it and says nothing; the next one is well.
    const nth = held.length;
    const dead = () => w.dead && nth === 2;
    c.on("data", (d) => dead() || up.write(d));
    up.on("data", (d) => dead() || c.write(d));
    for (const [a, b] of [[c, up], [up, c]] as const) a.on("error", () => {}).on("close", () => dead() || b.destroy());
  });
  await new Promise<void>((r) => line.listen(0, "127.0.0.1", r));
  stops.push(() => {
    for (const s of held) s.destroy();
    line.close();
  });
  const dir = tempDir("link-asked");
  stops.push(() => removeDir(dir));
  mkdirSync(join(dir, "boot"));
  const bootFile = join(dir, "boot", "boot.json");
  writeFileSync(bootFile, JSON.stringify({ machineId: "m_la", token: "tok", controlUrl: `ws://127.0.0.1:${(line.address() as { port: number }).port}/v1/machine`, t0: 1 }));
  const preload = join(dir, "preload.ts");
  if (o.preload) writeFileSync(preload, o.preload);
  const proc = Bun.spawn(["bun", ...(o.preload ? ["--preload", preload] : []), MAIN], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: bootFile, CLOUD_TS_HOME: join(dir, "home"), CLOUD_TS_PAUSING_MARK: join(dir, "pausing"), CLOUD_TS_WARM: "", CLOUD_TS_LINK_SILENT_MS: String(SILENT_MS) },
    stdout: "ignore",
    stderr: "ignore",
  });
  void proc.exited.then((code) => (w.exit = code));
  stops.push(() => proc.kill());
  await until(() => w.hellos.length === 1, 15_000);
  return w;
}
const until = async (ok: () => boolean, ms: number) => {
  const end = performance.now() + ms;
  while (!ok()) {
    if (performance.now() > end) throw new Error("timeout");
    await Bun.sleep(20);
  }
};

test.concurrent("pinged once and then nothing to say: the link stays, and the control plane's code hears nothing of it", async () => {
  const w = await world({ ping: true });
  await until(() => w.said > 0, 5_000);
  const said = w.said;
  await Bun.sleep(3 * SILENT_MS);
  expect({ hellos: w.hellos.length, said: w.said - said }).toEqual({ hellos: 1, said: 0 });
  // Once for each silence, not once a second.
  expect(w.asked).toBeGreaterThan(1);
  expect(w.asked).toBeLessThan(8);
}, 30_000);

test.concurrent("a link that died without a close is dialed again, as early as before", async () => {
  const w = await world({ ping: true });
  await until(() => w.said > 0, 5_000);
  const at = performance.now();
  w.dead = true;
  await until(() => w.hellos.length === 2, 15_000);
  // The silence allowed, a turn of the check, and the dial.
  expect(performance.now() - at).toBeLessThan(SILENT_MS + 2_500);
}, 30_000);

test.concurrent("a control plane that never pinged is not asked", async () => {
  const w = await world({ ping: false });
  await Bun.sleep(2 * SILENT_MS);
  expect([w.hellos.length, w.asked]).toEqual([1, 0]);
}, 30_000);

// The question can fall into the moment a link goes down. A socket then may refuse it, and a refusal nobody takes would
// end the agent, and with it every shell and chat of the machine.
test.concurrent("the question meets a link that is closing, or a socket that refuses it: the agent goes on and dials again", async () => {
  const closing = await world({ ping: true, preload: `
    const S = globalThis.WebSocket, open = Object.getOwnPropertyDescriptor(S.prototype, "readyState")!;
    // From its first answer on, each socket says it is closing, and a question on it is an error.
    Object.defineProperty(S.prototype, "readyState", { get() { return open.get!.call(this) === 1 && this.down ? 2 : open.get!.call(this); } });
    S.prototype.ping = function () { throw new Error("asked while closing"); };
    const hear = Object.getOwnPropertyDescriptor(S.prototype, "onmessage")!;
    Object.defineProperty(S.prototype, "onmessage", { get: hear.get, set(f) { hear.set!.call(this, (e) => { this.down = true; f?.call(this, e); }); } });
  ` });
  await until(() => closing.hellos.length === 2, 15_000);
  expect(closing.exit).toBeUndefined();

  const refusing = await world({ ping: true, preload: `globalThis.WebSocket.prototype.ping = function () { throw new Error("refused"); };` });
  await until(() => refusing.hellos.length === 2, 15_000);
  expect(refusing.exit).toBeUndefined();
}, 45_000);

test.concurrent("the link closes again and again around the moment of the question: the agent lives, and each close is dialed once", async () => {
  const w = await world({ ping: true });
  for (let i = 1; i <= 4; i++) {
    // The question comes between SILENT_MS / 2 and a turn of the check later.
    await Bun.sleep(SILENT_MS / 2 + i * 220);
    w.last!.close(1012, "restart");
    await until(() => w.hellos.length === i + 1, 10_000);
  }
  await Bun.sleep(1_500);
  expect([w.exit, w.hellos.length]).toEqual([undefined, 5]);
}, 45_000);
