import { rmSync } from "node:fs";
import { startEdge } from "./stack.ts";

// Cold-start numbers for the control plane itself, in the local edge simulator. Client-side
// wall time for one request over loopback, so it includes the Worker hop and the object:
//   cold   first request ever to a team: the object is created, its tables made, Control built
//   warm   the same object, in memory
//   wake   first request after the object's memory was dropped (hibernation), with N threads
//          to load back from SQLite
// Usage: bun scripts/bench.ts [--teams 20] [--threads 0,200,1000]

const arg = (k: string, d: string) => {
  const i = process.argv.indexOf(`--${k}`);
  return i > 0 ? process.argv[i + 1]! : d;
};
const nTeams = Number(arg("teams", "20"));
const sizes = arg("threads", "0,200,1000").split(",").map(Number);
const HIBERNATE_MS = 10_000;

const dataDir = `/tmp/cloud-ts-edge-bench-${process.pid}`;
const stack = await startEdge({ dataDir, quiet: true, noDriver: true, vars: { CLOUD_TS_DEV_TEAMS: "1", CLOUD_TS_IDLE_PAUSE_MS: "300000" } });
const run = Date.now().toString(36);

const timed = async <T>(f: () => Promise<T>): Promise<[number, T]> => {
  const t = performance.now();
  const v = await f();
  return [performance.now() - t, v];
};
const get = (team: string, path: string) =>
  fetch(`${stack.url}${path}`, { headers: { "x-cloud-ts-dev-team": team } }).then(async (r) => {
    if (!r.ok) throw new Error(`${path}: ${r.status}`);
    return r.json() as Promise<Record<string, unknown>>;
  });
const stats = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  const q = (p: number) => s[Math.min(s.length - 1, Math.floor(p * s.length))]!;
  return { n: s.length, p50: +q(0.5).toFixed(2), p95: +q(0.95).toFixed(2), max: +s.at(-1)!.toFixed(2) };
};

const out: Record<string, unknown> = {};
try {
  await get(`${run}-prime`, "/v1/threads"); // the Worker isolate and the object class are loaded
  const health: number[] = [];
  for (let i = 0; i < 50; i++) health.push((await timed(() => fetch(`${stack.url}/v1/health`).then((r) => r.text())))[0]);
  out.worker_only_health = stats(health);

  const cold: number[] = [];
  for (let i = 0; i < nTeams; i++) cold.push((await timed(() => get(`${run}-c${i}`, "/v1/threads")))[0]);
  out.cold_new_team = stats(cold);

  const warm: number[] = [];
  for (let i = 0; i < 100; i++) warm.push((await timed(() => get(`${run}-c0`, "/v1/threads")))[0]);
  out.warm = stats(warm);

  // Seed teams with N threads (no driver: each start fails at once, leaving a thread and two events).
  for (const n of sizes) {
    const team = `${run}-w${n}`;
    for (let i = 0; i < n; i += 50)
      await Promise.all(
        Array.from({ length: Math.min(50, n - i) }, () =>
          fetch(`${stack.url}/v1/threads`, { method: "POST", headers: { "x-cloud-ts-dev-team": team }, body: JSON.stringify({ prompt: "seed", agent: "echo" }) }).then((r) => r.text()),
        ),
      );
  }
  const rounds = 3;
  const wake: Record<number, { http: number[]; build: number[]; ws: number[] }> = {};
  for (const n of sizes) wake[n] = { http: [], build: [], ws: [] };
  for (let r = 0; r < rounds; r++) {
    const before: Record<number, unknown> = {};
    for (const n of sizes) before[n] = (await get(`${run}-w${n}`, "/v1/edge/status")).instance;
    await Bun.sleep(HIBERNATE_MS + 2000);
    for (const n of sizes) {
      const team = `${run}-w${n}`;
      const [ms] = await timed(() => get(team, "/v1/threads"));
      const st = await get(team, "/v1/edge/status");
      if (st.instance === before[n]) throw new Error(`team ${team} did not hibernate`);
      wake[n]!.http.push(ms);
      wake[n]!.build.push(st.buildMs as number);
    }
    // The same wake-up through a live socket: connect, subscribe to everything plus one thread, get its snapshot.
    await Bun.sleep(HIBERNATE_MS + 2000);
    for (const n of sizes) {
      if (!n) continue;
      const team = `${run}-w${n}`;
      const [ms] = await timed(
        () =>
          new Promise<void>((res, rej) => {
            const ws = new WebSocket(`${stack.url.replace("http", "ws")}/v1/live?team=${team}`);
            ws.onerror = () => rej(new Error("ws failed"));
            ws.onopen = async () => {
              const threads = ((await get(team, "/v1/threads")).threads as { id: string }[]) ?? [];
              ws.send(JSON.stringify({ op: "sub", threadId: threads[0]!.id }));
            };
            ws.onmessage = (e) => {
              if ((JSON.parse(String(e.data)) as { op: string }).op === "snapshot") {
                ws.close();
                res();
              }
            };
          }),
      );
      wake[n]!.ws.push(ms);
    }
  }
  for (const n of sizes)
    out[`wake_${n}_threads`] = { http: stats(wake[n]!.http), object_build_ms: stats(wake[n]!.build), ...(n ? { ws_connect_list_sub_snapshot: stats(wake[n]!.ws) } : {}) };
  console.log(JSON.stringify(out, null, 2));
} finally {
  await stack.stop();
  rmSync(dataDir, { recursive: true, force: true });
}
