// The Task Manager page's pure rules: a column's order, the selection across samples, the PID
// column's text and whether Kill Process is on. No DOM, no host.
import type { SortKey, SortOrder, TaskManagerRow } from "./types";
import { intl } from "../../ui/intl";

const collator = intl.Collator(undefined, { numeric: true, sensitivity: "base" });

const sortByPidAsc = (a: TaskManagerRow, b: TaskManagerRow) => a.pid - b.pid;
const sortByPidDesc = (a: TaskManagerRow, b: TaskManagerRow) => b.pid - a.pid;
// No value yet sorts as zero, as the SwiftUI table did.
const sortByCpuAsc = (a: TaskManagerRow, b: TaskManagerRow) => (a.cpu ?? 0) - (b.cpu ?? 0);
const sortByCpuDesc = (a: TaskManagerRow, b: TaskManagerRow) => (b.cpu ?? 0) - (a.cpu ?? 0);
const sortByMemAsc = (a: TaskManagerRow, b: TaskManagerRow) => a.memoryBytes - b.memoryBytes;
const sortByMemDesc = (a: TaskManagerRow, b: TaskManagerRow) => b.memoryBytes - a.memoryBytes;
const sortByTaskAsc = (a: TaskManagerRow, b: TaskManagerRow) =>
  a.task === b.task ? 0 : collator.compare(a.task, b.task);
const sortByTaskDesc = (a: TaskManagerRow, b: TaskManagerRow) =>
  a.task === b.task ? 0 : collator.compare(b.task, a.task);
const sortByNameAsc = (a: TaskManagerRow, b: TaskManagerRow) =>
  a.name === b.name ? 0 : collator.compare(a.name, b.name);
const sortByNameDesc = (a: TaskManagerRow, b: TaskManagerRow) =>
  a.name === b.name ? 0 : collator.compare(b.name, a.name);

/**
 * Sorts rows by a text column (`task` or `name`) using O(N + U log U) stable counting/bucket sort
 * over collator equivalence-class ranks when values repeat heavily (e.g. many processes sharing an
 * executable name), avoiding O(N log N) ICU collator calls while keeping exact tie stability.
 */
function sortByTextColumn(
  rows: readonly TaskManagerRow[],
  field: "task" | "name",
  ascending: boolean,
): TaskManagerRow[] {
  const len = rows.length;
  if (len >= 32) {
    const maxUnique = (len * 3) >> 2;
    const unique: string[] = [];
    const seen = new Set<string>();
    let exceeded = false;
    for (let i = 0; i < len; i += 1) {
      const value = rows[i]![field];
      if (!seen.has(value)) {
        seen.add(value);
        unique.push(value);
        if (unique.length > maxUnique) {
          exceeded = true;
          break;
        }
      }
    }
    if (!exceeded) {
      if (unique.length <= 1) return rows.slice();
      unique.sort((a, b) => collator.compare(a, b));
      const ranks = new Map<string, number>();
      let maxRank = 0;
      ranks.set(unique[0]!, 0);
      for (let i = 1; i < unique.length; i += 1) {
        if (collator.compare(unique[i - 1]!, unique[i]!) !== 0) maxRank += 1;
        ranks.set(unique[i]!, maxRank);
      }
      if (maxRank === 0) return rows.slice();
      const buckets: TaskManagerRow[][] = [];
      for (let r = 0; r <= maxRank; r += 1) buckets.push([]);
      for (let i = 0; i < len; i += 1) {
        const row = rows[i]!;
        buckets[ranks.get(row[field])!]!.push(row);
      }
      const out: TaskManagerRow[] = [];
      if (ascending) {
        for (let r = 0; r <= maxRank; r += 1) {
          const bucket = buckets[r]!;
          for (let j = 0; j < bucket.length; j += 1) out.push(bucket[j]!);
        }
      } else {
        for (let r = maxRank; r >= 0; r -= 1) {
          const bucket = buckets[r]!;
          for (let j = 0; j < bucket.length; j += 1) out.push(bucket[j]!);
        }
      }
      return out;
    }
  }
  const out = rows.slice();
  if (field === "task") {
    out.sort(ascending ? sortByTaskAsc : sortByTaskDesc);
  } else {
    out.sort(ascending ? sortByNameAsc : sortByNameDesc);
  }
  return out;
}

/** `rows` in `order` (stable: equal rows keep the app's order); none keeps the app's order. */
export function sortRows(rows: readonly TaskManagerRow[], order: SortOrder | null): TaskManagerRow[] {
  if (!order || rows.length <= 1) return rows.slice();
  const asc = order.ascending;
  switch (order.key) {
    case "task":
      return sortByTextColumn(rows, "task", asc);
    case "name":
      return sortByTextColumn(rows, "name", asc);
    case "pid":
      // Equal pids on two machines tie and keep the app's order, as the SwiftUI table's did.
      return rows.slice().sort(asc ? sortByPidAsc : sortByPidDesc);
    case "cpu":
      return rows.slice().sort(asc ? sortByCpuAsc : sortByCpuDesc);
    case "memory":
      return rows.slice().sort(asc ? sortByMemAsc : sortByMemDesc);
  }
}

/** A header click: the same column flips its direction, another column sorts ascending. */
export function nextOrder(current: SortOrder | null, key: SortKey): SortOrder {
  return current?.key === key ? { key, ascending: !current.ascending } : { key, ascending: true };
}

