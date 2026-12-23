// The ops of one change in calls the app reads one at a time, so that a long list never holds either side up.
import type { MetalOp, MetalRow } from "./schema";

/** Sent in one call, about. */
const PART_BYTES = 64 * 1024;

/** About how long `value` is once written out. */
function weigh(value: unknown): number {
  if (typeof value === "string") return value.length + 3;
  if (typeof value !== "object" || value === null) return 5;
  let sum = 2;
  if (Array.isArray(value)) for (const item of value) sum += weigh(item);
  else for (const key in value) sum += key.length + 3 + weigh((value as Record<string, unknown>)[key]);
  return sum;
}

const size = (row: MetalRow) =>
  80 +
  (row.text?.length ?? 0) +
  (row.label?.length ?? 0) +
  (row.pictures ? weigh(row.pictures) : 0) +
  (row.md ? weigh(row.md) : 0);

const sizeOf = (op: Exclude<MetalOp, { op: "splice" }>) => 80 + (op.op === "md" ? weigh(op.md) : op.add.length);

/** `ops` in calls of about PART_BYTES each, a long splice cut into ones that follow each other. */
export function split(ops: readonly MetalOp[]): MetalOp[][] {
  const parts: MetalOp[][] = [[]];
  let bytes = 0;
  const room = (more: number) => {
    if (bytes > 0 && bytes + more > PART_BYTES) {
      parts.push([]);
      bytes = 0;
    }
    bytes += more;
  };
  for (const op of ops) {
    if (op.op !== "splice") {
      room(sizeOf(op));
      parts.at(-1)!.push(op);
      continue;
    }
    let rows: MetalRow[] = [];
    let { at, remove } = op;
    let run = 0;
    for (const row of op.rows) {
      const more = size(row);
      if (rows.length && bytes + run + more > PART_BYTES) {
        room(run);
        parts.at(-1)!.push({ op: "splice", at, remove, rows });
        at += rows.length;
        remove = 0;
        rows = [];
        run = 0;
        room(PART_BYTES);
        bytes = 0;
      }
      rows.push(row);
      run += more;
    }
    room(run + 80);
    parts.at(-1)!.push({ op: "splice", at, remove, rows });
  }
  return parts;
}
