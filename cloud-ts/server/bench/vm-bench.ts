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
//   spare    a paused spare (created from the snapshot, harness warm, then paused): the claim resumes it
// --agent claude --no-prompt measures up to session_ready with the real adapter (no login on the VM).
// --model-token-file F turns the model route on with the credential in F as the platform's (it stays in
// this process; the VMs get a route token only), so --agent claude answers for real:
//   … --agent claude --model claude-haiku-5-5 --model-token-file F --prompt 'What is 17 + 25? Answer with the number only.' --expect 42
//
// Every VM this makes carries a deletion deadline (--ttl, default 1 h) and is deleted on exit,
// also on failure or Ctrl-C; ids go to --ledger as they are made.

import { appendFileSync, readFileSync } from "node:fs";
import { parseArgs } from "node:util";
import type { AgentKind, StartMarks, ThreadInfo } from "@cloud-ts/protocol";
import { FreestyleApi } from "../control/src/drivers/freestyle-api.ts";
import { apiKeyFromEnv, FreestyleDriver } from "../control/src/drivers/freestyle.ts";
import { machinesLifecycleFeature } from "../control/src/features/machines-lifecycle.ts";
import { modelRouteFeature } from "../control/src/features/model-route.ts";
import { start } from "../control/src/main.ts";
import { openTunnel, type Tunnel } from "./tunnel.ts";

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
    model: { type: "string" },
    "model-token-file": { type: "string" },
    expect: { type: "string" },
    label: { type: "string" },
  },
});
if (!a.image) throw new Error("--image <snapshot id> is required (server/image/build.ts prints it)");
const agent = a.agent as AgentKind;
const N = Number(a.n);
const paths = a.paths!.split(",");

// ---- a public URL for this process's control plane ----
const port = 20_000 + Math.floor(Math.random() * 20_000);
let publicWs = a["public-ws"];
let tunnel: Tunnel | null = null;
if (!publicWs) {
  if (!a.tunnel) throw new Error("give --public-ws wss://…/v1/machine or --tunnel <cloudflared binary>");
  tunnel = await openTunnel(a.tunnel, port);
  publicWs = `${tunnel.origin.replace(/^http/, "ws")}/v1/machine`;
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

// The control plane's env: nothing of this shell's own model settings, and the route's credential from the file.
const env: Record<string, string | undefined> = {};
for (const [k, v] of Object.entries(process.env)) if (!/^(ANTHROPIC_|CLOUD_TS_ANTHROPIC_)/.test(k)) env[k] = v;
const routed = !!a["model-token-file"];
const warmAgents = agent === "echo" ? "" : `${agent}:1`;
Object.assign(env, { CLOUD_TS_PUBLIC_WS: publicWs, CLOUD_TS_WARM: warmAgents, CLOUD_TS_LIFECYCLE_SWEEP_MS: "500", CLOUD_TS_PAUSED_POOL: "", CLOUD_TS_SPARE_SETTLE_MS: "60000" });
if (routed) Object.assign(env, { CLOUD_TS_MODEL_ROUTE: "on", CLOUD_TS_ANTHROPIC_AUTH_TOKEN: readFileSync(a["model-token-file"]!, "utf8").trim() });
else env.CLOUD_TS_MODEL_ROUTE = "off";
// This process is on a public address while it runs: every API call needs this token.
const apiToken = `bench-${crypto.randomUUID()}`;
const auth = { authorization: `Bearer ${apiToken}` };

const app = await start({
  port,
  dataDir: `/tmp/cloud-ts-vm-bench-${process.pid}`,
  pool: {},
  warmAgents,
  idlePauseMs: 0,
  development: false,
  apiToken,
  features: [machinesLifecycleFeature, ...(routed ? [modelRouteFeature] : [])],
  driver: () => driver,
  env,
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
  tunnel?.stop();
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
  runStartedAt = Date.now();
  const r = (await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    headers: auth,
    body: JSON.stringify({ prompt: a["no-prompt"] ? undefined : a.prompt, agent, model: a.model, ...body }),
  }).then((x) => x.json())) as { thread: ThreadInfo };
  // A run that does not end in 100 s is kept as it is (push flags it); the bench goes on.
  const t = await until(
    () => {
      const t = app.control.getThread(r.thread.id)!;
      if (t.status === "error") throw new Error(`thread error: ${JSON.stringify(app.store.events(t.id).slice(-2))}`);
      return (a["no-prompt"] ? t.marks.session_ready !== undefined : t.marks.turn_end !== undefined) && t;
    },
    100_000,
    "the thread's last mark",
  ).catch((e) => {
    const t = app.control.getThread(r.thread.id)!;
    if (t.status === "error") throw e;
    return t;
  });
  const ended = a["no-prompt"] ? t.marks.session_ready !== undefined : t.marks.turn_end !== undefined;
  if (ended && !a["no-prompt"] && (a.expect || a.prompt!.startsWith("Reply with exactly: "))) {
    const got = app.store
      .events(t.id)
      .filter((e) => e.ev.t === "text")
      .map((e) => (e.ev as { text: string }).text)
      .join("")
      .trim();
    // A run counts only when the answer is right: an error a harness prints as text is not a reply.
    if (a.expect ? !got.includes(a.expect) : got !== a.prompt!.slice(20).trim()) throw new Error(`wrong reply on ${t.marks.path}: ${JSON.stringify(got.slice(0, 200))}`);
  }
  return t;
}

