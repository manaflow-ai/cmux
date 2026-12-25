// Late binding for machines that start from an image. In an image the agent runs before it
// knows which machine it is: it warms its harnesses, then waits for a boot file. A machine
// made from a memory snapshot of that image wakes with the agent already warm, and the file's
// arrival is all that separates it from dialing home. The same file tells a clone of a live
// machine that it is a new machine, and a pid file lets the host park the link before a pause.

import { existsSync, mkdirSync, readFileSync, statSync, watch, writeFileSync } from "node:fs";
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
 * resume may move either (`monoGapMs`: how far the clock moved that nobody can set). `limitMs()` is how long a gap must be to count (shorter while parked,
 * when a resume is expected and nothing else is running).
 *
 * A gap this process spent working is not one: a long stretch of its own work (a huge listing
 * taken in, a collection of a big heap) holds the timer back just the same, and taking it for a
 * resume dropped a healthy link in the middle of a walk of a projected folder.
 */
export function watchResume(
  limitMs: () => number,
  onGap: (gapMs: number, monoGapMs: number) => void,
  tickMs: number | (() => number) = 250,
  cpuMs = () => {
    const c = process.cpuUsage();
    return (c.user + c.system) / 1000;
  },
) {
  // The tick may change between ticks (shorter while parked, when a resume is what comes next and the 250 ms
  // default would be up to a quarter second of the wake's wait), so each timer is set for the tick it then uses.
  const tickOf = typeof tickMs === "function" ? tickMs : () => tickMs;
  let wall = Date.now();
  let mono = performance.now();
  let cpu = cpuMs();
  let stopped = false;
  let t: ReturnType<typeof setTimeout>;
  const arm = (tick: number) => {
    t = setTimeout(() => {
      const w = Date.now();
      const m = performance.now();
      const c = cpuMs();
      const monoGap = m - mono - tick;
      const gap = Math.max(w - wall - tick, monoGap);
      const worked = c - cpu;
      wall = w;
      mono = m;
      cpu = c;
      if (gap > limitMs() && worked < gap / 2) onGap(gap, monoGap);
      if (!stopped) arm(tickOf());
    }, tick);
  };
  arm(tickOf());
  return () => {
    stopped = true;
    clearTimeout(t);
  };
}

/**
 * The platform's pausing mark: root writes it just before it asks the provider to pause this machine (its
 * modification time is when the pause was asked for). A provider that wakes a paused machine on any inbound
 * packet wakes it for whatever the control plane sends on a link left open (a ping, an answer to a question
 * asked just before the freeze), the platform pauses it again, and the wake a person then asks for meets that
 * second pause: minutes, where a quiet machine wakes in seconds. So the link is closed when the mark is written.
 */
export const PAUSING_MARK = "/run/cmux-pausing";
/** A mark older than this when it is first seen is a pause that has come and gone (or never came), not one to close for. */
export const PAUSING_FRESH_MS = 2_000;

/**
 * Says, for each reading of the mark's time, whether it is a pause asked for since the last one acted on.
 * `first` is the mark as it was when the watch began: a mark from before this process is no pause of its.
 */
export function pauseMarkWatch(first: number | null, freshMs = PAUSING_FRESH_MS) {
  let seen = first;
  return (mark: number | null, now: number): boolean => {
    if (mark === null || (seen !== null && mark <= seen)) return false;
    seen = mark;
    return now - mark <= freshMs;
  };
}

/** Calls `onPause` when the platform marks a pause as coming. The directory is watched and the mark read often: the freeze follows within a moment. */
export function watchPausingMark(onPause: () => void, path = process.env.CLOUD_TS_PAUSING_MARK || PAUSING_MARK, tickMs = 100) {
  const at = () => {
    try {
      return statSync(path).mtimeMs;
    } catch {
      return null;
    }
  };
  const fresh = pauseMarkWatch(at());
  const look = () => {
    if (fresh(at(), Date.now())) onPause();
  };
  const t = setInterval(look, tickMs);
  let w: ReturnType<typeof watch> | undefined;
  try {
    w = watch(dirname(path), (_e, name) => {
      if (!name || name === basename(path)) look();
    });
    w.on("error", () => {});
  } catch {}
  return () => {
    clearInterval(t);
    w?.close();
  };
}

export function writePidFile() {
  const f = process.env.CLOUD_TS_PID_FILE;
  if (!f) return;
  try {
    mkdirSync(dirname(f), { recursive: true });
    writeFileSync(f, String(process.pid));
  } catch {}
}
