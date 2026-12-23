// The drawn rows as one ordered list, and the ops that bring the app's copy of it along. A change costs the
// rows it replaces and nothing else, so a streamed chunk costs the same however long the chat is.
import { diffRows } from "./diffRows";
import type { MetalOp, MetalRow } from "./schema";

/** `count` rows from `at` become `rows`. */
export type Change = { at: number; count: number; rows: readonly MetalRow[] };

/** Items put in place this many at a time: an argument list has a limit. */
const AT_ONCE = 5_000;
/** Ops kept for an app that has not answered yet; past them it gets the list whole. */
const KEPT_OPS = 500;

/** Replaces `count` items of `list` from `at` with `items`, in place. */
export function replace<Item>(list: Item[], at: number, count: number, items: readonly Item[]): void {
  list.splice(at, count, ...items.slice(0, AT_ONCE));
  for (let from = AT_ONCE; from < items.length; from += AT_ONCE)
    list.splice(at + from, 0, ...items.slice(from, from + AT_ONCE));
}

/** `last` and `op` as one, when both are the words of one row growing at its end. */
function join(last: MetalOp | undefined, op: MetalOp): MetalOp | undefined {
  if (!last || last.op === "splice" || op.op === "splice" || last.id !== op.id || last.at !== op.at) return undefined;
  if (op.op !== "md") return last.op === op.op ? { ...last, add: last.add + op.add } : undefined;
  if (last.op !== "md" || last.to !== undefined || op.to !== undefined) return undefined;
  if (op.from > last.from + last.md.length) return undefined;
  const kept = last.md.slice(0, Math.max(0, op.from - last.from));
  return { ...op, from: Math.min(op.from, last.from), md: [...kept, ...op.md] };
}

export class RowList {
  /** The room under the last row is always there. */
  private readonly rows: MetalRow[] = [{ id: "end", v: 0, k: "end" }];
  private ops: MetalOp[] = [];
  /** The app gets every row next, in place of the `sent` it has. */
  private whole = true;
  private sent = 0;
  private readonly used = new Set<string>();
  private shown: string | undefined;

  /** Rows in it, the last one's room too. */
  get length(): number {
    return this.rows.length;
  }

  find(id: string): MetalRow | undefined {
    return this.rows.find((row) => row.id === id);
  }

  /** `changes` in their order, no two of the same rows, each at its place before any of them. */
  change(changes: readonly Change[]): void {
    const each = this.apart(changes) ? changes : [this.joined(changes)];
    const footer = this.footerAfter(each);
    for (const { at, count } of each)
      for (let old = at; old < at + count; old += 1) this.used.delete(this.rows[old]!.id);
    let moved = 0;
    for (const { at, count, rows } of each) {
      this.put(
        at + moved,
        count,
        rows.map((row) => this.unique(row, footer)),
      );
      moved += rows.length - count;
    }
    this.dress();
  }

  /** The room under the last row. */
  end(above: number): void {
    const at = this.rows.length - 1;
    const row = this.rows[at]!;
    if (row.above !== above) this.put(at, 1, [{ ...row, above }]);
  }

  /** What turns the list as it was last taken into this one. */
  take(): MetalOp[] {
    const { rows, sent, whole, ops } = this;
    this.sent = rows.length;
    this.whole = false;
    this.ops = [];
    return whole ? [{ op: "splice", at: 0, remove: sent, rows: [...rows] }] : ops;
  }

  /** The app starts again from an empty list. */
  restart(): void {
    this.whole = true;
    this.sent = 0;
    this.ops = [];
  }

  /** Whether no row leaves one change for another: the app would have it twice in between. */
  private apart(changes: readonly Change[]): boolean {
    if (changes.length < 2) return true;
    const left = new Map<string, Change>();
    for (const change of changes)
      for (let old = change.at; old < change.at + change.count; old += 1) left.set(this.rows[old]!.id, change);
    return changes.every((change) => change.rows.every(({ id }) => (left.get(id) ?? change) === change));
  }

  /** One change from the first of them to the last, with the rows between them as they are. */
  private joined(changes: readonly Change[]): Change {
    const { at } = changes[0]!;
    const rows: MetalRow[] = [];
    let next = at;
    for (const change of changes) {
      for (; next < change.at; next += 1) rows.push(this.rows[next]!);
      for (const row of change.rows) rows.push(row);
      next += change.count;
    }
    return { at, count: next - at, rows };
  }

  private put(at: number, count: number, rows: readonly MetalRow[]): void {
    const ops = diffRows(this.rows.slice(at, at + count), rows);
    if (!this.whole) for (const op of ops) this.keep({ ...op, at: op.at + at });
    replace(this.rows, at, count, rows);
  }

  private keep(op: MetalOp): void {
    const joined = join(this.ops.at(-1), op);
    if (joined) this.ops[this.ops.length - 1] = joined;
    else this.ops.push(op);
    if (this.ops.length <= KEPT_OPS) return;
    this.whole = true;
    this.ops = [];
  }

  /** The last footer there is once `changes` are made. */
  private footerAfter(changes: readonly Change[]): string | undefined {
    const { rows } = this;
    let end = rows.length;
    for (let one = changes.length - 1; one >= -1; one -= 1) {
      const change = changes[one];
      const start = change ? change.at + change.count : 0;
      for (let at = end - 1; at >= start; at -= 1) if (rows[at]!.k === "footer") return rows[at]!.id;
      const footers = change?.rows.filter((row) => row.k === "footer");
      if (footers?.length) return footers.at(-1)!.id;
      end = change?.at ?? 0;
    }
    return undefined;
  }

  /** `row` with an id no other has; the `footer` that will be last goes in shown (`dress` sees to any other case). */
  private unique(row: MetalRow, footer: string | undefined): MetalRow {
    let id = row.id;
    for (let n = 2; this.used.has(id); n += 1) id = `${row.id}#${n}`;
    this.used.add(id);
    const shown = row.k === "footer" && id === footer;
    return id === row.id && !shown ? row : { ...row, id, ...(shown && { shown }) };
  }

  /** The one footer shown at rest is the list's last. */
  private dress(): void {
    const { rows } = this;
    let last = rows.length - 1;
    while (last >= 0 && rows[last]!.k !== "footer") last -= 1;
    const shown = rows[last]?.id;
    if (last >= 0 && !rows[last]!.shown) this.put(last, 1, [{ ...rows[last]!, shown: true }]);
    if (this.shown !== undefined && this.shown !== shown) {
      let old = last - 1;
      while (old >= 0 && !(rows[old]!.id === this.shown && rows[old]!.shown)) old -= 1;
      if (old >= 0) {
        const { shown: _, ...rest } = rows[old]!;
        this.put(old, 1, [rest]);
      }
    }
    this.shown = shown;
  }
}