type Row = StartMarks & { tunnel_drop?: true; stalled?: true };
const results: Record<string, Row[]> = {};
let runStartedAt = Date.now();
const push = (k: string, m: StartMarks) => {
  // A run during which the tunnel lost its connection measured the tunnel: kept, flagged, and left out of the percentiles.
  // So did one whose model call sat for 20 s or more with the upstream answering in about one:
  // the harness was retrying requests that never reached this process. Both stay in the file.
  const last = a["no-prompt"] ? m.session_ready : m.first_text;
  const row: Row = { ...m };
  if (tunnel?.drops.some((d) => d >= runStartedAt - 2000)) row.tunnel_drop = true;
  if (last === undefined || last - (m.session_ready ?? m.machine_ready ?? 0) > 20_000) row.stalled = true;
  (results[k] ??= []).push(row);
  console.log(`${k.padEnd(8)} ${JSON.stringify(row)}`);
};
const rtt: number[] = [];

let failed: unknown = null;
try {
  const good = (k: string) => (results[k] ?? []).filter((r) => !r.tunnel_drop && !r.stalled).length;
  const perMachine = paths.filter((p) => ["restore", "warm", "resume", "cold"].includes(p));
  for (let i = 0; i < 2 * N && perMachine.some((p) => good(p) < N); i++) {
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
    for (let i = 0; i < 2 * N && good("pool") < N; i++) {
      await until(() => app.control.listMachines().find((m) => m.pooled && m.state === "ready" && warmReady(m.id)), 180_000, "a ready spare");
      const t = await run({});
      push("pool", t.marks);
      if (good("pool") >= N || i === 2 * N - 1) (app.control as unknown as { o: { pool: Record<string, number> } }).o.pool.sm = 0;
      await app.control.deleteMachine(t.machineId!);
    }
    (app.control as unknown as { o: { pool: Record<string, number> } }).o.pool.sm = 0;
    for (const m of app.control.listMachines()) if (m.pooled) await app.control.deleteMachine(m.id);
  }

  if (paths.includes("spare")) {
    // Paused spares: made from the snapshot, harness warm, then paused. A claim resumes one.
    const spares = async () => ((await (await fetch(`${app.url}/v1/spares`, { headers: auth })).json()) as { spares: Record<string, { paused: number }> }).spares.sm?.paused ?? 0;
    env.CLOUD_TS_PAUSED_POOL = "sm:1";
    for (let i = 0; i < 2 * N && good("spare") < N; i++) {
      for (const end = Date.now() + 240_000; (await spares()) < 1; await Bun.sleep(200)) if (Date.now() > end) throw new Error("timeout waiting for a paused spare");
      await Bun.sleep(2500); // a claim right after the pause is not what a real claim looks like
      const t = await run({});
      push("spare", t.marks);
      if (good("spare") >= N || i === 2 * N - 1) env.CLOUD_TS_PAUSED_POOL = "";
      if (t.machineId) await app.control.deleteMachine(t.machineId);
    }
    env.CLOUD_TS_PAUSED_POOL = "";
  }
} catch (e) {
  failed = e;
  console.error(e);
}

// With the model route on: how long the upstream took to its first response byte, per model request.
let routeTtfb: number[] = [];
if (routed) {
  const u = (await (await fetch(`${app.url}/v1/model-route/usage?rows=1000`, { headers: auth })).json()) as { rows?: { ttfbMs: number | null; status: number }[] };
  routeTtfb = (u.rows ?? []).filter((r) => r.status === 200 && r.ttfbMs !== null).map((r) => Math.round(r.ttfbMs!));
}

const KEYS = ["machine_claimed", "machine_ready", "session_ready", "prompt_sent", "first_text", "turn_end"] as const;
const pct = (xs: number[], p: number) => {
  const s = xs.filter((x) => !Number.isNaN(x)).sort((x, y) => x - y);
  return s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))] ?? NaN;
};
const fmt = (x: number) => (Number.isNaN(x) ? "-" : x < 100 ? x.toFixed(1) : Math.round(x).toString());
console.log(`\ncloud-ts start paths on real VMs, agent=${agent}, n=${N} (ms since request; p50/p95)\n`);
console.log(["path".padEnd(8), ...KEYS.map((k) => k.padStart(18))].join(""));
for (const [path, all] of Object.entries(results)) {
  const rows = all.filter((r) => !r.tunnel_drop && !r.stalled);
  if (rows.length < all.length) console.log(`${path}: ${all.length - rows.length} of ${all.length} runs overlapped a tunnel drop or stalled behind one, and are left out`);
  console.log([path.padEnd(8), ...KEYS.map((k) => `${fmt(pct(rows.map((r) => r[k] ?? NaN), 50))}/${fmt(pct(rows.map((r) => r[k] ?? NaN), 95))}`.padStart(18))].join(""));
}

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
if (routed) console.log(`model route, upstream time to first byte: p50 ${fmt(pct(routeTtfb, 50))} ms, p95 ${fmt(pct(routeTtfb, 95))} ms, n=${routeTtfb.length}`);

if (a.json)
  await Bun.write(
    a.json,
    `${JSON.stringify({ label: a.label, agent, model: a.model, model_route: routed, n: N, at: new Date().toISOString(), driver: "provider-vm", link: tunnel ? "public tunnel" : "public url", prompt: !a["no-prompt"], results, provider_calls_ms: byOp, link_round_trip_ms: rtt, model_route_upstream_ttfb_ms: routeTtfb }, null, 2)}\n`,
  );
await cleanup();
process.exit(failed ? 1 : 0);