// Every field of a row, each drawn or used to sort it: a new field fails to compile here until it is
// listed (and added to `sameRow` below), so a sample can never keep a row whose text changed.
const ROW_FIELDS: Record<keyof TaskManagerRow, true> = {
  id: true,
  host: true,
  pid: true,
  task: true,
  name: true,
  cpu: true,
  cpuText: true,
  memoryBytes: true,
  memoryText: true,
  refusal: true,
};
void ROW_FIELDS;

function sameRow(a: TaskManagerRow, b: TaskManagerRow): boolean {
  return (
    a.id === b.id &&
    a.host === b.host &&
    Object.is(a.pid, b.pid) &&
    a.task === b.task &&
    a.name === b.name &&
    Object.is(a.cpu, b.cpu) &&
    a.cpuText === b.cpuText &&
    Object.is(a.memoryBytes, b.memoryBytes) &&
    a.memoryText === b.memoryText &&
    a.refusal === b.refusal
  );
}

interface UniqueRowsStamp {
  readonly length: number;
  readonly firstId: string;
  readonly lastId: string;
}

const knownUniqueRows = new WeakMap<readonly TaskManagerRow[], UniqueRowsStamp>();

function isKnownUnique(rows: readonly TaskManagerRow[]): boolean {
  const stamp = knownUniqueRows.get(rows);
  return (
    stamp !== undefined &&
    stamp.length === rows.length &&
    stamp.firstId === rows[0]!.id &&
    stamp.lastId === rows[rows.length - 1]!.id
  );
}

function markUnique(rows: readonly TaskManagerRow[]): void {
  if (rows.length > 0) {
    knownUniqueRows.set(rows, {
      length: rows.length,
      firstId: rows[0]!.id,
      lastId: rows[rows.length - 1]!.id,
    });
  }
}

/** A new sample's rows, each one the previous sample's object when nothing in it changed, so only
 * the rows whose numbers moved draw again (a sample comes about once a second). */
export function keptRows(previous: readonly TaskManagerRow[], next: readonly TaskManagerRow[]): TaskManagerRow[] {
  const nextLen = next.length;
  if (nextLen === 0) return [];
  const prevLen = previous.length;
  if (prevLen === 0) return next.slice();

  // Fast path: when `previous` is verified unique-ID (true on every 1-second repeat tick), match
  // positionally with zero Map allocation; fall back lazily to a Map on the first order change.
  if (isKnownUnique(previous)) {
    const out: TaskManagerRow[] = [];
    let byId: Map<string, TaskManagerRow> | undefined;
    let allPositional = prevLen === nextLen;
    for (let i = 0; i < nextLen; i += 1) {
      const row = next[i]!;
      let old: TaskManagerRow | undefined;
      if (byId === undefined && i < prevLen && previous[i]!.id === row.id) {
        old = previous[i]!;
      } else {
        allPositional = false;
        if (byId === undefined) {
          byId = new Map<string, TaskManagerRow>();
          for (let j = 0; j < prevLen; j += 1) {
            const p = previous[j]!;
            byId.set(p.id, p);
          }
        }
        old = byId.get(row.id);
      }
      out.push(old !== undefined && sameRow(old, row) ? old : row);
    }
    if (allPositional) markUnique(out);
    return out;
  }

  const byId = new Map<string, TaskManagerRow>();
  for (let i = 0; i < prevLen; i += 1) {
    const row = previous[i]!;
    byId.set(row.id, row);
  }
  const prevUnique = byId.size === prevLen;
  if (prevUnique) markUnique(previous);

  const out: TaskManagerRow[] = [];
  let allPositional = prevUnique && prevLen === nextLen;
  for (let i = 0; i < nextLen; i += 1) {
    const row = next[i]!;
    const old = byId.get(row.id);
    if (allPositional && previous[i]!.id !== row.id) allPositional = false;
    out.push(old !== undefined && sameRow(old, row) ? old : row);
  }
  if (allPositional) markUnique(out);
  return out;
}

/** The selection after a new sample: kept while its process is listed, else none. */
export function keptSelection(selected: string | null, rows: readonly TaskManagerRow[]): string | null {
  if (selected === null) return null;
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.id === selected) return selected;
  }
  return null;
}

/** The PID column: the pid on this Mac, `host:pid` on another. */
export function pidText(row: TaskManagerRow): string {
  return row.host === "local" ? String(row.pid) : row.id;
}

/** The selected row, when Kill Process may end it; else null. */
export function killableRow(rows: readonly TaskManagerRow[], selected: string | null): TaskManagerRow | null {
  if (selected === null) return null;
  for (let i = 0; i < rows.length; i += 1) {
    const candidate = rows[i]!;
    if (candidate.id === selected) return candidate.refusal === null ? candidate : null;
  }
  return null;
}

/** The row `step` rows from the selected one in `rows` (the shown order); the first or last when none. */
export function steppedSelection(
  rows: readonly TaskManagerRow[],
  selected: string | null,
  step: 1 | -1,
): string | null {
  const len = rows.length;
  if (len === 0) return null;
  let index = -1;
  if (selected !== null) {
    for (let i = 0; i < len; i += 1) {
      if (rows[i]!.id === selected) {
        index = i;
        break;
      }
    }
  }
  if (index < 0) return (step > 0 ? rows[0]! : rows[len - 1]!).id;
  return rows[Math.min(len - 1, Math.max(0, index + step))]!.id;
}
