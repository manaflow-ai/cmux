import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, renameSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");

// A machine the provider froze with its link open wakes holding a socket the control plane dropped meanwhile: no
// close reaches it, and its clocks may not show the pause. The host's boot-file rewrite after the resume was then
// ignored (the agent had a socket), and the resume waited for a dead-link timeout before it linked. A rewrite now
// redials a link from before the pause, and keeps one the resume itself just opened.
test("a same-identity boot-file rewrite redials a link from before the pause, not a fresh one", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rewrite-redial-"));
  const hellos: number[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (req, srv) => (srv.upgrade(req) ? undefined : new Response("no", { status: 400 })),
    // Never pings and never closes: a socket that looks alive to the agent, as a frozen VM's does after a resume.
    websocket: {
      message: (_ws, m) => {
        if (typeof m === "string" && JSON.parse(m).op === "hello") hellos.push(performance.now());
      },
    },
  });
  const bootFile = join(dir, "boot", "boot.json");
  const write = (t0: number) => {
    const tmp = `${bootFile}.tmp`;
    writeFileSync(tmp, JSON.stringify({ machineId: "m_rw", token: "tok", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine`, t0 }));
    renameSync(tmp, bootFile);
  };
  const until = async (ok: () => boolean, ms: number) => {
    const end = performance.now() + ms;
    while (!ok() && performance.now() < end) await Bun.sleep(20);
    return ok();
  };
  mkdirSync(join(dir, "boot"), { recursive: true });
  write(1);
  const proc = Bun.spawn(["bun", MAIN], {
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CLOUD_TS_LOCAL: "1",
      CLOUD_TS_BOOT_FILE: bootFile,
      CLOUD_TS_HOME: join(dir, "home"),
      CLOUD_TS_PAUSING_MARK: join(dir, "pausing"),
      CLOUD_TS_WARM: "",
      CLOUD_TS_REWRITE_FRESH_MS: "1500",
    },
    stdout: "ignore",
    stderr: "ignore",
  });
  try {
    expect(await until(() => hellos.length === 1, 15_000)).toBe(true);
    // A rewrite right after the hello: the link is the resume's own and stays.
    write(2);
    await Bun.sleep(700);
    expect(hellos.length).toBe(1);
    // Later, the same rewrite finds a link from before: it dials again at once.
    await Bun.sleep(1_200);
    const asked = performance.now();
    write(3);
    expect(await until(() => hellos.length === 2, 3_000)).toBe(true);
    expect(hellos[1]! - asked).toBeLessThan(1_000);
  } finally {
    proc.kill();
    server.stop(true);
  }
}, 30_000);
