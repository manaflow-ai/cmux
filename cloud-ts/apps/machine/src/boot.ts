// Late binding for machines that start from an image. In an image the agent runs before it
// knows which machine it is: it warms its harnesses, then waits for a boot file. A machine
// made from a memory snapshot of that image wakes with the agent already warm, and the file's
// arrival is all that separates it from dialing home. The same file tells a clone of a live
// machine that it is a new machine, and a pid file lets the host park the link before a pause.

import { existsSync, mkdirSync, readFileSync, watch, writeFileSync } from "node:fs";
import { basename, dirname } from "node:path";

/** What the boot file holds (JSON). `instance` names the host instance the identity is for. */
export type Identity = {
  machineId: string;
  token: string;
  controlUrl: string;
  warm?: string;
  env?: Record<string, string>;
  instance?: string;
  t0?: number; // when the control plane asked for this machine (ms since epoch)
};

/**
 * This host's instance id, from `CLOUD_TS_INSTANCE_PROBE` (a command that prints it). Null
 * when no probe is set or it fails. A memory clone shares everything with its source except
 * this, so it is the one check that keeps a clone from dialing home as its source.
 */
export async function probeInstance(): Promise<string | null> {
  const cmd = process.env.CLOUD_TS_INSTANCE_PROBE;
  if (!cmd) return null;
  try {
    const p = Bun.spawn(cmd.split(" "), { stdout: "pipe", stderr: "ignore" });
    const timer = setTimeout(() => p.kill(), 2000);
    const out = (await new Response(p.stdout).text()).trim();
    clearTimeout(timer);
    return (await p.exited) === 0 && out ? out : null;
  } catch {
    return null;
  }
}

/** True when `id` belongs to this host: it names no instance, there is no probe, or they match. */
export async function ownsIdentity(id: Identity): Promise<boolean> {
  if (!id.instance || !process.env.CLOUD_TS_INSTANCE_PROBE) return true;
  // A probe that fails says nothing (early in a cold boot the host's metadata is not
  // reachable yet): ask again rather than take the identity or drop it on no answer.
  for (let i = 0; i < 120; i++) {
    const here = await probeInstance();
    if (here) return here === id.instance;
    await Bun.sleep(Math.min(50 * (i + 1), 500));
  }
  return false;
}

function parse(raw: string): Identity | null {
  try {
    const o = JSON.parse(raw) as Identity;
    return o && typeof o.machineId === "string" && typeof o.token === "string" && typeof o.controlUrl === "string" ? o : null;
  } catch {
    return null;
  }
}

/**
 * Calls `onFile` with the boot file's identity now (when it exists) and on every later write.
 * The file is replaced by rename, so the folder is watched, not the file. No polling.
 */
export function watchBootFile(file: string, onFile: (id: Identity, raw: string) => void) {
  const dir = dirname(file);
  const name = basename(file);
  mkdirSync(dir, { recursive: true });
  let last = "";
  const read = () => {
    if (!existsSync(file)) return;
    let raw: string;
    try {
      raw = readFileSync(file, "utf8");
    } catch {
      return;
    }
    const id = parse(raw);
    if (!id) return;
    // A rename fires more than one event; an identical file is still passed on, because a
    // rewrite of the same identity is how the host says "you are awake, dial now".
    if (raw === last && performance.now() - lastAt < 50) return;
    last = raw;
    lastAt = performance.now();
    onFile(id, raw);
  };
  let lastAt = 0;
  watch(dir, (_ev, f) => {
    if (!f || f === name) read();
  });
  read();
}

/**
 * Calls `onGap` when this process did not run for a while: the machine was paused and resumed,
 * or it is a clone waking from a memory snapshot. One timer; it compares both clocks, since a
 * resume may move either. `limitMs()` is how long a gap must be to count (shorter while parked,
 * when a resume is expected and nothing else is running).
 *
 * A gap this process spent working is not one: a long stretch of its own work (a huge listing
 * taken in, a collection of a big heap) holds the timer back just the same, and taking it for a
 * resume dropped a healthy link in the middle of a walk of a projected folder.
 */
export function watchResume(limitMs: () => number, onGap: (gapMs: number) => void, tickMs = 250, cpuMs = () => { const c = process.cpuUsage(); return (c.user + c.system) / 1000; }) {
  let wall = Date.now();
  let mono = performance.now();
  let cpu = cpuMs();
  const t = setInterval(() => {
    const w = Date.now();
    const m = performance.now();
    const c = cpuMs();
    const gap = Math.max(w - wall, m - mono) - tickMs;
    const worked = c - cpu;
    wall = w;
    mono = m;
    cpu = c;
    if (gap > limitMs() && worked < gap / 2) onGap(gap);
  }, tickMs);
  return () => clearInterval(t);
}

export function writePidFile() {
  const f = process.env.CLOUD_TS_PID_FILE;
  if (!f) return;
  try {
    mkdirSync(dirname(f), { recursive: true });
    writeFileSync(f, String(process.pid));
  } catch {}
}
