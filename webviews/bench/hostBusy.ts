// l10n-allow-file: bench numbers, not shipped UI.
// What else the bench's machine was doing while a round ran (bench/first-load-after-restart.bench.ts): a fleet Linux
// VM packs several light jobs, and a restart measured beside another job's build reads 150 to 330 ms slower from the
// first paint on, a whole arm at a time. Each round is preceded by one reading, taken while the bench itself idles:
// the cores other processes kept busy (/proc/stat), the share the hypervisor took (steal) and how long a fixed
// integer loop took here. (bench/hostLoad.ts is the web UI suite's contention factor for one process; this is the
// whole machine, per round.) Leo, leo-workspace#6281: "Give before/after numbers from one harness."
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";

export type CpuTicks = { busy: number; steal: number; total: number };

/// The first line of /proc/stat (`cpu user nice system idle iowait irq softirq steal ...`) as ticks (pure). Null
/// when the text has no such line (not Linux).
export function parseCpuTicks(stat: string): CpuTicks | null {
  const line = stat.split("\n").find((one) => /^cpu\s/.test(one));
  if (!line) return null;
  const n = line.trim().split(/\s+/).slice(1).map(Number);
  if (n.length < 8 || n.some((v) => !Number.isFinite(v))) return null;
  const [user, nice, system, idle, iowait, irq, softirq, steal] = n as [
    number,
    number,
    number,
    number,
    number,
    number,
    number,
    number,
  ];
  const total = user + nice + system + idle + iowait + irq + softirq + steal;
  return { busy: total - idle - iowait, steal, total };
}

/// Between two readings: the cores kept busy, and the percent of all CPU time the hypervisor took (pure).
export function busyBetween(before: CpuTicks, after: CpuTicks, cores: number): { busyCores: number; stealPct: number } {
  const total = after.total - before.total;
  if (total <= 0) return { busyCores: 0, stealPct: 0 };
  return {
    busyCores: ((after.busy - before.busy) / total) * cores,
    stealPct: ((after.steal - before.steal) / total) * 100,
  };
}

/// A fixed integer loop, in ms: the same work every call, so a longer time is a slower or shared core.
export function spinMs(steps = 20_000_000): number {
  const start = performance.now();
  let x = 1;
  for (let i = 0; i < steps; i += 1) x = (Math.imul(x, 1664525) + 1013904223) | 0;
  if (x === Number.MIN_SAFE_INTEGER) throw new Error("unreachable");
  return performance.now() - start;
}

export type HostLoad = { busyCores: number | null; stealPct: number | null; spinMs: number };

const readTicks = (): CpuTicks | null => {
  try {
    return parseCpuTicks(fs.readFileSync("/proc/stat", "utf8"));
  } catch {
    return null;
  }
};

/// One reading: WINDOW_MS of this process doing nothing (so busy cores are other processes'), then the spin.
export async function readHostLoad(windowMs = 250): Promise<HostLoad> {
  const before = readTicks();
  await new Promise((resolve) => setTimeout(resolve, windowMs));
  const after = readTicks();
  const between = before && after ? busyBetween(before, after, os.cpus().length) : null;
  return { busyCores: between?.busyCores ?? null, stealPct: between?.stealPct ?? null, spinMs: spinMs() };
}

/// A round is loaded when other processes kept a quarter of the machine's cores or more busy just before it. Measured
/// on a 32-core fleet VM beside Swift builds (job 34275743f687ab219ceacbd4, same code every arm): first content read
/// 120 to 137 ms with 1 to 6 cores busy, 147 at 11, 199 at 16 and 226 to 332 at 24 to 32. The spin is printed but
/// is no part of the rule: it read 19.6 to 25.3 ms across all of those, one thread still finding a core.
export const LOADED_BUSY_SHARE = 0.25;

/// How many of READINGS were loaded on a machine of CORES cores (pure). A reading with no busy count (not Linux) is not.
export function loadedRounds(readings: readonly HostLoad[], cores: number): number {
  return readings.filter((one) => one.busyCores !== null && one.busyCores >= cores * LOADED_BUSY_SHARE).length;
}
