import type { StartMarks, ThreadInfo } from "@cloud-ts/protocol";

/**
 * How fast chats started, by start path (pool, warm, resume, cold), from the marks each thread keeps in its
 * persisted record (`ThreadInfo.marks`, written on every mark by `store.putThread`). These are real starts people
 * made, not a synthetic probe: NOW reads the resume path's `machine_ready` p95 as the wake of a paused machine
 * (RFD 0167 row 3, goal competitive-agent-computer-beyond).
 */
export const START_MARKS = ["machine_claimed", "machine_ready", "session_ready", "first_text", "turn_end"] as const;
type Mark = (typeof START_MARKS)[number];
type Path = NonNullable<StartMarks["path"]>;

export type MarkStats = { n: number; p50_ms: number; p95_ms: number; max_ms: number };
export type PathStats = { starts: number; marks: Partial<Record<Mark, MarkStats>> };
export type StartStats = { since: number; until: number; threads: number; paths: Partial<Record<Path, PathStats>> };

/** Nearest-rank percentile of sorted values. */
const pct = (sorted: number[], q: number) => sorted[Math.max(0, Math.ceil(sorted.length * q) - 1)]!;

export function startStats(threads: Iterable<ThreadInfo>, since: number, until = Date.now()): StartStats {
  const by = new Map<Path, { starts: number; vals: Map<Mark, number[]> }>();
  let count = 0;
  for (const t of threads) {
    if (t.createdAt < since || t.createdAt > until) continue;
    count++;
    const path = t.marks?.path;
    if (!path) continue;
    let row = by.get(path);
    if (!row) by.set(path, (row = { starts: 0, vals: new Map() }));
    row.starts++;
    for (const k of START_MARKS) {
      const v = t.marks[k];
      if (typeof v !== "number" || !Number.isFinite(v) || v < 0) continue;
      const list = row.vals.get(k) ?? [];
      list.push(v);
      row.vals.set(k, list);
    }
  }
  const paths: StartStats["paths"] = {};
  for (const [path, row] of by) {
    const marks: PathStats["marks"] = {};
    for (const [k, list] of row.vals) {
      list.sort((a, b) => a - b);
      marks[k] = { n: list.length, p50_ms: pct(list, 0.5), p95_ms: pct(list, 0.95), max_ms: list[list.length - 1]! };
    }
    paths[path] = { starts: row.starts, marks };
  }
  return { since, until, threads: count, paths };
}
