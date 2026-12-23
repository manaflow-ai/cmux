// The transcript's drawn rows, kept as one ordered list and sent to the app as what changed in it.
// Each transcript row is a piece: its own drawn rows, projected again only when the row or its open
// state changed. Between two passes only the rows that are other objects are looked at, and the list
// (rowList.ts) changes only where they stand, so a streamed chunk costs one piece.
import { disclosureRevision, rowsChangedSince } from "../conversation/disclosureStore";
import { DATE, WORKED, WORKING } from "../conversation/turns";
import type { AcpmuxRow } from "../model";
import { sameJson } from "../sameJson";
import { isCapture, nothing, sameBase, type Capture, type Drawn, type MetalEnv, type MetalTurnEnv } from "./drawn";
import { isBubble, projectRow } from "./projectRow";
import { replace, RowList, type Change } from "./rowList";
import type { MetalBatch, MetalOp, MetalReply, MetalRow } from "./schema";
import { flipWrap, WRAP, type Wraps } from "./wraps";

/** Work done in one go before the page gets its turn back: a slice also sends, and may be the one a collection falls in. */
const SLICE_MS = 1;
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
  /** A bubble's date line; a date's own row once the bubble under it draws it. */
  date: AcpmuxRow | undefined;
  /** A header's fold and what a header or footer read (`MetalTurnEnv`); undefined for any other row. */
  open: boolean | undefined;
  turn: MetalTurnEnv | undefined;
  drawn: Drawn;
  /** `drawn` with its captures' rows in place; undefined while one was never read. */
  rows: MetalRow[];
  waits: boolean;
  /** The choices its open cards wrap by; undefined when it has none. */
  wraps: Wraps | undefined;
  /** The list state it was projected in (`epoch`); any other is projected again. */
  epoch: number;
  /** Its rows as they are in the list; undefined while it is not in it. */
  laid: MetalRow[] | undefined;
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
  private rows: readonly AcpmuxRow[] = [];
  /** The rows the pieces were made of, the last pieces the last rows (older ones may not have theirs yet). */
  private known: readonly AcpmuxRow[] = [];
  /** Nothing but the rows themselves changed what the pieces draw, but for those from `stale[0]` to `stale[1]`. */
  private calm = false;
  private stale: [number, number] | undefined;
  private env: MetalEnv | undefined;
  private revision = disclosureRevision();
  private readonly list = new RowList();
  private generation = 0;
  private batch = 0;
  private busy = false;
  private scheduled = false;
  private queued = false;
  /** Every row has its piece. */
  private whole = false;
  /** Rows were read that the app was not sent yet. */
  private late = false;
  private stopped = false;
  /** A list has gone, and whether its last part still has to. */
  private started = false;
  private open = false;
  /** The reader sent a prompt the app was not told of. */
  private sent = false;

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
    else if (this.env?.turn !== env.turn || this.env.folds !== env.folds) this.calm = false;
    if (this.env?.wraps !== env.wraps) this.rewrap();
    this.env = env;
    this.rows = rows;
    this.work();
  }

  /** The reader sent a prompt: the transcript goes to its end now, before the prompt's row comes (VirtualTranscript.tsx
      `sendMoves`), so the app is told at once. */
  promptSent(): void {
    this.sent = true;
    this.flushSoon();
  }

  /** An open state changed: only the rows it names are projected again. */
  disclosed(): void {
    const since = this.revision;
    this.revision = disclosureRevision();
    const changed = rowsChangedSince(since, this.session);
    if (!changed) this.forget();
    else if (changed.size === 0) return;
    else
      this.pieces.forEach((piece, at) => {
        const { row } = piece;
        if (!changed.has(row.id) && !row.items?.some((item) => item.tool && changed.has(item.tool.id))) return;
        piece.epoch = -1;
        this.touch(at);
      });
    this.work();
  }

  /** What a captured row drew. An older card's rows go in with the next change, or once all are read. */
  captured(capture: Capture, rows: MetalRow[]): void {
    const { capture: key, row } = capture;
    const before = this.read.get(key);
    const same = before && sameJson(before.rows, rows);
    this.read.set(key, { row, rows: same ? before.rows : rows });
    if (this.unread.get(key)?.row === row) this.unread.delete(key);
    const piece = this.byCapture.get(key);
    if (!piece) return;
    // One that reads as it did changes nothing (a mounted card drawn again): no pass over the chat.
    const moved = !same || piece.waits;
    const { laid } = piece;
    if (moved) this.place(piece, { ...piece });
    if (laid && laid !== piece.rows) {
      const at = this.offset(this.pieces.lastIndexOf(piece));
      piece.laid = piece.rows;
      this.list.change([{ at, count: laid.length, rows: piece.rows }]);
    }
    this.late ||= moved;
    if (this.backlog().length && !(moved && this.live.has(key))) this.soon();
    else if (this.late) this.flushSoon();
  }

  lastOf(key: string): readonly MetalRow[] {
    return this.read.get(key)?.rows ?? [];
  }

  /** Runs a press on a drawn row's button. A captured row's button is in its component: that row comes back. */
  press(id: string, action: string): Capture | undefined {
    const card = action === WRAP && this.list.find(id);
    if (card) {
      flipWrap(card);
      return undefined;
    }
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

  /** The piece at `at` is not what the list has of it. */
  private touch(at: number): void {
    if (at < 0) return;
    const { stale } = this;
    this.stale = stale ? [Math.min(stale[0], at), Math.max(stale[1], at)] : [at, at];
  }

  private forget(): void {
    this.epoch += 1;
    this.calm = false;
    // Their rows stay drawn until they are read again.
    for (const read of this.read.values()) read.row = undefined;
  }

  /** Another choice of wrapping: the open cards are drawn again, and their captured rows read again. */
  private rewrap(): void {
    for (const read of this.read.values()) if (read.rows.some((row) => row.wrap !== undefined)) read.row = undefined;
    this.pieces.forEach((piece, at) => {
      if (piece.wraps) this.touch(at);
    });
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
    if (!found || found.epoch !== this.epoch || found.date !== this.dateAt(at)) return undefined;
    if (found.wraps && found.wraps !== this.env!.wraps) return undefined;
    if (!TURN_KINDS.has(row.kind)) return found;
    return found.turn === this.env!.turn && found.open === this.env!.turnOpen(row.id) ? found : undefined;
  }

  private dateAt(at: number): AcpmuxRow | undefined {
    const row = this.rows[at]!;
    if (row.kind === DATE) return isBubble(this.rows[at + 1]) ? row : undefined;
    const before = row.kind === "user" ? this.rows[at - 1] : undefined;
    return before?.kind === DATE && isBubble(row) ? before : undefined;
  }

  private project(at: number): Piece {
    const row = this.rows[at]!;
    const env = this.env!;
    const date = this.dateAt(at);
    const drawn =
      date === row
        ? nothing()
        : (projectRow(row, env, date) ?? { parts: [{ capture: row.id, row, whole: true }], press: new Map() });
    const turn = TURN_KINDS.has(row.kind);
    const open = turn ? env.turnOpen(row.id) : undefined;
    const piece: Piece = {
      row,
      date,
      open,
      turn: turn ? env.turn : undefined,
      drawn,
      rows: [],
      waits: false,
      wraps: undefined,
      epoch: this.epoch,
      laid: undefined,
    };
    for (const part of drawn.parts) if (isCapture(part)) this.byCapture.set(part.capture, piece);
    this.place(piece, this.byId.get(row.id));
    this.byRow.set(row, piece);
    return piece;
  }

  /** Fills `piece.rows`, a row that reads the same as `before`'s keeping its object. */
  private place(piece: Piece, before: Piece | undefined): void {
    const kept = new Map(before?.rows.map((row) => [row.id, row]));
    const { id: from } = piece.row;
    const seq = this.env?.recordOf(from) ?? piece.row.seq;
    piece.waits = piece.drawn.parts.some((part) => isCapture(part) && !this.read.has(part.capture));
    piece.rows = piece.drawn.parts
      .flatMap((part) => (isCapture(part) ? this.lastOf(part.capture).map((row) => inBox(row, part.run)) : [part]))
      .map((drawn) => {
        const row: MetalRow = { ...drawn, ...(drawn.id !== from && { row: from }), ...(seq !== undefined && { seq }) };
        const old = kept.get(row.id);
        return old && sameRow(old, row) ? old : row;
      });
    piece.wraps = piece.rows.some((row) => row.wrap !== undefined) ? this.env?.wraps : undefined;
  }

  private work(): void {
    this.pass();
    this.flushSoon();
  }

  /** Sends what changed, with this commit's captures, which React draws before this runs. */
  private flushSoon(): void {
    if (this.queued) return;
    this.queued = true;
    queueMicrotask(() => {
      this.queued = false;
      this.flush();
    });
  }

  private flush(): void {
    this.late = false;
    this.send();
  }

  /** Projects the rows that changed, for a slice at most, and puts them in the list. */
  private pass(): void {
    if (this.stopped || !this.env) return;
    // The first slice pays for its code being compiled: one row.
    const until = this.ports.clock() + (this.pieces.length ? SLICE_MS : 0);
    const { rows } = this;
    const [from, kept] = this.settled();
    // Newest first: they are on screen. One row at least is done, whatever it costs.
    const next: Piece[] = [];
    let projected = 0;
    let held = false;
    this.whole = true;
    let at = rows.length - kept - 1;
    for (; at >= from; at -= 1) {
      let piece = this.piece(at);
      if (!piece && (projected === 0 || this.ports.clock() <= until)) {
        piece = this.project(at);
        projected += 1;
      } else if (!piece) {
        this.whole = false;
        // The rest as it last was, or not yet: the app shows nothing of it before it is whole.
        piece = this.held(at);
        if (!piece) break;
        held = true;
      }
      next.push(piece);
    }
    if (!this.whole) this.soon();
    const cut = at >= from;
    if (cut && next.length + kept < Math.min(this.pieces.length, rows.length)) return;
    this.lay(cut ? 0 : from, kept, next.reverse());
    this.known = rows;
    this.calm = !held;
    this.want();
  }

  /** How many pieces at each end are what the list has of them. */
  private settled(): [number, number] {
    if (!this.calm) return [0, 0];
    const { rows, known, pieces, stale } = this;
    const shorter = Math.min(rows.length, pieces.length);
    let from = 0;
    if (pieces.length === known.length) while (from < shorter && rows[from] === known[from]) from += 1;
    if (stale) from = Math.min(from, stale[0]);
    let kept = 0;
    const most = shorter - from;
    while (kept < most && rows[rows.length - 1 - kept] === known[known.length - 1 - kept]) kept += 1;
    if (stale) kept = Math.min(kept, pieces.length - 1 - stale[1]);
    // A bubble draws the date over it, so the row beside one that changed is looked at too.
    return [Math.max(0, from - 1), Math.max(0, kept - 1)];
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

  /** Puts `next` in place of the pieces between the first `from` and the last `kept`: each part that changed, alone. */
  private lay(from: number, kept: number, next: readonly Piece[]): void {
    this.stale = undefined;
    const { pieces } = this;
    const parts = changed(pieces, from, pieces.length - kept, next);
    if (!parts.length) return;
    let walked = parts[0]!.from;
    let at = this.offset(walked);
    const changes: Change[] = [];
    for (const { from: start, to, pieces: placed } of parts) {
      at += this.count(walked, start);
      const count = this.count(start, to);
      changes.push({ at, count, rows: placed.flatMap((piece) => piece.rows) });
      at += count;
      walked = to;
    }
    for (const { from: start, to } of parts)
      for (const piece of pieces.slice(start, to)) {
        piece.laid = undefined;
        if (this.byId.get(piece.row.id) === piece) this.byId.delete(piece.row.id);
      }
    for (const { pieces: placed } of parts)
      for (const piece of placed) {
        piece.laid = piece.rows;
        this.byId.set(piece.row.id, piece);
        for (const part of piece.drawn.parts)
          if (isCapture(part) && this.read.get(part.capture)?.row !== part.row) this.unread.set(part.capture, part);
      }
    for (const { from: start, to, pieces: placed } of parts.reverse()) replace(pieces, start, to - start, placed);
    this.list.change(changes);
  }

  /** The list's rows of the pieces from `start` to `end`. */
  private count(start: number, end: number): number {
    let sum = 0;
    for (let at = start; at < end; at += 1) sum += this.pieces[at]!.laid?.length ?? 0;
    return sum;
  }

  /** Where piece `at` starts in the list, counted from the nearer end. */
  private offset(at: number): number {
    const { length } = this.pieces;
    return at < length - at ? this.count(0, at) : this.list.length - 1 - this.count(at, length);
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
      if (this.byCapture.get(key)?.laid === undefined) this.unread.delete(key);
      else if (!this.live.has(key)) older.push(capture);
      if (older.length === BACKLOG) break;
    }
    return older;
  }

  private send(): void {
    if (this.busy || this.stopped) return;
    // The first list waits for the cards near its end; older ones go in as they are read.
    if (!this.started && this.pieces.slice(-MOUNTED_CAPTURES).some((piece) => piece.waits)) return;
    const ops = this.list.take();
    if (!ops.length && !(this.open && this.whole) && !(this.sent && this.started)) return;
    this.started = true;
    this.busy = true;
    this.open = !this.whole;
    void this.deliver(ops, this.list.length, this.open);
  }

  /** `open`: older rows follow (`work`), so the app waits to show these. */
  private async deliver(ops: MetalOp[], count: number, open: boolean): Promise<void> {
    const parts = split(ops);
    const sent = this.sent || undefined;
    this.sent = false;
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
          ...(sent && at === 0 && { sent }),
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
    this.list.restart();
    this.open = false;
  }
}

