// Start-path bench on real VMs: the same marks as bench/bench.ts, with the provider driver.
// The control plane runs in this process; machines dial it through a public WebSocket URL
// (--public-ws, or a quick tunnel started here with --tunnel <path to cloudflared>).
//
//   FREESTYLE_ENV_FILE=~/.secrets/… bun server/bench/vm-bench.ts --image sh-… --tunnel /path/cloudflared \
//     -n 5 --paths restore,warm,resume,cold,pool --json bench/results/vm-echo.json
//
// Paths (each is one POST /v1/threads; marks are ms since the request arrived):
//   restore  a new VM from the image's memory snapshot (agent and harnesses already warm)
//   warm     a running, linked machine
//   resume   a paused machine (memory kept)
//   cold     a stopped machine: kernel and userspace boot, the unit starts the agent
//   pool     a spare from the running pool (created from the same snapshot, linked, waiting)
// --agent claude --no-prompt measures up to session_ready with the real adapter (no login on the VM).
//
// Every VM this makes carries a deletion deadline (--ttl, default 1 h) and is deleted on exit,
// also on failure or Ctrl-C; ids go to --ledger as they are made.

import { appendFileSync } from "node:fs";
import { parseArgs } from "node:util";
import type { AgentKind, StartMarks, ThreadInfo } from "@cloud-ts/protocol";
import { FreestyleApi } from "../control/src/drivers/freestyle-api.ts";
import { apiKeyFromEnv, FreestyleDriver } from "../control/src/drivers/freestyle.ts";
import { start } from "../control/src/main.ts";

const { values: a } = parseArgs({
  options: {
    image: { type: "string" },
    "public-ws": { type: "string" },
    tunnel: { type: "string" },
    agent: { type: "string", default: "echo" },
    "no-prompt": { type: "boolean", default: false },
    n: { type: "string", short: "n", default: "3" },
    paths: { type: "string", default: "restore,warm,resume,cold,pool" },
    json: { type: "string" },
    ttl: { type: "string", default: "3600" },
    ledger: { type: "string", default: `/tmp/cloud-ts-vm-bench-${process.pid}.ledger` },
    prompt: { type: "string", default: "Reply with exactly: ok" },
    "no-park": { type: "boolean", default: false },
    journal: { type: "boolean", default: false },
  },
});
if (!a.image) throw new Error("--image <snapshot id> is required (server/image/build.ts prints it)");
const agent = a.agent as AgentKind;
const N = Number(a.n);
const paths = a.paths!.split(",");

