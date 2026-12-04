#!/usr/bin/env bun
// A long-running control plane on this computer whose machines are real VMs, kept reachable
// from them. It runs the plane (bun server/control/src/main.ts) and a quick tunnel in front of
// it, and keeps both up:
//
//   - every 15 s it asks the plane's health through the tunnel's public origin; after 4 misses
//     in a row, or when the tunnel process exits, it starts a new tunnel. A new tunnel has a new
//     name: it is written to <data>/public-ws, which the plane reads (CLOUD_TS_PUBLIC_WS_FILE)
//     and passes on to its running machines, which then dial the new name;
//   - a plane that exits is started again on the same data.
//
//   FREESTYLE_ENV_FILE=~/.secrets/… bun server/e2e/vm-plane.ts --port 4791 --data /tmp/x/data \
//     --image sh-… --tunnel /path/cloudflared --model-token-file /path/to/claude-token [--pool sm:1] [--warm claude:1]
//
// The plane is on a public address, so it requires a bearer token: the one in <data>/api-token
// (made on first start, mode 600). Its VMs have slugs under cts2-plane-<port>-; after a stop,
// `bun server/e2e/real-vm.ts --sweep cts2-plane-<port>-` deletes them.

import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { openTunnel, type Tunnel } from "../bench/tunnel.ts";

const { values: a } = parseArgs({
  options: {
    port: { type: "string", default: "4791" },
    data: { type: "string" },
    image: { type: "string" },
    tunnel: { type: "string" },
    "model-token-file": { type: "string" },
    pool: { type: "string", default: "sm:1" },
    warm: { type: "string", default: "claude:1" },
  },
});
if (!a.data || !a.image || !a.tunnel) throw new Error("--data, --image and --tunnel are required");
const port = Number(a.port);
const data = resolve(a.data);
mkdirSync(data, { recursive: true });
const root = resolve(import.meta.dir, "../..");
const wsFile = join(data, "public-ws");
const tokenFile = join(data, "api-token");
if (!existsSync(tokenFile)) writeFileSync(tokenFile, `cts_${randomBytes(24).toString("base64url")}\n`, { mode: 0o600 });
chmodSync(tokenFile, 0o600);
const say = (line: string) => console.log(`${new Date().toISOString()} [vm-plane] ${line}`);

let tunnel: Tunnel | null = null;
let stopping = false;

async function newTunnel() {
  tunnel?.stop();
  tunnel = null;
  for (;;) {
    try {
      const t = await openTunnel(a.tunnel!, port, say);
      tunnel = t;
      writeFileSync(wsFile, `${t.origin.replace(/^http/, "ws")}/v1/machine\n`);
      say(`tunnel up: ${t.origin}`);
      void t.exited.then((code) => {
        if (stopping || tunnel !== t) return;
        say(`tunnel process exited (${code}): starting a new one`);
        void newTunnel();
      });
      return;
    } catch (e) {
      say(`tunnel did not start: ${(e as Error).message}; trying again in 30 s`);
      await Bun.sleep(30_000);
    }
  }
}

await newTunnel();

const env: Record<string, string> = {};
for (const [k, v] of Object.entries(process.env)) if (v !== undefined && !/^ANTHROPIC_|^CLOUD_TS_/.test(k)) env[k] = v;
Object.assign(env, {
  BUN_OPTIONS: "",
  NODE_ENV: "production",
  PORT: String(port),
  CLOUD_TS_DATA: data,
  CLOUD_TS_DRIVER: "freestyle",
  CLOUD_TS_VM_IMAGE: a.image,
  CLOUD_TS_VM_SLUG_PREFIX: `cts2-plane-${port}-`,
  CLOUD_TS_PUBLIC_WS_FILE: wsFile,
  CLOUD_TS_PUBLIC_WS: readFileSync(wsFile, "utf8").trim(),
  CLOUD_TS_PUBLIC_URL: `http://127.0.0.1:${port}`,
  CLOUD_TS_API_TOKEN: readFileSync(tokenFile, "utf8").trim(),
  CLOUD_TS_POOL: a.pool!,
  CLOUD_TS_WARM: a.warm!,
  CLOUD_TS_MODEL_ROUTE: a["model-token-file"] ? "on" : "off",
});
// The platform model credential lives only in the plane's memory, never on a VM or in a log.
if (a["model-token-file"]) env.CLOUD_TS_ANTHROPIC_AUTH_TOKEN = readFileSync(a["model-token-file"], "utf8").trim();

let plane: Bun.Subprocess | null = null;
async function runPlane() {
  while (!stopping) {
    say("starting the control plane");
    const p = Bun.spawn(["bun", "server/control/src/main.ts"], { cwd: root, env, stdout: "inherit", stderr: "inherit" });
    plane = p;
    const code = await p.exited;
    if (stopping) return;
    say(`control plane exited (${code}): starting it again in 3 s`);
    await Bun.sleep(3000);
  }
}
void runPlane();

// End-to-end health: through the public origin to the plane, the path every VM takes.
let misses = 0;
setInterval(async () => {
  const t = tunnel;
  if (!t || stopping) return;
  const ok = await fetch(`${t.origin}/v1/health`, { signal: AbortSignal.timeout(10_000) }).then(
    (r) => r.ok,
    () => false,
  );
  if (tunnel !== t) return;
  if (ok) {
    if (misses) say(`tunnel answers again after ${misses} miss(es)`);
    misses = 0;
    return;
  }
  misses++;
  say(`tunnel health miss ${misses}`);
  if (misses >= 4) {
    misses = 0;
    say("tunnel down for a minute: starting a new one");
    await newTunnel();
  }
}, 15_000);

for (const sig of ["SIGINT", "SIGTERM"] as const)
  process.on(sig, async () => {
    stopping = true;
    say(`${sig}: stopping the plane and the tunnel (the VMs stay; sweep cts2-plane-${port}- to delete them)`);
    plane?.kill("SIGTERM");
    await Promise.race([plane?.exited, Bun.sleep(5000)]);
    plane?.kill("SIGKILL");
    tunnel?.stop();
    process.exit(0);
  });
