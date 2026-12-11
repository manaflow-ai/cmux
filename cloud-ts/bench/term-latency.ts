// Keystroke round-trip latency of a cloud-ts terminal: one byte typed at the client, through
// the control plane to the machine's PTY, read and written back by a process there (`cat` on
// a raw tty, so a real process wake-up is in the path), and back to the client. Every sample
// is checked: the byte that comes back must be the byte that was typed.
//
//   bun bench/term-latency.ts [-n 2000]      local driver; writes bench/results/term-latency-local.json
//
// Two paths are measured: the binary stream frames terminals use, and the JSON+base64 `term.*`
// ops of the core protocol, for comparison.

import { rmSync } from "node:fs";
import { StreamClient, TermSession } from "../packages/client/src/streams.ts";

export type Dist = { p50: number; p95: number; p99: number; mean: number; max: number };

function dist(ms: number[]): Dist {
  const s = [...ms].sort((a, b) => a - b);
  const r = (x: number) => Math.round(x * 1000) / 1000;
  const q = (p: number) => r(s[Math.min(s.length - 1, Math.floor(p * s.length))]!);
  return { p50: q(0.5), p95: q(0.95), p99: q(0.99), mean: r(s.reduce((a, b) => a + b, 0) / s.length), max: q(1) };
}

// The marker is split in the command text, so a shell echoing the typed command does not look ready.
const ECHO = "stty raw -echo; printf ECHO-%s READY; exec cat";
const WARMUP = 30;

/** Type `n` keys one after another, each after the previous one's echo; returns each round trip in ms. */
async function measure(n: number, type: (key: string) => void, onOutput: (cb: (text: string) => void) => void): Promise<number[]> {
  let buf = "";
  let wake: (() => void) | null = null;
  onOutput((text) => {
    buf += text;
    wake?.();
  });
  const echo = async (key: string, ms: number): Promise<boolean> => {
    buf = "";
    const end = performance.now() + ms;
    type(key);
    while (buf.length < key.length) {
      const left = end - performance.now();
      if (left <= 0) return false;
      await Promise.race([new Promise<void>((res) => (wake = res)), Bun.sleep(left)]);
    }
    return buf === key;
  };
  // The echo process says when it owns the tty; before that the tty itself (or a shell) would echo.
  for (const end = performance.now() + 20_000; !buf.includes("ECHO-READY"); ) {
    if (performance.now() > end) throw new Error("the echo process never came up");
    await Promise.race([new Promise<void>((res) => (wake = res)), Bun.sleep(100)]);
  }
  await Bun.sleep(50);
  const out: number[] = [];
  for (let i = 0; i < n + WARMUP; i++) {
    const key = String.fromCharCode(97 + (i % 26));
    const t = performance.now();
    if (!(await echo(key, 5000))) throw new Error(`key ${i}: typed ${JSON.stringify(key)}, got ${JSON.stringify(buf)}`);
    if (i >= WARMUP) out.push(performance.now() - t);
  }
  return out;
}

async function binary(baseUrl: string, machineId: string, n: number): Promise<number[]> {
  const client = new StreamClient({ baseUrl });
  const dec = new TextDecoder();
  let sink: (text: string) => void = () => {};
  const s = new TermSession(
    client,
    { machineId, termId: `bench-${Date.now()}`, cols: 80, rows: 24, create: { cmd: ["/bin/sh", "-c", ECHO] } },
    {
      data(b, done) {
        done();
        sink(dec.decode(b));
      },
    },
  );
  const out = await measure(n, (k) => s.write(k), (cb) => (sink = cb));
  await s.kill().catch(() => {});
  client.close();
  return out;
}

