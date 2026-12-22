// What changed between the list the app has and the one the page draws now, as ops on the app's list.
import { sameJson } from "../sameJson";
import type { MetalOp, MetalRow } from "./schema";

/** The row only had text put on its end: what was added. */
function added(a: MetalRow, b: MetalRow): string | undefined {
  if (a.id !== b.id || a.text === undefined || b.text === undefined || b.text.length <= a.text.length) return undefined;
  if (!b.text.startsWith(a.text)) return undefined;
  // Never half a character: the app's text is UTF-8.
  const first = b.text.charCodeAt(a.text.length);
  if (first >= 0xdc00 && first <= 0xdfff) return undefined;
  const { text: _a, v: _v, ...before } = a;
  const { text: _b, v: _w, ...after } = b;
  return sameJson(before, after) ? b.text.slice(a.text.length) : undefined;
}

function unchanged(a: MetalRow, b: MetalRow): boolean {
  if (a === b) return true;
  if (a.id !== b.id || a.k !== b.k || a.text !== b.text || a.label !== b.label) return false;
  return sameJson({ ...a, v: 0 }, { ...b, v: 0 });
}

/**
 * The ops that turn `sent` into `next`, in order, each place counted after the ops before it. Rows
 * keep their object while they are unchanged, so both ends are skipped by identity, and a streamed
 * chunk costs one `text` op however long the chat is. `head` and `tail`: rows at each end known to be
 * the same, which are not looked at.
 */
export function diffRows(sent: readonly MetalRow[], next: readonly MetalRow[], head = 0, tail = 0): MetalOp[] {
  let from = head;
  const shorter = Math.min(sent.length, next.length) - tail;
  while (from < shorter && sent[from] === next[from]) from += 1;
  let sentEnd = sent.length - tail;
  let nextEnd = next.length - tail;
  while (sentEnd > from && nextEnd > from && sent[sentEnd - 1] === next[nextEnd - 1]) {
    sentEnd -= 1;
    nextEnd -= 1;
  }
  if (from === sentEnd && from === nextEnd) return [];
  const places = new Map<string, number>();
  for (let at = from; at < sentEnd; at += 1) places.set(sent[at]!.id, at);
  const ops: MetalOp[] = [];
  let remove = 0;
  let rows: MetalRow[] = [];
  let old = from;
  let at = from;
  const flush = () => {
    if (remove === 0 && rows.length === 0) return;
    ops.push({ op: "splice", at: at - rows.length, remove, rows });
    remove = 0;
    rows = [];
  };
  for (let index = from; index < nextEnd; index += 1) {
    const row = next[index]!;
    const place = places.get(row.id);
    if (place !== undefined && place >= old) {
      remove += place - old;
      old = place + 1;
      const before = sent[place]!;
      row.v = before.v;
      if (unchanged(before, row)) {
        flush();
        at += 1;
        continue;
      }
      const add = added(before, row);
      if (add !== undefined) {
        flush();
        ops.push({ op: "text", at, id: row.id, add });
        at += 1;
        continue;
      }
      row.v += 1;
      remove += 1;
    }
    rows.push(row);
    at += 1;
  }
  remove += sentEnd - old;
  flush();
  return ops;
}

/** `ops` applied to `list`, as the app does. */
export function applyOps(list: readonly MetalRow[], ops: readonly MetalOp[]): MetalRow[] {
  const out = [...list];
  for (const op of ops) {
    if (op.op === "splice") out.splice(op.at, op.remove, ...op.rows);
    else out[op.at] = { ...out[op.at]!, text: (out[op.at]!.text ?? "") + op.add };
  }
  return out;
}
