import { afterEach, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { connect, createServer, type Socket } from "node:net";
import { join, resolve } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

// A machine's link on which nobody has anything to say. The edge's control plane pings a machine when it needs it, not
// regularly, so one ping and then silence is an ordinary, healthy link: the real machine agent keeps it. One that is
// dead without a close is dialed again, no later than before.

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");
const SILENT_MS = 3_000;

const stops: (() => void)[] = [];
afterEach(() => {
  for (const s of stops.splice(0).reverse()) s();
});

/** A control plane that answers a hello, and with `ping` pings once; the agent reaches it over a line that can die. */
async function world(o: { ping: boolean }) {
  const w = { hellos: [] as number[], said: 0, asked: 0, dead: false };
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    websocket: {
      message(ws, m) {
        const op = typeof m === "string" ? JSON.parse(m).op : "";
        if (op !== "hello") return void w.said++;
        w.hellos.push(performance.now());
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
  const proc = Bun.spawn(["bun", MAIN], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: bootFile, CLOUD_TS_HOME: join(dir, "home"), CLOUD_TS_PAUSING_MARK: join(dir, "pausing"), CLOUD_TS_WARM: "", CLOUD_TS_LINK_SILENT_MS: String(SILENT_MS) },
    stdout: "ignore",
    stderr: "ignore",
  });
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

test("pinged once and then nothing to say: the link stays, and the control plane's code hears nothing of it", async () => {
  const w = await world({ ping: true });
  await until(() => w.said > 0, 5_000);
  const said = w.said;
  await Bun.sleep(3 * SILENT_MS);
  expect({ hellos: w.hellos.length, said: w.said - said }).toEqual({ hellos: 1, said: 0 });
  // Once for each silence, not once a second.
  expect(w.asked).toBeGreaterThan(1);
  expect(w.asked).toBeLessThan(8);
}, 30_000);

test("a link that died without a close is dialed again, as early as before", async () => {
  const w = await world({ ping: true });
  await until(() => w.said > 0, 5_000);
  const at = performance.now();
  w.dead = true;
  await until(() => w.hellos.length === 2, 15_000);
  // The silence allowed, a turn of the check, and the dial.
  expect(performance.now() - at).toBeLessThan(SILENT_MS + 2_500);
}, 30_000);

test("a control plane that never pinged is not asked", async () => {
  const w = await world({ ping: false });
  await Bun.sleep(2 * SILENT_MS);
  expect([w.hellos.length, w.asked]).toEqual([1, 0]);
}, 30_000);
