// Replays a sync motion stream (schemas/sync-motion/streams.json) as one synced client sees it.
import type { SyncRow } from "./syncMotion";

export type SyncStreamOp =
  | { op: "rename"; id: string; title: string }
  | { op: "move"; id: string; before: string | null }
  | { op: "insert"; id: string; title: string; before: string | null }
  | { op: "remove"; id: string }
  | { op: "snapshot"; rows: SyncRow[] };

export type SyncStreamEvent = SyncStreamOp & { at: number; client: string; origin: "local" | "remote" };

export type SyncStream = { name: string; note: string; events: SyncStreamEvent[] };

export type SyncClient = { id: string; device_kind: string; device_name: string };

export type SyncStreamFile = {
  version: number;
  clients: SyncClient[];
  initial: SyncRow[];
  streams: SyncStream[];
};

function place(rows: readonly SyncRow[], row: SyncRow, before: string | null): SyncRow[] {
  const n = rows.length;
  const rowId = row.id;
  let removed = 0;
  let beforeIdx = -1;
  for (let i = 0; i < n; i += 1) {
    const id = rows[i]!.id;
    if (id === rowId) {
      removed += 1;
    } else if (before !== null && beforeIdx === -1 && id === before) {
      beforeIdx = i;
    }
  }
  const out: SyncRow[] = [];
  out.length = n - removed + 1;
  let write = 0;
  for (let i = 0; i < n; i += 1) {
    if (i === beforeIdx) out[write++] = row;
    const item = rows[i]!;
    if (item.id !== rowId) out[write++] = item;
  }
  if (beforeIdx === -1) out[write] = row;
  return out;
}

function placeInPlace(rows: SyncRow[], row: SyncRow, before: string | null): void {
  const n = rows.length;
  const rowId = row.id;
  let existingIdx = -1;
  let existingCount = 0;
  let beforeIdx = -1;
  for (let i = 0; i < n; i += 1) {
    const id = rows[i]!.id;
    if (id === rowId) {
      if (existingIdx === -1) existingIdx = i;
      existingCount += 1;
    } else if (before !== null && beforeIdx === -1 && id === before) {
      beforeIdx = i;
    }
  }
  if (existingCount === 0) {
    if (beforeIdx === -1) rows.push(row);
    else rows.splice(beforeIdx, 0, row);
    return;
  }
  if (existingCount === 1) {
    const target = beforeIdx === -1 ? n - 1 : beforeIdx > existingIdx ? beforeIdx - 1 : beforeIdx;
    if (target === existingIdx) {
      rows[existingIdx] = row;
      return;
    }
    if (target > existingIdx) {
      for (let i = existingIdx; i < target; i += 1) rows[i] = rows[i + 1]!;
    } else {
      for (let i = existingIdx; i > target; i -= 1) rows[i] = rows[i - 1]!;
    }
    rows[target] = row;
    return;
  }
  let write = 0;
  let beforePos = -1;
  for (let i = 0; i < n; i += 1) {
    const item = rows[i]!;
    if (item.id === rowId) continue;
    if (i === beforeIdx) beforePos = write;
    rows[write++] = item;
  }
  rows.length = write;
  if (beforePos === -1) rows.push(row);
  else rows.splice(beforePos, 0, row);
}

