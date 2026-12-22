// The transcript's drawn rows, kept as one ordered list and sent to the app as what changed in it.
// Each transcript row is a piece: its own drawn rows, projected again only when the row or its open
// state changed, so a streamed chunk costs one piece and an identity pass over the rest.
import { disclosureRevision, rowsChangedSince } from "../conversation/disclosureStore";
import { DATE, WORKED, WORKING } from "../conversation/turns";
import type { AcpmuxRow } from "../model";
import { diffRows } from "./diffRows";
import { isCapture, nothing, sameBase, type Capture, type Drawn, type MetalEnv, type MetalTurnEnv } from "./drawn";
import { isBubble, projectRow } from "./projectRow";
import type { MetalBatch, MetalOp, MetalReply, MetalRow } from "./schema";

/** Work done in one go before the page gets its turn back. */
const SLICE_MS = 2;
/** Rows sent in one call while a list is sent for the first time. */
const PART_BYTES = 64 * 1024;
/** Older cards read in one go, once the page is idle. */
const BACKLOG = 2;
/** Captured rows kept mounted, newest first: their clocks, buttons and local state stay live. */
export const MOUNTED_CAPTURES = 12;
/** Transcript rows from the end they are looked for in. */
const MOUNTED_WITHIN = 200;

type Piece = {
  row: AcpmuxRow;
  date: AcpmuxRow | undefined;
  /** A header's fold and what a header or footer read (`MetalTurnEnv`); undefined for any other row. */
  open: boolean | undefined;
  turn: MetalTurnEnv | undefined;
  drawn: Drawn;
  /** `drawn` with its captures' rows in place; undefined while one was never read. */
  rows: MetalRow[];
  waits: boolean;
  /** The list state it was projected in (`epoch`); any other is projected again. */
  epoch: number;
  /** Its rows are in the list. */
  laid: boolean;
};

export type Ports = {
  post: (batch: MetalBatch) => Promise<MetalReply | undefined>;
  /** Runs `work` soon, after the page's own. */
  later: (work: () => void) => void;
  clock: () => number;
  /** The rows to mount and read (CapturedRow.tsx), newest first. */
  capture: (wanted: readonly Capture[]) => void;
};

export class RowSource {
  private pieces: Piece[] = [];
  private readonly byRow = new WeakMap<AcpmuxRow, Piece>();
  private epoch = 0;
  private byId = new Map<string, Piece>();
  /** What each captured row drew, and from which row. */
  private readonly read = new Map<string, { row: AcpmuxRow | undefined; rows: MetalRow[] }>();
  private readonly byCapture = new Map<string, Piece>();
  /** Captured rows never read, or changed since. */
  private readonly unread = new Map<string, Capture>();
  private wanted: readonly Capture[] = [];
  private live: ReadonlySet<string> = new Set();
  private readonly used = new Set<string>();
  private rows: readonly AcpmuxRow[] = [];
  private env: MetalEnv | undefined;
  private revision = disclosureRevision();
  private flat: MetalRow[] = [];
  private shown: string | undefined;
  private sent: readonly MetalRow[] = [];
  private generation = 0;
  private batch = 0;
  private busy = false;
  private scheduled = false;
  private queued = false;
  /** Every row has its piece. */
  private whole = false;
  private stopped = false;
  /** A list has gone, and whether its last part still has to. */
  private started = false;
  private open = false;

  constructor(
    private readonly session: string,
    private readonly ports: Ports,
    generation: number,
  ) {
    this.generation = generation;
  }

  stop(): void {
    this.stopped = true;
  }

  /** Runs again after `stop` (an effect React ran twice): the app may have dropped the list. */
  resume(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.busy = false;
    this.resync();
    this.work();
  }

  /** The transcript's rows as they are drawn now. */
  update(rows: readonly AcpmuxRow[], env: MetalEnv): void {
    if (!sameBase(this.env, env)) this.forget();
    this.env = env;
    this.rows = rows;
    this.work();
  }

  /** An open state changed: only the rows it names are projected again. */
  disclosed(): void {
    const since = this.revision;
    this.revision = disclosureRevision();
    const changed = rowsChangedSince(since, this.session);
    if (!changed) this.forget();
    else if (changed.size === 0) return;
    else
      for (const piece of this.pieces) {
        const { row } = piece;
        if (changed.has(row.id) || row.items?.some((item) => item.tool && changed.has(item.tool.id)))
          piece.epoch = -1;
      }
    this.work();
  }

