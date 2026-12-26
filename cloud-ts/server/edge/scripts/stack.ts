import { existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { LocalDriver } from "../../control/src/drivers/local.ts";
import { driverHandler } from "../../control/src/drivers/remote.ts";
import type { MachineDriver } from "../../control/src/drivers/types.ts";
import { buildWeb, EDGE_DIR, WEB_OUT } from "./build-web.ts";

// The local edge stack, used by `bun run dev`, the tests and the bench:
//   - the Worker and its Durable Objects in the platform's local simulator (`wrangler dev`);
//   - a driver host: the local machine driver (child processes) served over HTTP, because
//     the simulated edge runtime cannot spawn processes itself.

export type EdgeStackOpts = {
  port?: number; // default: a free port
  dataDir: string; // object storage, machine homes
  vars?: Record<string, string>; // Worker vars (CLOUD_TS_POOL, CLOUD_TS_API_TOKEN, …)
  machineEnv?: Record<string, string>; // extra env for every local machine
  watch?: boolean; // reload the Worker when a source file changes
  quiet?: boolean;
  noDriver?: boolean; // no machine driver at all (benches that never start a machine)
  webBuilt?: boolean; // skip the web build (already done by the caller)
};

/** What the driver host was asked for: how a test sees a machine's boot (its link token, its env) and who owns it. */
export type DriverCall = { method: string; args: unknown[] };
export type EdgeStack = { url: string; port: number; driver: MachineDriver; calls: DriverCall[]; stop(): Promise<void> };

/**
 * A port nothing listens on, from below the range the system takes ports from by itself (32768 on Linux, 49152 on
 * macOS): one from there can go to any connection or server started before the simulator, which takes seconds to
 * come up, listens on it.
 */
export async function freePort(): Promise<number> {
  for (;;) {
    const port = 15_000 + Math.floor(Math.random() * 17_000);
    try {
      await Bun.serve({ port, hostname: "127.0.0.1", fetch: () => new Response("") }).stop(true);
      return port;
    } catch {
      // Taken: another one.
    }
  }
}

let webBuild: Promise<string> | null = null;
/**
 * The web app for this process's stacks, in a folder of its own: the simulator reloads the Worker, and with it drops its
 * memory and connections, when a file of its assets changes. Test files run side by side, and each one's build into the
 * one `dist/web` did that to the others' stacks.
 */
const ownWeb = () =>
  (webBuild ??= (async () => {
    const out = mkdtempSync(join(tmpdir(), "cloud-ts-edge-web-"));
    process.on("exit", () => rmSync(out, { recursive: true, force: true }));
    await buildWeb({ out });
    return out;
  })());

export async function startEdge(o: EdgeStackOpts): Promise<EdgeStack> {
  mkdirSync(o.dataDir, { recursive: true });
  const web = o.webBuilt && existsSync(WEB_OUT) ? WEB_OUT : await ownWeb();

  const local = new LocalDriver(join(o.dataDir, "machines"));
  const driver: MachineDriver = !o.machineEnv
    ? local
    : Object.assign(Object.create(local) as LocalDriver, {
        create: (a: Parameters<LocalDriver["create"]>[0]) => local.create({ ...a, boot: { ...a.boot, env: { ...o.machineEnv, ...a.boot.env } } }),
        resume: (id: string, boot: Parameters<LocalDriver["resume"]>[1]) => local.resume(id, { ...boot, env: { ...o.machineEnv, ...boot.env } }),
      });
  const handle = driverHandler(driver);
  const calls: DriverCall[] = [];
  const driverHost = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    idleTimeout: 120,
    fetch: async (req) => {
      const args = await req.clone().json().catch(() => null);
      if (Array.isArray(args) && calls.length < 10_000) calls.push({ method: new URL(req.url).pathname.split("/").pop()!, args });
      return (await handle(req)) ?? new Response("not found", { status: 404 });
    },
  });

  const port = o.port ?? (await freePort());
  const vars: Record<string, string> = { ...(o.noDriver ? {} : { CLOUD_TS_DRIVER_URL: `http://127.0.0.1:${driverHost.port}/driver` }), ...o.vars };
  const wrangler = join(dirname(Bun.resolveSync("wrangler/package.json", EDGE_DIR)), "bin/wrangler.js");
  const args = [
    wrangler,
    "dev",
    "--ip=127.0.0.1",
    `--port=${port}`,
    `--inspector-port=${await freePort()}`,
    `--persist-to=${join(o.dataDir, "state")}`,
    `--assets=${web}`,
    "--show-interactive-dev-session=false",
    `--log-level=${o.quiet ? "error" : "log"}`,
    ...(o.watch ? [] : ["--live-reload=false"]),
    ...Object.entries(vars).flatMap(([k, v]) => ["--var", `${k}:${v}`]),
  ];
  const env: Record<string, string | undefined> = { ...process.env, BUN_OPTIONS: undefined, WRANGLER_SEND_METRICS: "false", CI: "1", NO_COLOR: "1" };
  const proc = Bun.spawn([Bun.which("node") ?? process.execPath, ...args], {
    cwd: EDGE_DIR,
    env,
    stdout: o.quiet ? "ignore" : "inherit",
    stderr: "inherit",
  });

  const url = `http://127.0.0.1:${port}`;
  let stopped: Promise<void> | null = null;
  const stop = () => (stopped ??= halt());
  const halt = async () => {
    proc.kill("SIGTERM");
    await Promise.race([proc.exited, Bun.sleep(3000)]);
    if (proc.exitCode === null) proc.kill("SIGKILL");
    local.shutdown();
    await driverHost.stop(true);
  };
  const deadline = Date.now() + 90_000;
  for (;;) {
    if (proc.exitCode !== null) throw new Error(`wrangler dev exited with ${proc.exitCode}`);
    const ok = await fetch(`${url}/v1/health`)
      .then((r) => r.ok)
      .catch(() => false);
    if (ok) break;
    if (Date.now() > deadline) {
      await stop();
      throw new Error("the edge stack did not come up in 90 s");
    }
    await Bun.sleep(50);
  }
  return { url, port, driver, calls, stop };
}