async function json(baseUrl: string, machineId: string, n: number): Promise<number[]> {
  const ws = new WebSocket(`${baseUrl.replace(/^http/, "ws")}/v1/live`);
  await new Promise((res) => (ws.onopen = res));
  const termId = `bench-json-${Date.now()}`;
  let sink: (text: string) => void = () => {};
  ws.onmessage = (e) => {
    if (typeof e.data !== "string" || !e.data.includes('"term.data"')) return;
    sink(atob((JSON.parse(e.data) as { data: string }).data));
  };
  const input = (s: string) => ws.send(JSON.stringify({ op: "term.input", termId, data: btoa(s) }));
  ws.send(JSON.stringify({ op: "term.open", machineId, termId, cols: 80, rows: 24 }));
  // The core op always starts a login shell: replace it with the same echo process.
  await Bun.sleep(300);
  input(`exec /bin/sh -c '${ECHO}'\n`);
  const out = await measure(n, input, (cb) => (sink = cb));
  ws.send(JSON.stringify({ op: "term.close", termId }));
  ws.close();
  return out;
}

export async function keystrokeLatency(baseUrl: string, machineId: string, n: number) {
  const b = await binary(baseUrl, machineId, n);
  const j = await json(baseUrl, machineId, n);
  return { n, binary: dist(b), json: dist(j) };
}

/** Bulk output (a build log, `cat` of a big file): time for `bytes` of PTY output to reach the client. */
export async function bulkThroughput(baseUrl: string, machineId: string, bytes = 32 << 20) {
  const cmd = `stty -echo; head -c ${bytes} /dev/zero | tr '\\0' x`;
  const rate = (ms: number, frames: number) => ({ ms: Math.round(ms), mibPerSec: Math.round((bytes / (1 << 20) / ms) * 1000), frames });

  const client = new StreamClient({ baseUrl });
  let got = 0;
  let frames = 0;
  let fin!: () => void;
  let all = new Promise<void>((res) => (fin = res));
  let t0 = performance.now();
  const s = new TermSession(
    client,
    { machineId, termId: `bulk-${Date.now()}`, cols: 80, rows: 24, create: { cmd: ["/bin/sh", "-c", `${cmd}; sleep 5`] } },
    {
      data(b, done) {
        done();
        frames++;
        if ((got += b.length) >= bytes) fin();
      },
    },
  );
  await all;
  const binary = rate(performance.now() - t0, frames);
  await s.kill().catch(() => {});
  client.close();

  const ws = new WebSocket(`${baseUrl.replace(/^http/, "ws")}/v1/live`);
  await new Promise((res) => (ws.onopen = res));
  const termId = `bulk-json-${Date.now()}`;
  got = frames = 0;
  all = new Promise<void>((res) => (fin = res));
  let counting = false;
  ws.onmessage = (e) => {
    if (!counting || typeof e.data !== "string" || !e.data.includes('"term.data"')) return;
    frames++;
    if ((got += atob((JSON.parse(e.data) as { data: string }).data).length) >= bytes) fin();
  };
  ws.send(JSON.stringify({ op: "term.open", machineId, termId, cols: 80, rows: 24 }));
  await Bun.sleep(1500); // the login shell's own startup output
  counting = true;
  t0 = performance.now();
  ws.send(JSON.stringify({ op: "term.input", termId, data: btoa(`${cmd}\n`) }));
  await all;
  const json = rate(performance.now() - t0, frames);
  ws.send(JSON.stringify({ op: "term.close", termId }));
  ws.close();
  return { bytes, binary, json };
}

if (import.meta.main) {
  const { start } = await import("../server/control/src/main.ts");
  const at = process.argv.indexOf("-n");
  const n = at > 0 ? Number(process.argv[at + 1]) : 2000;
  const dataDir = `/tmp/cloud-ts-bench-term-${process.pid}`;
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const m = await app.control.createMachine({ size: "sm" });
  await app.control.waitLink(m.id);
  const r = await keystrokeLatency(app.url, m.id, n);
  const bulk = await bulkThroughput(app.url, m.id);
  const result = {
    at: new Date().toISOString(),
    driver: "local",
    unit: "ms",
    path: "client -> control -> machine PTY (cat, raw tty) -> control -> client",
    keystroke: r,
    bulk,
  };
  console.log(JSON.stringify(result, null, 2));
  await Bun.write(new URL("./results/term-latency-local.json", import.meta.url), `${JSON.stringify(result, null, 2)}\n`);
  app.stop();
  rmSync(dataDir, { recursive: true, force: true });
  process.exit(0);
}
