// The drawn rows as one ordered list, and what changed in it since the app last had it. A change touches
// the rows it replaces and nothing else, so a streamed chunk costs the same however long the chat is.
import { diffRows } from "./diffRows";
import type { MetalOp, MetalRow } from "./schema";

/** Items put in place this many at a time: an argument list has a limit. */
const AT_ONCE = 5_000;

/** Replaces `count` items of `list` from `at` with `items`, in place. */
export function replace<Item>(list: Item[], at: number, count: number, items: readonly Item[]): void {
  list.splice(at, count, ...items.slice(0, AT_ONCE));
  for (let from = AT_ONCE; from < items.length; from += AT_ONCE)
    list.splice(at + from, 0, ...items.slice(from, from + AT_ONCE));
}

export class RowList {
  /** The room under the last row is always there. */
  private readonly rows: MetalRow[] = [{ id: "end", v: 0, k: "end" }];
  private sent: MetalRow[] = [];
  /** Rows at each end that are as they were sent. */
  private head = 0;
  private tail = 0;
  private readonly used = new Set<string>();
  private shown: string | undefined;

  /** Rows in it, the last one's room too. */
  get length(): number {
    return this.rows.length;
  }

  find(id: string): MetalRow | undefined {
    return this.rows.find((row) => row.id === id);
  }

  replace(at: number, count: number, rows: readonly MetalRow[]): void {
    for (let old = at; old < at + count; old += 1) this.used.delete(this.rows[old]!.id);
    this.changed(at, count);
    replace(
      this.rows,
      at,
      count,
      rows.map((row) => this.unique(row)),
    );
    this.dress();
  }

  /** What turns the list as it was last taken into this one. */
  take(): MetalOp[] {
    const { rows, sent } = this;
    const head = Math.min(this.head, rows.length, sent.length);
    const tail = Math.min(this.tail, rows.length - head, sent.length - head);
    const ops = diffRows(sent, rows, head, tail);
    replace(sent, head, sent.length - head - tail, rows.slice(head, rows.length - tail));
    this.head = this.tail = Number.POSITIVE_INFINITY;
    return ops;
  }

  /** The app starts again from an empty list. */
  restart(): void {
    this.sent = [];
    this.head = this.tail = 0;
  }

  private changed(at: number, count: number): void {
    this.head = Math.min(this.head, at);
    this.tail = Math.min(this.tail, this.rows.length - at - count);
  }

  private unique(row: MetalRow): MetalRow {
    let id = row.id;
    for (let n = 2; this.used.has(id); n += 1) id = `${row.id}#${n}`;
    this.used.add(id);
    return id === row.id ? row : { ...row, id };
  }

  /** The one footer shown at rest is the list's last. */
  private dress(): void {
    const { rows } = this;
    let last = rows.length - 1;
    while (last >= 0 && rows[last]!.k !== "footer") last -= 1;
    const shown = rows[last]?.id;
    if (last >= 0 && !rows[last]!.shown) this.set(last, { ...rows[last]!, shown: true });
    if (this.shown !== undefined && this.shown !== shown) {
      let old = last - 1;
      while (old >= 0 && !(rows[old]!.id === this.shown && rows[old]!.shown)) old -= 1;
      if (old >= 0) {
        const { shown: _, ...rest } = rows[old]!;
        this.set(old, rest);
      }
    }
    this.shown = shown;
  }

  private set(at: number, row: MetalRow): void {
    this.changed(at, 1);
    this.rows[at] = row;
  }
}
