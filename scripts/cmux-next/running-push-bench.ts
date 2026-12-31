/**
 * running-push-bench: how much of a Cloud create's "running" wait is the wait's own poll, and what the pushed
 * machine state saves (cloud start hill climb idea 8.3; Leo, 2026-11-30: "we also probably ned to hill climb the
 * cloud startup times").
 *
 * Each round makes one machine and times "running" three ways at once on that same machine, all from the moment
 * the create was sent:
 *   poll3  `cloud.machine.get` every 3 s: `cmux vm new --wait` and the Chief's own-machine start today
 *   poll1  `cloud.machine.get` every 1 s: the cloud journey's "running (status)" step
 *   push   the machine-state socket (cmux-platform MachineState.ts, GET /v1/cloud/machines/{id}/state,
 *          `cmux.machine-state/1`): what `CMUX_VM_READY_STATE_PUSH=1` (cmux#69476) waits on
 * The arms are paired, so the provider's boot time (the same for all three) cancels out of each delta. "Running" is
 * the CLI's test, status running (vm_ready.rs wait_running and state_push.rs settled), not the host: the arms
 * answer the same question.
 *
 *   bun scripts/cmux-next/running-push-bench.ts --backend staging --n 16 [--concurrency 2] [--tag rpb-x] [--out DIR]
 *   bun scripts/cmux-next/running-push-bench.ts --backend staging --cleanup-tag rpb-x
 *
 * Credentials as vm-hassle.ts: CMUX_DOGFOOD_STACK_EMAIL / CMUX_DOGFOOD_STACK_PASSWORD (the staging journey account
 * in CI). Every machine a round made is deleted at its end, pass or fail; --cleanup-tag deletes what a killed run
 * left, by name. Writes bench.json and summary.md to --out.
 */
import { randomUUID } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Api, STACK, clientPlatformOrigin, listAllMachines, passwordSignIn, resolveBackend, scrub, sleep } from "./cloud-journey.ts";

const MACHINE_SIZE = { cpu: 2, memory_mb: 4096, disk_mb: 16384 };
/** One round's bound from the create to running: the platform fails a create not running by 300 s. */
const ROUND_BOUND_MS = 330_000;
export const STATE_PROTOCOL = "cmux.machine-state/1";
const NAME_PREFIX = "running push bench";

export type Arm = "poll3" | "poll1" | "push";
export const ARMS: Arm[] = ["poll3", "poll1", "push"];
export type Round = {
  round: number;
  machine: string | null;
  /** From the create's send to its answer. */
  create_ms: number | null;
  /** From the create's send to when each arm saw running; null when it never did. */
  poll3_ms: number | null;
  poll1_ms: number | null;
  push_ms: number | null;
  /** From the create's send to the socket's upgrade. */
  socket_open_ms: number | null;
  /** Statuses the socket pushed, in order, with ms from the create's send. */
  pushed: Array<{ status: string; ms: number }>;
  error: string | null;
};

/** A `state` frame's machine status (MachineState.ts: `{v, t: "state", machine, revision, state: {status, record}}`). */
export function pushedStatus(frame: unknown, machine: string): string | null {
  const f = frame as { t?: unknown; machine?: unknown; state?: { status?: unknown; record?: { status?: unknown } } | null } | null;
  if (f?.t !== "state" || f.machine !== machine || !f.state) return null;
  const s = f.state.status ?? f.state.record?.status;
  return typeof s === "string" ? s : null;
}

/** The value at rank q of the sorted values (nearest rank), or null with none. */
export function rank(values: number[], q: number): number | null {
  if (!values.length) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(q * sorted.length) - 1))];
}

export function summary(rounds: Round[], meta: Record<string, unknown>): string {
  const ok = rounds.filter((r) => !r.error && ARMS.every((a) => r[`${a}_ms`] !== null));
  const cell = (v: number | null) => (v === null ? "-" : `${(v / 1000).toFixed(2)} s`);
  const lines = [
    `# Running wait: poll vs pushed state (${meta.backend}, ${ok.length} of ${rounds.length} rounds complete)`,
    "",
    `tag ${meta.tag}, api commit ${meta.commit}, concurrency ${meta.concurrency}. Each arm is timed from the create's send on the same machine.`,
    "",
    "| arm | p50 | p95 | max |",
    "|:---|---:|---:|---:|",
  ];
  for (const a of ARMS) {
    const v = ok.map((r) => r[`${a}_ms`]!);
    lines.push(`| ${a} | ${cell(rank(v, 0.5))} | ${cell(rank(v, 0.95))} | ${cell(rank(v, 1))} |`);
  }
  lines.push("", "| saved by push, paired | p50 | p95 | max |", "|:---|---:|---:|---:|");
  for (const a of ["poll3", "poll1"] as const) {
    const d = ok.map((r) => r[`${a}_ms`]! - r.push_ms!);
    lines.push(`| ${a} - push | ${cell(rank(d, 0.5))} | ${cell(rank(d, 0.95))} | ${cell(rank(d, 1))} |`);
  }
  lines.push("", "| round | machine | create | poll3 | poll1 | push | socket open | pushed | error |", "|---:|:---|---:|---:|---:|---:|---:|:---|:---|");
  for (const r of rounds) {
    const pushed = r.pushed.map((p) => `${p.status}@${(p.ms / 1000).toFixed(1)}`).join(" ");
    lines.push(`| ${r.round} | ${r.machine ?? "-"} | ${cell(r.create_ms)} | ${cell(r.poll3_ms)} | ${cell(r.poll1_ms)} | ${cell(r.push_ms)} | ${cell(r.socket_open_ms)} | ${pushed || "-"} | ${r.error ?? ""} |`);
  }
  return `${lines.join("\n")}\n`;
}