function moveInPlace(rows: SyncRow[], rowId: string, before: string | null): void {
  const n = rows.length;
  let existingIdx = -1;
  let existingCount = 0;
  let beforeIdx = -1;
  for (let i = 0; i < n; i += 1) {
    const id = rows[i]!.id;
    if (id === rowId) {
      if (existingIdx === -1) existingIdx = i;
      existingCount += 1;
    } else if (before !== null && beforeIdx === -1 && id === before) {
      beforeIdx = i;
    }
  }
  if (existingCount === 0) return;
  const row = rows[existingIdx]!;
  if (existingCount === 1) {
    const target = beforeIdx === -1 ? n - 1 : beforeIdx > existingIdx ? beforeIdx - 1 : beforeIdx;
    if (target === existingIdx) return;
    if (target > existingIdx) {
      for (let i = existingIdx; i < target; i += 1) rows[i] = rows[i + 1]!;
    } else {
      for (let i = existingIdx; i > target; i -= 1) rows[i] = rows[i - 1]!;
    }
    rows[target] = row;
    return;
  }
  let write = 0;
  let beforePos = -1;
  for (let i = 0; i < n; i += 1) {
    const item = rows[i]!;
    if (item.id === rowId) continue;
    if (i === beforeIdx) beforePos = write;
    rows[write++] = item;
  }
  rows.length = write;
  if (beforePos === -1) rows.push(row);
  else rows.splice(beforePos, 0, row);
}

/** The rows after `op`. Ops on an unknown id change nothing (the owner already refused them). */
export function applySyncOp(rows: readonly SyncRow[], op: SyncStreamOp): SyncRow[] {
  switch (op.op) {
    case "snapshot": {
      const src = op.rows;
      const out: SyncRow[] = [];
      out.length = src.length;
      for (let i = 0; i < src.length; i += 1) out[i] = { ...src[i]! };
      return out;
    }
    case "rename": {
      const n = rows.length;
      const out: SyncRow[] = [];
      out.length = n;
      for (let i = 0; i < n; i += 1) {
        const row = rows[i]!;
        out[i] = row.id === op.id ? { ...row, title: op.title } : row;
      }
      return out;
    }
    case "move": {
      let row: SyncRow | undefined;
      for (let i = 0; i < rows.length; i += 1) {
        if (rows[i]!.id === op.id) {
          row = rows[i]!;
          break;
        }
      }
      return row ? place(rows, row, op.before) : rows.slice();
    }
    case "insert":
      return place(rows, { id: op.id, title: op.title }, op.before);
    case "remove": {
      const out: SyncRow[] = [];
      for (let i = 0; i < rows.length; i += 1) {
        const row = rows[i]!;
        if (row.id !== op.id) out.push(row);
      }
      return out;
    }
  }
}

/**
 * One applied batch for one client: the events that arrived in the same frame, folded. `snapshot`
 * when any event in it replaced the state; `direct` when every event in it was this client's own.
 */
export type SyncBatch = { rows: SyncRow[]; snapshot: boolean; direct: boolean };

export function foldBatch(rows: readonly SyncRow[], events: readonly SyncStreamEvent[], client: string): SyncBatch {
  const eventCount = events.length;
  let snapshot = false;
  let lastSnapshot = -1;
  let direct = eventCount > 0;
  for (let i = 0; i < eventCount; i += 1) {
    const event = events[i]!;
    if (event.op === "snapshot") {
      snapshot = true;
      lastSnapshot = i;
    }
    if (direct && event.client !== client) direct = false;
  }
  let next: SyncRow[];
  let start = 0;
  if (lastSnapshot >= 0) {
    const src = (events[lastSnapshot] as { op: "snapshot"; rows: SyncRow[] }).rows;
    next = [];
    next.length = src.length;
    for (let i = 0; i < src.length; i += 1) next[i] = { ...src[i]! };
    start = lastSnapshot + 1;
  } else {
    next = rows.slice();
  }
  for (let i = start; i < eventCount; i += 1) {
    const event = events[i]!;
    switch (event.op) {
      case "rename":
        for (let j = 0; j < next.length; j += 1) {
          const row = next[j]!;
          if (row.id === event.id) next[j] = { ...row, title: event.title };
        }
        break;
      case "move":
        moveInPlace(next, event.id, event.before);
        break;
      case "insert":
        placeInPlace(next, { id: event.id, title: event.title }, event.before);
        break;
      case "remove": {
        let write = 0;
        for (let j = 0; j < next.length; j += 1) {
          const row = next[j]!;
          if (row.id !== event.id) next[write++] = row;
        }
        next.length = write;
        break;
      }
    }
  }
  return { rows: next, snapshot, direct };
}
