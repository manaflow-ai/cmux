import { afterAll, expect, test } from "bun:test";
import { mkdirSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ServerWebSocket } from "bun";
import { removeDir, tempDir } from "./tmp.ts";

// cmux#76271: a hosted Cloud chat's panel said Awake while every prompt answered "This chat's machine did not answer"
// after a minute, for a quarter of an hour. The platform paused the machine for idleness without its pausing mark;
// the agent's socket from before the pause stayed open on the machine, quiet, and the resume was too smooth for the
// agent's clock check. The hosted control plane sends no pings, so nothing showed that socket dead. Each prompt's
// wake installed the agent again, which wrote the same boot file, and the agent passed it over because it held a
// socket: it never dialed, and the machine's journal showed ten wakes in that quarter hour and no link.
//
// Here the real machine agent runs from a boot file against a control plane's machine endpoint the test holds. Its
// link goes quiet the way a pause leaves it (open on the machine, heard by nobody), and the boot file is written again
// with the same identity, as a wake does: the agent dials again.

const MACHINE_MAIN = join(import.meta.dir, "../apps/machine/src/main.ts");
const dir = tempDir("boot-rewrite");
const home = join(dir, "home");
const bootDir = join(dir, "boot");
mkdirSync(home, { recursive: true });
mkdirSync(bootDir, { recursive: true });
const bootFile = join(bootDir, "boot.json");

const hellos: number[] = [];
const sockets: ServerWebSocket<unknown>[] = [];
const server = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  fetch(req, s) {
    return s.upgrade(req) ? undefined : new Response("expected a websocket", { status: 426 });
  },
  websocket: {
    open(ws) {
      sockets.push(ws);
    },
    message(_ws, raw) {
      const m = JSON.parse(String(raw)) as { op?: string };
      if (m.op === "hello") hellos.push(Date.now());
    },
  },
});

let agent: ReturnType<typeof Bun.spawn> | undefined;
afterAll(() => {
  agent?.kill("SIGKILL");
  server.stop(true);
  removeDir(dir);
});

/** The boot file as the platform's install writes it: replaced by rename, `t0` the time of this write. */
function writeBoot() {
  const tmp = `${bootFile}.new`;
  writeFileSync(tmp, JSON.stringify({ machineId: "m_boot", token: "tok", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine`, warm: "", t0: Date.now() }));
  renameSync(tmp, bootFile);
}

async function until<T>(f: () => T | undefined | false | null, ms: number): Promise<T | undefined> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) return undefined;
    await Bun.sleep(10);
  }
}

test("a wake's boot file reaches an agent whose link went quiet across a pause: it dials again", async () => {
  writeBoot();
  agent = Bun.spawn(["bun", MACHINE_MAIN], {
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      HOME: home,
      CLOUD_TS_HOME: home,
      CLOUD_TS_BOOT_FILE: bootFile,
      CLOUD_TS_PAUSING_MARK: join(dir, "pausing"),
      CLOUD_TS_WARM: "",
    },
    stdout: "ignore",
    stderr: "ignore",
  });
  expect(await until(() => hellos.length >= 1, 20_000)).toBeTruthy();

  // The pause: the control plane no longer hears this socket, and the machine's end of it is still open and quiet.
  const quiet = sockets.at(-1)!;
  const before = hellos.length;

  // A prompt's wake: the platform installs the agent again (it is running: nothing restarts) and writes the boot file.
  writeBoot();
  expect(await until(() => hellos.length > before, 5_000)).toBeTruthy();
  expect(sockets.at(-1)).not.toBe(quiet);
}, 60_000);