function argValue(name: string, argv: string[]): string | undefined {
  const i = argv.indexOf(name);
  return i >= 0 ? argv[i + 1] : undefined;
}

/** Poll `cloud.machine.get` every `everyMs` until running; the ms from t0, or null past the bound or on failure. */
async function pollArm(api: Api, machine: string, t0: number, everyMs: number, stop: { done: boolean }): Promise<number | null> {
  while (!stop.done && Date.now() - t0 < ROUND_BOUND_MS) {
    const m = await api.read("cloud.machine.get", { machine }).catch(() => null);
    const row = m?.machine ?? m;
    if (row?.status === "running") return Date.now() - t0;
    if (row?.status === "failed" || row?.status === "deleted") return null;
    await sleep(everyMs);
  }
  return null;
}

/** The machine's state socket until it pushes running; the ms from t0, or null. Records every pushed status. */
function pushArm(api: Api, platform: string, machine: string, t0: number, round: Round, stop: { done: boolean }): Promise<number | null> {
  return new Promise((resolve) => {
    const url = `${platform.replace(/^http/, "ws")}/v1/cloud/machines/${machine}/state`;
    const headers: Record<string, string> = { authorization: `Bearer ${api.bearer}`, ...(api.team ? { "x-cmux-team": api.team } : {}) };
    let ws: any;
    const end = (v: number | null) => { clearTimeout(timer); clearInterval(watch); try { ws?.close(); } catch {} resolve(v); };
    const timer = setTimeout(() => end(null), Math.max(0, ROUND_BOUND_MS - (Date.now() - t0)));
    const watch = setInterval(() => { if (stop.done) end(null); }, 1000);
    try {
      ws = new (globalThis as any).WebSocket(url, { protocols: [STATE_PROTOCOL], headers });
    } catch (e) {
      round.error = `socket: ${String((e as Error).message ?? e)}`;
      return end(null);
    }
    ws.addEventListener("open", () => { round.socket_open_ms = Date.now() - t0; });
    ws.addEventListener("error", () => { round.error ??= "socket error"; end(null); });
    ws.addEventListener("close", (c: any) => { if (round.push_ms === null) round.error ??= `socket closed ${c?.code ?? ""}`; end(null); });
    ws.addEventListener("message", (m: any) => {
      let v: any;
      try { v = JSON.parse(String(m.data)); } catch { return; }
      if (v?.t === "removed" && v?.machine === machine) return end(null);
      const status = pushedStatus(v, machine);
      if (status === null) return;
      const ms = Date.now() - t0;
      if (round.pushed.at(-1)?.status !== status) round.pushed.push({ status, ms });
      if (status === "running") end(ms);
      else if (status === "failed" || status === "deleted") end(null);
    });
  });
}

async function runRound(api: Api, platform: string, tag: string, i: number, made: Set<string>, log: (s: string) => void): Promise<Round> {
  const round: Round = { round: i, machine: null, create_ms: null, poll3_ms: null, poll1_ms: null, push_ms: null, socket_open_ms: null, pushed: [], error: null };
  const t0 = Date.now();
  try {
    const v = await api.op("cloud.machine.create", { name: `${NAME_PREFIX} ${tag} ${i}`, size: MACHINE_SIZE }, `${tag}-create-${i}`);
    const machine = String(v?.machine?.id ?? "");
    if (!machine) throw new Error("cloud.machine.create answered no machine id");
    round.machine = machine;
    made.add(machine);
    round.create_ms = Date.now() - t0;
    const stop = { done: false };
    const [poll3, poll1, push] = await Promise.all([
      pollArm(api, machine, t0, 3000, stop),
      pollArm(api, machine, t0, 1000, stop),
      pushArm(api, platform, machine, t0, round, stop),
    ]);
    stop.done = true;
    Object.assign(round, { poll3_ms: poll3, poll1_ms: poll1, push_ms: push });
    log(`round ${i}: ${machine} create ${round.create_ms} ms, poll3 ${poll3}, poll1 ${poll1}, push ${push} (${round.pushed.map((p) => `${p.status}@${p.ms}`).join(" ")})`);
  } catch (e) {
    round.error = String((e as Error).message ?? e).slice(0, 300);
    log(`round ${i}: ${round.error}`);
  } finally {
    if (round.machine) {
      await api.deleteMachine(round.machine, `${tag}-delete-${i}`).then(() => made.delete(round.machine!), (e) => log(`round ${i}: delete ${round.machine} failed: ${String((e as Error).message).slice(0, 200)}`));
    }
  }
  return round;
}

