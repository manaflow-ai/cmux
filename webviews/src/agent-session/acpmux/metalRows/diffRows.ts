// What changed between the list the app has and the one the page draws now, as ops on the app's list.
import { sameJson } from "../sameJson";
import type { MetalOp, MetalRow } from "./schema";

/** What was put on the end of `a` to make `b`; undefined when it is another text. */
function added(a: string | undefined, b: string | undefined): string | undefined {
  if (a === undefined || b === undefined || b.length <= a.length || !b.startsWith(a)) return undefined;
  // Never half a character: the app's text is UTF-8.
  const first = b.charCodeAt(a.length);
  return first >= 0xdc00 && first <= 0xdfff ? undefined : b.slice(a.length);
}

/** Two rows but for their words and versions, and for having nothing left to ask, which the app knows (`near`). */
function sameAround(a: MetalRow, b: MetalRow): boolean {
  const { text: _a, md: _b, asks: _c, v: _d, ...before } = a;
  const { text: _e, md: _f, asks: _g, v: _h, ...after } = b;
  return sameJson(before, after);
}

export function sameRow(a: MetalRow, b: MetalRow): boolean {
  if (a === b) return true;
  if (a.id !== b.id || a.k !== b.k || a.text !== b.text || a.label !== b.label) return false;
  return !(b.asks && !a.asks) && sameJson(a.md, b.md) && sameAround(a, b);
}

/** The op that brings the app's `a` to `b` when only its words changed. */
function reworded(a: MetalRow, b: MetalRow, at: number): MetalOp | undefined {
  const { id } = b;
  if (!a.md || !b.md) {
    const add = a.md || b.md ? undefined : added(a.text, b.text);
    return add !== undefined && sameAround(a, b) ? { op: "text", at, id, add } : undefined;
  }
  // An answer to ask for that was not there: the app reads that of a whole row only.
  if ((b.asks && !a.asks) || !sameAround(a, b)) return undefined;
  const { md: old } = a;
  const { md } = b;
  let from = 0;
  while (from < old.length && from < md.length && sameJson(old[from], md[from])) from += 1;
  const last = md.length - 1;
  if (from === last && old.length === md.length) {
    const [open, now] = [old[last]!, md[last]!];
    if (open.b === "c" && now.b === "c" && open.open && now.open) {
      const add = added(open.code, now.code);
      if (add !== undefined && sameJson({ ...open, code: "" }, { ...now, code: "" }))
        return { op: "code", at, id, add };
    }
  }
  let to = old.length;
  let end = md.length;
  while (to > from && end > from && sameJson(old[to - 1], md[end - 1])) {
    to -= 1;
    end -= 1;
  }
  return { op: "md", at, id, from, ...(to < old.length && { to }), md: md.slice(from, end) };
}

/**
 * The ops that turn `sent` into `next`, in order, each place counted after the ops before it. Rows
 * keep their object while they are unchanged, so both ends are skipped by identity, and a streamed
 * chunk costs one op of the words it added however long the chat is.
 */
export function diffRows(sent: readonly MetalRow[], next: readonly MetalRow[]): MetalOp[] {
  let from = 0;
  const shorter = Math.min(sent.length, next.length);
  while (from < shorter && sent[from] === next[from]) from += 1;
  let sentEnd = sent.length;
  let nextEnd = next.length;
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
      if (sameRow(before, row)) {
        flush();
        at += 1;
        continue;
      }
      const words = reworded(before, row, at);
      if (words) {
        flush();
        ops.push(words);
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
    if (op.op === "splice") {
      out.splice(op.at, op.remove, ...op.rows);
      continue;
    }
    const row = out[op.at];
    if (row?.id !== op.id) throw new Error(`the app has ${row?.id} at ${op.at}, the page ${op.id}`);
    if (op.op === "text") out[op.at] = { ...row, text: (row.text ?? "") + op.add };
    else if (op.op === "md") {
      const md = [...(row.md ?? [])];
      md.splice(op.from, (op.to ?? md.length) - op.from, ...op.md);
      out[op.at] = { ...row, md };
    } else {
      const last = row.md?.at(-1);
      if (last?.b !== "c") throw new Error(`the last block of ${op.id} is no code`);
      out[op.at] = { ...row, md: [...row.md!.slice(0, -1), { ...last, code: last.code + op.add }] };
    }
  }
  return out;
}