/** Rows that also read `MetalTurnEnv`: a turn's header and its footer. */
const TURN_KINDS = new Set([WORKED, WORKING, "turnSummary"]);

/** A part of the list's pieces, from `from` to `to`, and what stands there now. */
type Part = { from: number; to: number; pieces: readonly Piece[] };

/** The parts of `old`, between `from` and `end`, that differ in `next`: a piece that stands as it is is in none. */
function changed(old: readonly Piece[], from: number, end: number, next: readonly Piece[]): Part[] {
  const stands = (piece: Piece) => piece.laid === piece.rows;
  const parts: Part[] = [];
  let at = from;
  let now = 0;
  while (at < end || now < next.length) {
    const start = at;
    const first = now;
    while (now < next.length && !stands(next[now]!)) now += 1;
    if (now === next.length) at = end;
    while (at < end && old[at] !== next[now]) at += 1;
    // A piece that stood somewhere else: all after it is put in again.
    if (at === end) now = next.length;
    if (at > start || now > first) parts.push({ from: start, to: at, pieces: next.slice(first, now) });
    while (at < end && now < next.length && old[at] === next[now] && stands(next[now]!)) {
      at += 1;
      now += 1;
    }
  }
  return parts;
}

const inBox = (row: MetalRow, run: string[] | undefined): MetalRow => (run === undefined ? row : { ...row, run });

const sameRow = (a: MetalRow, b: MetalRow): boolean => {
  if (a.k !== b.k || a.text !== b.text || a.label !== b.label) return false;
  return sameJson({ ...a, v: 0 }, { ...b, v: 0 });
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
