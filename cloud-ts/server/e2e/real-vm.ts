#!/usr/bin/env bun
// Runs e2e/smoke.ts against real VMs: `--driver real` with everything it needs from here.
//
//   FREESTYLE_ENV_FILE=~/.secrets/… bun server/e2e/real-vm.ts --image sh-… --wireproxy /path/wireproxy \
//     --model-token-file /path/to/claude-token [-- --only chat]
//   … --tunnel /path/cloudflared instead of --wireproxy: public quick tunnels (rate-limited, a third party in the path)
//   FREESTYLE_ENV_FILE=~/.secrets/… bun server/e2e/real-vm.ts --image sh-… --tunnel /path/cloudflared \
//     --model-token-file /path/to/claude-token [-- --only chat]
//   … --public 28391=https://a.example,28392=https://b.example    # public origins already reaching those local ports
//   bun server/e2e/real-vm.ts --sweep cts2-smoke-abc-0-            # delete the VMs and snapshots under a slug prefix
//
// The smoke runs two control planes (its main one, and one at a time of its others), so it
// needs two local ports the VMs can reach: a private link (server/bench/private-link.ts: a
// private network and a WireGuard tunnel made for the run and deleted after it), two quick
// tunnels started here, or --public.
// The model credential is the platform credential of the planes' model route; it is read from
// the file at run time and only ever lives in the control planes' memory, never on a VM.
//
// Every VM and snapshot of the run has a slug under one prefix (cts2-smoke-<run>-) and a
// deletion deadline (--ttl, default 1 h). The smoke deletes what it made as it goes; whatever
// is left under the prefix is deleted here at the end, and the listing after that is printed.

import { mkdtempSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { parseArgs } from "node:util";
import { openPrivateLink, type PrivateLink } from "../bench/private-link.ts";
import { openTunnel, type Tunnel } from "../bench/tunnel.ts";
import { FreestyleApi } from "../control/src/drivers/freestyle-api.ts";
import { apiKeyFromEnv } from "../control/src/drivers/freestyle.ts";

const { values: a, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    image: { type: "string" },
    tunnel: { type: "string" },
    wireproxy: { type: "string" },
    public: { type: "string" },
    "model-token-file": { type: "string" },
    ttl: { type: "string", default: "3600" },
    logs: { type: "string" },
    sweep: { type: "string" },
  },
});
const api = new FreestyleApi({ apiKey: apiKeyFromEnv() });

/** Deletes every VM and snapshot whose slug starts with `prefix`; returns what is left. */
async function sweep(prefix: string) {
  if (!prefix.startsWith("cts2-") || prefix.length < 10) throw new Error(`refusing to sweep the prefix ${JSON.stringify(prefix)}`);
  const mine = <T extends { slug?: string | null }>(xs: T[]) => xs.filter((x) => (x.slug ?? "").startsWith(prefix));
  let deleted = 0;
  for (let pass = 0; pass < 5; pass++) {
    const vms = mine((await api.listVms({ search: prefix })).vms);
    for (const vm of vms) await api.deleteVm(vm.id).then(() => deleted++, () => {});
    const snaps = mine((await api.listSnapshots({ search: prefix })).snapshots);
    // A snapshot whose VM is still being deleted answers a server fault: the next pass takes it.
    for (const s of snaps) await api.deleteSnapshot(s.id).then(() => deleted++, () => {});
    if (!vms.length && !snaps.length) break;
    await Bun.sleep(1500);
  }
  return { deleted, vms: mine((await api.listVms({ search: prefix })).vms).map((v) => v.id), snapshots: mine((await api.listSnapshots({ search: prefix })).snapshots).map((s) => s.id) };
}

if (a.sweep) {
  console.log(JSON.stringify(await sweep(a.sweep)));
  process.exit(0);
}

if (!a.image) throw new Error("--image <snapshot id> is required (server/image/build.ts prints it)");
const root = resolve(import.meta.dir, "../..");
const run = Math.random().toString(36).slice(2, 7);
const prefix = `cts2-smoke-${run}-`;
const tunnels: Tunnel[] = [];
let pub = a.public;
let link: PrivateLink | null = null;
const say = (line: string) => console.log(`      [${new Date().toISOString().slice(11, 19)}] ${line}`);
if (!pub && a.wireproxy) {
  const ports = [0, 1].map(() => 21_000 + Math.floor(Math.random() * 20_000));
  link = await openPrivateLink({ api, slug: `${prefix}link`, ports, dir: mkdtempSync(join(tmpdir(), "cts2-link-")), bin: a.wireproxy, log: say });
  pub = ports.map((p) => `${p}=http://${link!.address}:${p}`).join(",");
}
if (!pub) {
  if (!a.tunnel) throw new Error("give --public PORT=https://origin,PORT=https://origin or --tunnel <cloudflared binary>");
  for (let i = 0; i < 2; i++) tunnels.push(await openTunnel(a.tunnel, 21_000 + Math.floor(Math.random() * 20_000), say));
  pub = tunnels.map((t) => `${t.port}=${t.origin}`).join(",");
  // Nothing listens yet, so the tunnel answers 502: that is the name resolving, which is all this waits for.
  for (const t of tunnels) for (let i = 0; i < 60 && !(await fetch(t.origin).then(() => true, () => false)); i++) await Bun.sleep(500);
}

const env: Record<string, string> = {};
for (const [k, v] of Object.entries(process.env)) if (v !== undefined && !/^ANTHROPIC_/.test(k)) env[k] = v;
Object.assign(env, {
  BUN_OPTIONS: "",
  CLOUD_TS_DRIVER: "freestyle",
  CLOUD_TS_VM_IMAGE: a.image,
  CLOUD_TS_VM_TTL: a.ttl!,
  CLOUD_TS_SMOKE_PUBLIC: pub,
  CLOUD_TS_SMOKE_SLUG_PREFIX: prefix,
  CLOUD_TS_SMOKE_SWEEP: `bun ${resolve(import.meta.dir, "real-vm.ts")} --sweep`,
  // Each control plane's output (machine links up and down, failed creates), for a look after a failure.
  CLOUD_TS_SMOKE_LOGS: a.logs ?? `/tmp/cloud-ts-real-vm-${run}`,
  ...(link ? { CLOUD_TS_VM_VPC: link.vpc, CLOUD_TS_VM_TUNNEL: link.tunnelId } : {}),
});
console.log(`run ${run}: control plane logs in ${env.CLOUD_TS_SMOKE_LOGS}`);
if (a["model-token-file"]) env.CLOUD_TS_ANTHROPIC_AUTH_TOKEN = readFileSync(a["model-token-file"], "utf8").trim();

let code = 1;
try {
  const p = Bun.spawn(["bun", "e2e/smoke.ts", "--driver", "real", ...positionals], { cwd: root, env, stdout: "inherit", stderr: "inherit" });
  for (const sig of ["SIGINT", "SIGTERM"] as const) process.on(sig, () => p.kill(sig));
  code = await p.exited;
} finally {
  for (const t of tunnels) t.stop();
  for (const t of tunnels) console.log(`tunnel ${t.origin}: ${t.drops.length} edge connection drop(s)${t.drops.length ? ` at ${t.drops.map((d) => new Date(d).toISOString().slice(11, 19)).join(", ")}` : ""}`);
  const left = await sweep(prefix).catch((e) => ({ error: (e as Error).message }));
  if (link) await link.remove();
  console.log(`\nprovider resources under ${prefix} after the run: ${JSON.stringify(left)}`);
}
process.exit(code);