  /** What a captured row drew. An older card's rows go in with the next change, or once all are read. */
  captured(capture: Capture, rows: MetalRow[]): void {
    const { capture: key, row } = capture;
    const before = this.read.get(key);
    const same = before && JSON.stringify(before.rows) === JSON.stringify(rows);
    this.read.set(key, { row, rows: same ? before.rows : rows });
    if (this.unread.get(key)?.row === row) this.unread.delete(key);
    const piece = this.byCapture.get(key);
    if (!piece) return;
    if (!same || piece.waits) this.place(piece, { ...piece });
    if (this.live.has(key) || !this.backlog().length) this.work();
    else this.soon();
  }

  lastOf(key: string): readonly MetalRow[] {
    return this.read.get(key)?.rows ?? [];
  }

  /** Runs a press on a drawn row's button. False: a captured row's, whose button is in its component. */
  press(id: string, action: string): Capture | undefined {
    const plain = id.replace(/#\d+$/, "");
    for (let at = this.pieces.length - 1; at >= 0; at -= 1) {
      const { drawn } = this.pieces[at]!;
      const press = drawn.press.get(plain);
      if (press) {
        press(action);
        return undefined;
      }
      for (const part of drawn.parts)
        if (isCapture(part) && this.lastOf(part.capture).some((row) => row.id === plain)) return part;
    }
    return undefined;
  }

  private forget(): void {
    this.epoch += 1;
    // Their rows stay drawn until they are read again.
    for (const read of this.read.values()) read.row = undefined;
  }

  /** The row's piece as it was last projected, whatever changed since. */
  private held(at: number): Piece | undefined {
    const row = this.rows[at]!;
    const piece = this.pieces[at];
    return piece?.row === row ? piece : this.byRow.get(row);
  }

  private piece(at: number): Piece | undefined {
    const row = this.rows[at]!;
    const found = this.held(at);
    if (!found || found.epoch !== this.epoch || (row.kind === "user" && found.date !== this.dateAt(at))) return undefined;
    if (!TURN_KINDS.has(row.kind)) return found;
    return found.turn === this.env!.turn && found.open === this.env!.turnOpen(row.id) ? found : undefined;
  }

  private dateAt(at: number): AcpmuxRow | undefined {
    const row = this.rows[at - 1];
    return row?.kind === DATE && isBubble(this.rows[at]) ? row : undefined;
  }

  private project(at: number): Piece {
    const row = this.rows[at]!;
    const env = this.env!;
    const date = row.kind === "user" ? this.dateAt(at) : undefined;
    const merged = row.kind === DATE && isBubble(this.rows[at + 1]);
    const drawn = merged
      ? nothing()
      : (projectRow(row, env, date) ?? { parts: [{ capture: row.id, row, whole: true }], press: new Map() });
    const turn = TURN_KINDS.has(row.kind);
    const open = turn ? env.turnOpen(row.id) : undefined;
    const piece: Piece = { row, date, open, turn: turn ? env.turn : undefined, drawn, rows: [], waits: false, epoch: this.epoch, laid: false };
    for (const part of drawn.parts) {
      if (!isCapture(part)) continue;
      this.byCapture.set(part.capture, piece);
      if (this.read.get(part.capture)?.row !== part.row) this.unread.set(part.capture, part);
    }
    this.place(piece, this.byId.get(row.id));
    this.byRow.set(row, piece);
    return piece;
  }

  /** Fills `piece.rows`, a row that reads the same as `before`'s keeping its object. */
  private place(piece: Piece, before: Piece | undefined): void {
    const kept = new Map(before?.rows.map((row) => [row.id, row]));
    piece.waits = piece.drawn.parts.some((part) => isCapture(part) && !this.read.has(part.capture));
    piece.rows = piece.drawn.parts
      .flatMap((part) => (isCapture(part) ? this.lastOf(part.capture) : [part]))
      .map((row) => {
        const old = kept.get(row.id);
        return old && old !== row && sameRow(old, row) ? old : row;
      });
  }

  private work(): void {
    if (this.stopped || !this.env) return;
    const until = this.ports.clock() + SLICE_MS;
    const { rows } = this;
    // Newest first: they are on screen. One row at least is done, whatever it costs.
    let projected = 0;
    let first = rows.length;
    this.whole = true;
    let next: Piece[] = Array.from({ length: rows.length });
    for (let at = rows.length - 1; at >= 0; at -= 1) {
      let piece = this.piece(at);
      if (!piece && (projected === 0 || this.ports.clock() <= until)) {
        piece = this.project(at);
        projected += 1;
      } else if (!piece) {
        this.whole = false;
        // The rest as it last was, or not yet: the app shows nothing of it before it is whole.
        piece = this.held(at);
        if (!piece) break;
      }
      next[at] = piece;
      first = at;
    }
    if (!this.whole) this.soon();
    if (first > 0) next = next.slice(first);
    if (next.length < Math.min(this.laid.length, rows.length)) return;
    this.lay(next);
    this.want();
    if (this.queued) return;
    this.queued = true;
    // With this commit's captures, which React draws before this runs.
    queueMicrotask(() => {
      this.queued = false;
      this.send();
    });
  }

  private soon(): void {
    if (this.scheduled) return;
    this.scheduled = true;
    this.ports.later(() => {
      this.scheduled = false;
      const older = this.whole ? this.backlog() : [];
      if (older.length) this.mount([...this.wanted.filter((one) => this.live.has(one.capture)), ...older]);
      else this.work();
    });
  }

  /** Puts `next` in the flat list, touching only what is between the pieces that stayed. */
  private lay(next: Piece[]): void {
    const last = this.laid;
    let from = 0;
    let offset = 0;
    const shorter = Math.min(last.length, next.length);
    while (from < shorter && last[from]!.piece === next[from] && last[from]!.rows === next[from]!.rows)
      offset += last[from++]!.count;
    let lastEnd = last.length;
    let nextEnd = next.length;
    let tail = 0;
    while (
      lastEnd > from &&
      nextEnd > from &&
      last[lastEnd - 1]!.piece === next[nextEnd - 1] &&
      last[lastEnd - 1]!.rows === next[nextEnd - 1]!.rows
    ) {
      tail += last[lastEnd - 1]!.count;
      lastEnd -= 1;
      nextEnd -= 1;
    }
    this.pieces = next;
    if (from === lastEnd && from === nextEnd && this.flat.length) return;
    const flatTail = this.flat.length ? this.flat.length - 1 - tail : 0;
    for (let at = offset; at < flatTail; at += 1) this.used.delete(this.flat[at]!.id);
    for (let at = from; at < lastEnd; at += 1) {
      const { piece } = last[at]!;
      piece.laid = false;
      if (this.byId.get(piece.row.id) === piece) this.byId.delete(piece.row.id);
    }
    const placed: MetalRow[] = [];
    const laid: Laid[] = [];
    for (let at = from; at < nextEnd; at += 1) {
      const piece = next[at]!;
      piece.laid = true;
      this.byId.set(piece.row.id, piece);
      laid.push({ piece, rows: piece.rows, count: piece.rows.length });
      for (const row of piece.rows) placed.push(this.unique(row));
    }
    const end = this.flat.at(-1) ?? { id: "end", v: 0, k: "end" };
    const rest = this.flat.slice(flatTail, this.flat.length - 1);
    this.flat = [...this.flat.slice(0, offset), ...placed, ...rest, end];
    this.laid = [...last.slice(0, from), ...laid, ...last.slice(lastEnd)];
    this.dress(offset, offset + placed.length + 1);
  }

  private laid: Laid[] = [];

  private unique(row: MetalRow): MetalRow {
    let id = row.id;
    for (let n = 2; this.used.has(id); n += 1) id = `${row.id}#${n}`;
    this.used.add(id);
    return id === row.id ? row : { ...row, id };
  }

  /** What a row's look takes from the rows around it: a footer's room, and the one footer shown at rest. */
  private dress(from: number, to: number): void {
    const { flat } = this;
    for (let at = Math.max(1, from); at < Math.min(to, flat.length); at += 1) {
      const row = flat[at]!;
      if (row.k !== "footer" && row.k !== "edit" && row.k !== "error") continue;
      const under = flat[at - 1]!.k;
      if (row.under !== under) flat[at] = { ...row, under };
    }
    let last = flat.length - 1;
    while (last >= 0 && flat[last]!.k !== "footer") last -= 1;
    const shown = flat[last]?.id;
    if (last >= 0 && !flat[last]!.shown) flat[last] = { ...flat[last]!, shown: true };
    if (this.shown !== undefined && this.shown !== shown) {
      let old = Math.min(last - 1, flat.length - 1);
      while (old >= 0 && !(flat[old]!.id === this.shown && flat[old]!.shown)) old -= 1;
      if (old >= 0) {
        const { shown: _, ...rest } = flat[old]!;
        flat[old] = rest;
      }
    }
    this.shown = shown;
  }

  /** Mounts the newest captured rows, and reads the older ones a few at a time (`soon`). */
  private want(): void {
    const newest: Capture[] = [];
    const first = Math.max(0, this.pieces.length - MOUNTED_WITHIN);
    for (let at = this.pieces.length - 1; at >= first && newest.length < MOUNTED_CAPTURES; at -= 1)
      for (const part of this.pieces[at]!.drawn.parts) if (isCapture(part)) newest.push(part);
    this.live = new Set(newest.map((one) => one.capture));
    this.mount(newest);
    if (this.backlog().length) this.soon();
  }

  private mount(wanted: readonly Capture[]): void {
    if (wanted.length === this.wanted.length && wanted.every((one, at) => one === this.wanted[at])) return;
    this.wanted = wanted;
    this.ports.capture(wanted);
  }

  /** The next older captured rows to read. */
  private backlog(): Capture[] {
    const older: Capture[] = [];
    for (const [key, capture] of this.unread) {
      if (!this.byCapture.get(key)?.laid) this.unread.delete(key);
      else if (!this.live.has(key)) older.push(capture);
      if (older.length === BACKLOG) break;
    }
    return older;
  }

  private send(): void {
    if (this.busy || this.stopped) return;
    // The first list waits for the cards near its end; older ones go in as they are read.
    if (!this.started && this.pieces.slice(-MOUNTED_CAPTURES).some((piece) => piece.waits)) return;
    const next = this.flat;
    const ops = diffRows(this.sent, next);
    if (!ops.length && !(this.open && this.whole)) return;
    this.sent = next;
    this.started = true;
    this.busy = true;
    this.open = !this.whole;
    void this.deliver(ops, next.length, this.open);
  }

  /** `open`: older rows follow (`work`), so the app waits to show these. */
  private async deliver(ops: MetalOp[], count: number, open: boolean): Promise<void> {
    const parts = split(ops);
    let reply: MetalReply | undefined;
    for (const [at, part] of parts.entries()) {
      const more = open || at < parts.length - 1;
      try {
        reply = await this.ports.post({
          s: this.session,
          g: this.generation,
          n: this.batch++,
          ...(more && { part: true as const }),
          count,
          ops: part,
        });
      } catch {
        reply = { resync: true };
      }
      if (this.stopped) return;
      if (reply?.resync) break;
    }
    this.busy = false;
    if (reply?.resync) this.resync();
    this.send();
  }

  /** The app lost its place: a new list from the start. */
  resync(): void {
    this.generation += 1;
    this.batch = 0;
    this.sent = [];
    this.open = false;
  }
}

/** Rows that also read `MetalTurnEnv`: a turn's header and its footer. */
const TURN_KINDS = new Set([WORKED, WORKING, "turnSummary"]);

type Laid = { piece: Piece; rows: MetalRow[]; count: number };

const sameRow = (a: MetalRow, b: MetalRow): boolean => {
  if (a.k !== b.k || a.text !== b.text || a.label !== b.label) return false;
  return JSON.stringify({ ...a, v: 0, text: undefined }) === JSON.stringify({ ...b, v: 0, text: undefined });
};

const size = (row: MetalRow) => 80 + (row.text?.length ?? 0) + (row.label?.length ?? 0) + (row.image?.length ?? 0);

/** `ops` in calls of about PART_BYTES each, a long splice cut into ones that follow each other. */
function split(ops: readonly MetalOp[]): MetalOp[][] {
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
    if (op.op === "text") {
      room(op.add.length + 80);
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
