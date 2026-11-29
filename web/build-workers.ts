// How many workers `next build` may start for page data and static generation.
//
// Next starts one worker per CPU but one (os.cpus().length - 1). Each takes about 0.65 GiB while it
// generates this app's ~4,200 pages (15 workers peaked at 10.2 GiB on a 16-core host, 2026-11-29).
// A cmux-linux CI slot caps memory at 14 GiB (cgroup memory.max) on hosts with more cores than that
// budget holds, so the kernel SIGKILLed the build worker in web-instant-navigation
// (runs 46199718366 and 46215482993: "Next.js build worker exited with code: null and signal: SIGKILL").
// Under a cgroup memory cap the count fits the cap; with no cap (a laptop, Vercel) Next's own default stays.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const GIB = 1024 ** 3;
// Room for the build's main process and whatever else shares the slot (bun, Playwright).
export const RESERVED_BYTES = 2 * GIB;
// Each worker's budget: the measured 0.65 GiB plus headroom for page growth.
export const BYTES_PER_WORKER = 1 * GIB;

/** Worker count for a memory cap in bytes (null: no cap) and a CPU count; undefined keeps Next's default. */
export function buildWorkerCount(memoryMaxBytes: number | null, cpuCount: number): number | undefined {
  if (memoryMaxBytes === null) return undefined;
  const nextDefault = Math.max(1, cpuCount - 1);
  const fits = Math.max(1, Math.floor((memoryMaxBytes - RESERVED_BYTES) / BYTES_PER_WORKER));
  return fits < nextDefault ? fits : undefined;
}

/** Parse one cgroup v2 memory.max value: "max" or bytes. */
export function parseMemoryMax(text: string): number | null {
  const value = text.trim();
  if (value === "" || value === "max") return null;
  const bytes = Number(value);
  return Number.isFinite(bytes) && bytes > 0 ? bytes : null;
}

/** The tightest memory.max from this process's cgroup v2 up to the root; null when none is set or readable. */
export function cgroupMemoryMax(root = "/sys/fs/cgroup", selfCgroup = "/proc/self/cgroup"): number | null {
  let relative: string;
  try {
    const line = fs.readFileSync(selfCgroup, "utf8").split("\n").find((l) => l.startsWith("0::"));
    if (!line) return null;
    relative = line.slice(3).trim();
  } catch {
    return null;
  }
  let tightest: number | null = null;
  for (let dir = path.join(root, relative); dir.startsWith(root); dir = path.dirname(dir)) {
    try {
      const limit = parseMemoryMax(fs.readFileSync(path.join(dir, "memory.max"), "utf8"));
      if (limit !== null && (tightest === null || limit < tightest)) tightest = limit;
    } catch {
      // The root cgroup has no memory.max; an unreadable level sets no limit.
    }
    if (dir === root) break;
  }
  return tightest;
}

export function nextBuildWorkers(): number | undefined {
  return buildWorkerCount(cgroupMemoryMax(), os.cpus().length);
}