async function cleanupTag(api: Api, tag: string, log: (s: string) => void): Promise<number> {
  if (!/^rpb-[a-z0-9]+$/.test(tag)) throw new Error(`--cleanup-tag ${tag}: an rpb-… tag`);
  const rows = await listAllMachines((p) => api.read("cloud.machine.list", p));
  const mine = rows.filter((m) => typeof m?.name === "string" && m.name.startsWith(`${NAME_PREFIX} ${tag} `) && m.status !== "deleted");
  let failed = 0;
  for (const m of mine) await api.deleteMachine(m.id, `${tag}-tagclean-${m.id}`).then(() => log(`cleanup-tag: ${m.id} deleted`), () => { failed++; });
  log(`cleanup-tag ${tag}: ${mine.length} machines, ${failed} failures`);
  return failed ? 1 : 0;
}

export async function main(argv = process.argv.slice(2)): Promise<number> {
  const backend = resolveBackend(argValue("--backend", argv) ?? "staging", argValue("--api", argv), argValue("--stack", argv));
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL;
  const password = process.env.CMUX_DOGFOOD_STACK_PASSWORD;
  if (!email || !password) {
    console.log("no test account (CMUX_DOGFOOD_STACK_EMAIL / CMUX_DOGFOOD_STACK_PASSWORD): nothing measured");
    return 0;
  }
  const secrets = [password];
  const log = (s: string) => console.log(scrub(s, secrets));
  const api = new Api(backend.api, argValue("--team", argv) ?? process.env.CMUX_JOURNEY_TEAM ?? undefined);
  const signed = await passwordSignIn(STACK[backend.stack], email, password);
  secrets.push(signed.access, signed.refresh);
  api.bearer = signed.access;
  await api.op("user.ensure", {}, `rpb-ensure-${randomUUID().slice(0, 8)}`);
  const cleanup = argValue("--cleanup-tag", argv);
  if (cleanup !== undefined) return cleanupTag(api, cleanup, log);

  const n = Math.max(1, Math.min(64, Number(argValue("--n", argv) ?? 16)));
  const concurrency = Math.max(1, Math.min(8, Number(argValue("--concurrency", argv) ?? 2)));
  const tag = argValue("--tag", argv) ?? `rpb-${Date.now().toString(36)}`;
  const outArg = argValue("--out", argv);
  const outDir = outArg ? path.resolve(outArg) : null;
  if (outDir) mkdirSync(outDir, { recursive: true });
  const platform = clientPlatformOrigin((await api.raw("GET", "/v1/client-config", undefined, 30_000)).body);
  const health = await api.raw("GET", "/v1/health", undefined, 30_000).catch(() => null);
  const meta = { backend: backend.name, api: backend.api, platform, tag, n, concurrency, commit: String(health?.body?.commit ?? health?.body?.version ?? "?") };
  log(`running push bench on ${backend.name}: ${n} rounds, ${concurrency} at a time, tag ${tag}, platform ${platform}`);

  const made = new Set<string>();
  const rounds: Round[] = [];
  const write = () => {
    const md = summary(rounds.sort((a, b) => a.round - b.round), meta);
    if (outDir) {
      writeFileSync(path.join(outDir, "bench.json"), `${scrub(JSON.stringify({ meta, rounds }, null, 2), secrets)}\n`);
      writeFileSync(path.join(outDir, "summary.md"), md);
    }
    return md;
  };
  const onSignal = () => {
    void Promise.all([...made].map((m) => api.deleteMachine(m, `${tag}-signal-${m}`).catch(() => {}))).finally(() => { write(); process.exit(143); });
  };
  process.on("SIGTERM", onSignal);
  process.on("SIGINT", onSignal);
  let next = 1;
  await Promise.all(Array.from({ length: concurrency }, async () => {
    while (next <= n) rounds.push(await runRound(api, platform, tag, next++, made, log));
  }));
  process.off("SIGTERM", onSignal);
  process.off("SIGINT", onSignal);
  console.log(write());
  const complete = rounds.filter((r) => !r.error && r.push_ms !== null && r.poll3_ms !== null && r.poll1_ms !== null).length;
  return complete >= Math.ceil(n * 0.75) && made.size === 0 ? 0 : 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) process.exit(await main());
