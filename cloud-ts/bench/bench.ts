// Start-path bench for cloud-ts. Runs each path N times against an in-process control plane
// with the local driver and prints p50/p95 of every mark (ms from the request's arrival).
//
//   bun bench/bench.ts                      # echo agent: the platform's own overhead
//   bun bench/bench.ts --agent claude -n 5  # real Claude Code over ACP, warm agent pool on
//   bun bench/bench.ts --paths pool,warm,resume,cold,chatload --json bench/results/x.json
//
// The current Cloud's numbers for the same marks come from
// `cmux cloud start-chat --timings --json` (see bench/baseline-current.ts).

import { parseArgs } from "node:util";
import { resolve } from "node:path";
import type { AgentKind, FromControl, StartMarks, ThreadInfo } from "@cloud-ts/protocol";
import { start } from "../server/control/src/main.ts";

const { values: a } = parseArgs({
  options: {
    agent: { type: "string", default: "echo" },
    n: { type: "string", short: "n", default: "10" },
    paths: { type: "string", default: "pool,warm,resume,cold,chatload" },
    model: { type: "string" },
    json: { type: "string" },
    prompt: { type: "string", default: "Reply with exactly: ok" },
    // resume: park the agent first (its link closed, as before a VM pause) and keep it frozen this long
    "park-hold": { type: "string" },
  },
});
const agent = a.agent as AgentKind;
const N = Number(a.n);
const paths = a.paths!.split(",");
if (agent === "claude" && !process.env.CLOUD_TS_CLAUDE_ACP)
  process.env.CLOUD_TS_CLAUDE_ACP = resolve(import.meta.dir, "../node_modules/.bin/claude-agent-acp");

const app = await start({
  port: 0,
  dataDir: `/tmp/cloud-ts-bench-${process.pid}`,
  pool: { sm: 1 },
  warmAgents: agent === "echo" ? "" : `${agent}:1`,
  idlePauseMs: 0,
  development: false,
});

async function until<T>(f: () => T | undefined | false, ms = 180_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}

const warmAgentReady = (mid: string) => {
  if (agent === "echo") return true;
  return (app.control as unknown as { links: Map<string, { warm: Record<string, number> }> }).links.get(mid)?.warm[agent]! > 0;
};

async function poolReady() {
  return until(() => app.control.listMachines().find((m) => m.pooled && m.state === "ready" && warmAgentReady(m.id)));
}

async function run(body: Record<string, unknown>): Promise<ThreadInfo> {
  const r = (await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    body: JSON.stringify({ prompt: a.prompt, agent, model: a.model, ...body }),
  }).then((x) => x.json())) as { thread: ThreadInfo };
  const t = await until(() => {
    const t = app.control.getThread(r.thread.id)!;
    if (t.status === "error") throw new Error(`thread error: ${JSON.stringify(app.store.events(t.id).slice(-2))}`);
    return t.marks.turn_end !== undefined && t;
  });
  // A harness can answer an auth or model error as ordinary text: only a right answer counts.
  const want = String(body.prompt ?? a.prompt).startsWith("Reply with exactly: ") ? String(body.prompt ?? a.prompt).slice(20).trim() : null;
  const got = app.store
    .events(t.id)
    .filter((e) => e.ev.t === "text")
    .map((e) => (e.ev as { text: string }).text)
    .join("")
    .trim();
  if (want !== null && got !== want) throw new Error(`wrong reply on ${t.marks.path}: ${JSON.stringify(got.slice(0, 200))}`);
  return t;
}

/**
 * A pause the way a VM's is: the agent parks (closes its link, SIGUSR1) and is then frozen (the local driver's
 * SIGSTOP) for `holdMs`, so the resume after it waits for the agent to see the resume and dial again.
 */
async function parkedPause(mid: string, holdMs: number) {
  const c = app.control as unknown as { links: Map<string, unknown>; machines: Map<string, { providerId: string }>; o: { driver: { procs: Map<string, { pid: number }> } } };
  const pid = c.o.driver.procs.get(c.machines.get(mid)!.providerId)!.pid;
  process.kill(pid, "SIGUSR1");
  await until(() => !c.links.has(mid), 10_000);
  await app.control.pauseMachine(mid);
  await Bun.sleep(holdMs);
}

const results: Record<string, StartMarks[]> = {};
const push = (k: string, m: StartMarks) => (results[k] ??= []).push(m);

let lastMachine = "";
for (let i = 0; i < N; i++) {
  if (paths.includes("pool")) {
    await poolReady();
    const t = await run({});
    push("pool", t.marks);
    lastMachine = t.machineId!;
  }
  if (paths.includes("warm") && lastMachine) {
    await until(() => warmAgentReady(lastMachine));
    push("warm", (await run({ machineId: lastMachine })).marks);
  }
  if (paths.includes("resume") && lastMachine) {
    await until(() => warmAgentReady(lastMachine));
    if (a["park-hold"] !== undefined) await parkedPause(lastMachine, Number(a["park-hold"]));
    else await app.control.pauseMachine(lastMachine);
    push("resume", (await run({ machineId: lastMachine })).marks);
  }
  if (paths.includes("cold")) {
    const t = await run({ usePool: false });
    push("cold", t.marks);
    await app.control.deleteMachine(t.machineId!); // don't pile up warm harnesses
  }
}

// Chat load: a thread with a long answer, opened by a fresh client over WS.
const chatload: number[] = [];
if (paths.includes("chatload")) {
  const t = await run({ agent: "echo", prompt: "word ".repeat(5000), machineId: lastMachine || undefined });
  for (let i = 0; i < N; i++) {
    const t0 = performance.now();
    const ws = new WebSocket(`${app.url.replace("http", "ws")}/v1/live`);
    await new Promise<void>((res) => {
      ws.onopen = () => ws.send(JSON.stringify({ op: "sub", threadId: t.id }));
      ws.onmessage = (e) => {
        const m = JSON.parse(e.data as string) as FromControl;
        if (m.op === "snapshot") {
          chatload.push(performance.now() - t0);
          res();
        }
      };
    });
    ws.close();
  }
}

const KEYS = ["machine_claimed", "machine_ready", "session_ready", "prompt_sent", "first_text", "turn_end"] as const;
const pct = (xs: number[], p: number) => {
  const s = [...xs].sort((x, y) => x - y);
  return s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))] ?? NaN;
};
const fmt = (x: number) => (Number.isNaN(x) ? "-" : x < 100 ? x.toFixed(1) : Math.round(x).toString());
console.log(`\ncloud-ts start paths, agent=${agent}, n=${N}, driver=local (ms since request; p50/p95)\n`);
console.log(["path".padEnd(8), ...KEYS.map((k) => k.padStart(18))].join(""));
for (const [path, rows] of Object.entries(results)) {
  console.log(
    [path.padEnd(8), ...KEYS.map((k) => `${fmt(pct(rows.map((r) => r[k] ?? NaN), 50))}/${fmt(pct(rows.map((r) => r[k] ?? NaN), 95))}`.padStart(18))].join(""),
  );
}
if (chatload.length) console.log(`\nchat load (WS open + snapshot of a 10k-event thread): p50 ${fmt(pct(chatload, 50))} ms, p95 ${fmt(pct(chatload, 95))} ms`);
if (a.json) await Bun.write(a.json, JSON.stringify({ agent, n: N, at: new Date().toISOString(), results, chatload }, null, 2));
app.stop();
process.exit(0);