// ---- a public URL for this process's control plane ----
const port = 20_000 + Math.floor(Math.random() * 20_000);
let publicWs = a["public-ws"];
let tunnel: ReturnType<typeof Bun.spawn> | null = null;
if (!publicWs) {
  if (!a.tunnel) throw new Error("give --public-ws wss://…/v1/machine or --tunnel <cloudflared binary>");
  let host = "";
  // The quick-tunnel service rate-limits: try a few times.
  for (let attempt = 0; !host && attempt < 6; attempt++) {
    if (attempt) await Bun.sleep(15_000);
    const proc = Bun.spawn([a.tunnel, "tunnel", "--no-autoupdate", "--url", `http://127.0.0.1:${port}`], { stdout: "ignore", stderr: "pipe" });
    const r = (proc.stderr as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    let buf = "";
    let over = false;
    const drain = async () => {
      for (;;) {
        const { value, done } = await r.read();
        if (done) return void (over = true);
        if (!host) {
          buf += dec.decode(value);
          host = /https:\/\/([a-z0-9-]+\.trycloudflare\.com)/.exec(buf)?.[1] ?? "";
          if (/provisioning failed/.test(buf)) over = true;
        }
      }
    };
    void drain();
    for (let i = 0; !host && !over && i < 300; i++) await Bun.sleep(100);
    if (host) tunnel = proc;
    else proc.kill();
  }
  if (!host) throw new Error("the tunnel printed no URL");
  publicWs = `wss://${host}/v1/machine`;
}

// ---- control plane with the provider driver ----
type Call = { operation: string; ms: number; status: number | null };
const calls: Call[] = [];
const api = new FreestyleApi({ apiKey: apiKeyFromEnv(), onCall: (c) => calls.push({ operation: c.operation, ms: Math.round(c.ms), status: c.status }) });
const driver = new FreestyleDriver({ api, image: a.image, ttlSeconds: Number(a.ttl), snapshotTtlSeconds: Number(a.ttl), parkBeforePause: !a["no-park"] });
const made = new Set<string>();
const create = driver.create.bind(driver);
// A create still in flight when the run ends (a pool refill, say) would leave a VM behind:
// cleanup waits for those, so every VM asked for is one it deletes.
const creating = new Set<Promise<unknown>>();
driver.create = (o) => {
  appendFileSync(a.ledger!, `creating ${o.boot.machineId}\n`);
  const p = create(o).then((r) => {
    made.add(r.providerId);
    appendFileSync(a.ledger!, `vm ${r.providerId}\n`);
    return r;
  });
  const settled = p.catch(() => {}).finally(() => creating.delete(settled));
  creating.add(settled);
  return p;
};

const app = await start({
  port,
  dataDir: `/tmp/cloud-ts-vm-bench-${process.pid}`,
  pool: {},
  warmAgents: agent === "echo" ? "" : `${agent}:1`,
  idlePauseMs: 0,
  development: false,
  features: [],
  driver: () => driver,
  env: { ...process.env, CLOUD_TS_PUBLIC_WS: publicWs },
});

let cleaned = false;
async function cleanup() {
  if (cleaned) return;
  cleaned = true;
  while (creating.size) await Promise.all([...creating]);
  for (const id of made) {
    await driver.destroy(id).catch((e) => console.error(`could not delete ${id}: ${(e as Error).message}`));
    appendFileSync(a.ledger!, `deleted ${id}\n`);
  }
  app.stop();
  tunnel?.kill();
}
for (const sig of ["SIGINT", "SIGTERM"] as const) process.on(sig, () => void cleanup().then(() => process.exit(1)));

async function until<T>(f: () => T | undefined | false | null, ms = 180_000, what = "condition"): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timeout waiting for ${what}`);
    await Bun.sleep(2);
  }
}

if (tunnel) {
  // The tunnel's name takes a few seconds to resolve everywhere.
  const probe = publicWs.replace("wss://", "https://").replace("/v1/machine", "/v1/machines");
  for (let i = 0; i < 60; i++) {
    if (await fetch(probe).then((r) => r.status < 500, () => false)) break;
    await Bun.sleep(500);
  }
}

const links = () => (app.control as unknown as { links: Map<string, { warm: Record<string, number> }> }).links;
const warmReady = (mid: string) => agent === "echo" || (links().get(mid)?.warm[agent] ?? 0) > 0;

async function run(body: Record<string, unknown>): Promise<ThreadInfo> {
  const r = (await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    body: JSON.stringify({ prompt: a["no-prompt"] ? undefined : a.prompt, agent, ...body }),
  }).then((x) => x.json())) as { thread: ThreadInfo };
  const t = await until(
    () => {
      const t = app.control.getThread(r.thread.id)!;
      if (t.status === "error") throw new Error(`thread error: ${JSON.stringify(app.store.events(t.id).slice(-2))}`);
      return (a["no-prompt"] ? t.marks.session_ready !== undefined : t.marks.turn_end !== undefined) && t;
    },
    240_000,
    "the thread's last mark",
  );
  if (!a["no-prompt"] && a.prompt!.startsWith("Reply with exactly: ")) {
    const got = app.store
      .events(t.id)
      .filter((e) => e.ev.t === "text")
      .map((e) => (e.ev as { text: string }).text)
      .join("")
      .trim();
    if (got !== a.prompt!.slice(20).trim()) throw new Error(`wrong reply on ${t.marks.path}: ${JSON.stringify(got.slice(0, 200))}`);
  }
  return t;
}

const results: Record<string, StartMarks[]> = {};
const push = (k: string, m: StartMarks) => {
  (results[k] ??= []).push(m);
  console.log(`${k.padEnd(8)} ${JSON.stringify(m)}`);
};
const rtt: number[] = [];

let failed: unknown = null;
try {
  for (let i = 0; i < N; i++) {
    let mid = "";
    if (paths.includes("restore")) {
      const t = await run({ usePool: false });
      push("restore", t.marks);
      mid = t.machineId!;
    } else if (paths.some((p) => ["warm", "resume", "cold"].includes(p))) {
      const m = await app.control.createMachine({ size: "sm" });
      await app.control.waitLink(m.id);
      mid = m.id;
    }
    if (mid) {
      // Round trip over the link (control plane to machine and back, one tiny exec).
      await until(() => warmReady(mid), 60_000, "warm harness");
      for (let k = 0; k < 3; k++) {
        const t0 = performance.now();
        await app.control.exec(mid, ["true"]);
        rtt.push(Math.round((performance.now() - t0) * 10) / 10);
      }
    }
    if (paths.includes("warm") && mid) push("warm", (await run({ machineId: mid })).marks);
    if (paths.includes("resume") && mid) {
      await until(() => warmReady(mid), 60_000, "warm harness");
      await app.control.pauseMachine(mid);
      await Bun.sleep(2500); // longer than the driver's "resumed too soon to notice" window
      push("resume", (await run({ machineId: mid })).marks);
    }
    if (paths.includes("cold") && mid) {
      // Stop the VM (memory gone), then start a thread on it: the provider boots it from disk.
      const pid = app.control.providerId(mid)!;
      await api.exec(pid, { command: "poweroff", linuxUser: "root", timeoutMs: 10_000 }).catch(() => {});
      for (let k = 0; k < 300 && (await api.getVm(pid))?.state !== "stopped"; k++) await Bun.sleep(200);
      if ((await api.getVm(pid))?.state !== "stopped") throw new Error("the VM did not stop");
      links().delete(mid); // a VM that powers off may never close its socket: forget the dead link
      app.control.updateMachine(mid, { state: "paused" });
      push("cold", (await run({ machineId: mid })).marks);
    }
    if (mid) {
      const pid = app.control.providerId(mid) ?? "";
      if (a.journal) console.log((await api.exec(pid, { command: "journalctl -u cloud-ts-machine --no-pager -o cat | tail -60", linuxUser: "root" }).catch(() => ({ stdout: "" }))).stdout);
      await app.control.deleteMachine(mid);
      made.delete(pid);
    }
  }

  if (paths.includes("pool")) {
    // Spares from the same snapshot, running and linked: a claim is a map lookup.
    (app.control as unknown as { o: { pool: Record<string, number> } }).o.pool.sm = 1;
    app.control.refillPool();
    for (let i = 0; i < N; i++) {
      await until(() => app.control.listMachines().find((m) => m.pooled && m.state === "ready" && warmReady(m.id)), 180_000, "a ready spare");
      const t = await run({});
      push("pool", t.marks);
      if (i === N - 1) (app.control as unknown as { o: { pool: Record<string, number> } }).o.pool.sm = 0;
      await app.control.deleteMachine(t.machineId!);
    }
  }
} catch (e) {
  failed = e;
  console.error(e);
}

const KEYS = ["machine_claimed", "machine_ready", "session_ready", "prompt_sent", "first_text", "turn_end"] as const;
const pct = (xs: number[], p: number) => {
  const s = xs.filter((x) => !Number.isNaN(x)).sort((x, y) => x - y);
  return s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))] ?? NaN;
};
const fmt = (x: number) => (Number.isNaN(x) ? "-" : x < 100 ? x.toFixed(1) : Math.round(x).toString());
console.log(`\ncloud-ts start paths on real VMs, agent=${agent}, n=${N} (ms since request; p50/p95)\n`);
console.log(["path".padEnd(8), ...KEYS.map((k) => k.padStart(18))].join(""));
for (const [path, rows] of Object.entries(results))
  console.log([path.padEnd(8), ...KEYS.map((k) => `${fmt(pct(rows.map((r) => r[k] ?? NaN), 50))}/${fmt(pct(rows.map((r) => r[k] ?? NaN), 95))}`.padStart(18))].join(""));

// Provider calls by what they do, without the provider's names.
const NAMES: Record<string, string> = {
  createVm: "create_from_snapshot",
  writeFile: "write_boot_file",
  startVm: "start",
  pauseVm: "pause",
  execVm: "exec",
  deleteVm: "delete",
  getVm: "read",
  resizeVm: "resize",
  snapshotVm: "snapshot",
};
const byOp: Record<string, number[]> = {};
for (const c of calls) if (c.status && c.status < 400) (byOp[NAMES[c.operation] ?? c.operation] ??= []).push(c.ms);
console.log("\nprovider calls from this host (ms p50/p95, n):");
for (const [op, xs] of Object.entries(byOp)) console.log(`  ${op.padEnd(22)} ${fmt(pct(xs, 50))}/${fmt(pct(xs, 95))}  n=${xs.length}`);
console.log(`link round trip (control plane -> machine exec -> back): p50 ${fmt(pct(rtt, 50))} ms, p95 ${fmt(pct(rtt, 95))} ms`);

if (a.json)
  await Bun.write(
    a.json,
    `${JSON.stringify({ agent, n: N, at: new Date().toISOString(), driver: "provider-vm", link: tunnel ? "public tunnel" : "public url", prompt: !a["no-prompt"], results, provider_calls_ms: byOp, link_round_trip_ms: rtt }, null, 2)}\n`,
  );
await cleanup();
process.exit(failed ? 1 : 0);
