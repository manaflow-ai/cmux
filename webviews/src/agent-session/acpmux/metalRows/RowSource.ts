// The transcript's drawn rows, kept as one ordered list and sent to the app as what changed in it.
// Each transcript row is a piece: its own drawn rows, projected again only when the row or its open
// state changed. Between two passes only the rows that are other objects are looked at, and the list
// (rowList.ts) changes only where they stand, so a streamed chunk costs one piece.
import { transcriptGapScale } from "../chatDisplay";
import { OPEN, type ReferenceScope } from "../conversation/bareReferences";
import { disclosureRevision, rowsChangedSince } from "../conversation/disclosureStore";
import type { PreviewChips } from "../conversation/previewChipModel";
import { DATE, RENDER, WORKED, WORKING } from "../conversation/turns";
import { isLastFooter, isOverlayFooter, nextDrawnRow, prevDrawnRow, type AcpmuxRow } from "../model";
import { sameJson } from "../sameJson";
import { sameActions, type MetalActions } from "./actions";
import type { AppRect } from "./appRect";
import { sameRow } from "./diffRows";
import {
  isCapture,
  nothing,
  sameBase,
  type Capture,
  type Copying,
  type Drawn,
  type MetalEnv,
  type MetalTurnEnv,
} from "./drawn";
import type { Looking } from "./find";
import { goNow, withMove, type Reveal } from "./go";
import type { AppMove } from "./moveApp";
import { Equations } from "./equations";
import { Notes, type Noted, type ShownNote } from "./notes";
import { spaced, under, type Older, type Spaced } from "./gaps";
import { withBox } from "./laid";
import { shotsOf } from "./md/pictures";
import { Replies, type Words } from "./md/replies";
import type { Reply } from "./md/reply";
import { isBubble, projectRow } from "./projectRow";
import { replace, RowList, type Change } from "./rowList";
import type {
  MetalBatch,
  MetalFind,
  MetalInk,
  MetalNews,
  MetalOp,
  MetalPic,
  MetalReply,
  MetalRow,
  MetalColors,
  MetalLook,
  MetalGo,
  MetalPaints,
} from "./schema";
import { split } from "./split";
import { Told } from "./told";
import { newsAt } from "./unread";
import { flipWrap, WRAP, type Wraps } from "./wraps";

/** Work done in one go before the page gets its turn back: a slice also sends, and may be the one a collection falls in. */
const SLICE_MS = 1;
/** Older cards read in one go, once the page is idle. */
const BACKLOG = 2;
/** Captured rows kept mounted, newest first: their clocks, buttons and local state stay live. */
export const MOUNTED_CAPTURES = 12;
/** Those the reader pressed last stay so too, wherever they are: what a press changed may be in their components alone. */
const HELD = 4;
/** Transcript rows from the end they are looked for in. */
const MOUNTED_WITHIN = 200;

/** Numbers of colours, and characters of pictures, sent in one call, about. */
const INK_AT_ONCE = 16_000;
const PICS_AT_ONCE = 400_000;

/** Lists in a row the app may drop before it takes a change of one: another would read no better. */
const REFUSALS = 2;

/** The action that says a row with `asks` is near the reader. */
export const NEAR = "near";

/** One transcript row. `rows`: `drawn` with its captures' rows in place. */
type Piece = Spaced & {
  /** A bubble's date line; a date's own row once the bubble under it draws it. */
  date: AcpmuxRow | undefined;
  /** A header's fold and what a header or footer read (`MetalTurnEnv`); undefined for any other row. */
  open: boolean | undefined;
  turn: MetalTurnEnv | undefined;
  /** What its buttons were drawn from. */
  actions: MetalActions;
  /** A footer with no line of its own under which the chat ends: it has no buttons, for there is no gap to draw them in. */
  last: boolean;
  /** What came since the reader looked begins at it. */
  news: MetalNews | undefined;
  drawn: Drawn;
  /** The choices its open cards wrap by; undefined when it has none. */
  wraps: Wraps | undefined;
  /** The Markdown its own rows show, and with its captures'; undefined when they show none. */
  own: Words[];
  words: Words[] | undefined;
  /** Where its Markdown is drawn: what its bare `#N` are read by. */
  scope: ReferenceScope | null;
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
  /** The app reads none of these rows: nothing more is sent. */
  gaveUp: () => void;
  /** The theme's colours now (colors.ts); undefined while they cannot be read or are still moving. */
  colors?: () => MetalColors | undefined;
  /** The chat's look now (look.ts); undefined until the page knows it. */
  look?: () => MetalLook | undefined;
  /** The colours of the rows the page laid out (face.ts): what the app has to hear of them, that it did, and that the theme's are
   * others now, which is false when those rows have to be read again. */
  faces?: {
    next: (first: boolean) => MetalPaints | undefined;
    sent: (paints: MetalPaints) => void;
    recolor: () => boolean;
  };
};

export class RowSource {
  private pieces: Piece[] = [];
  private readonly byRow = new WeakMap<AcpmuxRow, Piece>();
  private epoch = 0;
  private byId = new Map<string, Piece>();
  /** What each captured row drew, and from which row. */
  private readonly read = new Map<string, { row: AcpmuxRow | undefined; rows: MetalRow[]; words: Words[] }>();
  private readonly replies = new Replies();
  /** The scopes the pieces' Markdown was read in. */
  private references: unknown;
  /** The Markdown still to be looked at for an answer that came. */
  private unsure: Reply[] = [];
  private readonly byCapture = new Map<string, Piece>();
  /** Captured rows never read, or changed since. */
  private readonly unread = new Map<string, Capture>();
  private wanted: readonly Capture[] = [];
  private live: ReadonlySet<string> = new Set();
  /** The captured rows the reader pressed last, newest first. */
  private pressed: readonly string[] = [];
  private rows: readonly AcpmuxRow[] = [];
  /** The rows the pieces were made of, the last pieces the last rows (older ones may not have theirs yet). */
  private known: readonly AcpmuxRow[] = [];
  /** Nothing but the rows themselves changed what the pieces draw, but for the `stale` ones, by place. */
  private calm = false;
  private readonly stale: number[] = [];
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
  /** The whole list went, and the lists in a row the app dropped with no change of theirs taken. */
  private went = false;
  private refused = 0;
  /** The reader sent a prompt the app was not told of. */
  private sent = false;
  /** The chat goes on after `rows`, and what the app was told of that. */
  private goesOn = false;
  private toldGoesOn = false;
  /** Colours and pictures the app asked for and was not sent yet. */
  private readonly ink: MetalInk[] = [];
  private readonly pics: MetalPic[] = [];
  /** What Find looks for, and what the app was told of it. */
  private looking: Looking | undefined;
  private finds: MetalFind = CLOSED;
  /** The row to bring into view, until the app is told, and the one it was told of last. */
  private going: Reveal | AppMove | ShownNote | undefined;
  private gone: Reveal | AppMove | ShownNote | undefined;
  /** The comments on its replies' words. */
  private readonly notes = new Notes((id) => this.reply(id));
  private room = transcriptGapScale();
  /** The equations its rows have. */
  readonly equations: Equations;
  /** The theme's colours (colors.ts). */
  private readonly colors = new Told(() => this.ports.colors?.());
  /** The chat's look (look.ts). */
  private readonly looks = new Told(() => this.ports.look?.());

  constructor(
    private readonly session: string,
    private readonly ports: Ports,
    generation: number,
  ) {
    this.generation = generation;
    this.equations = new Equations(ports, () => this.flushSoon());
  }

  stop(): void {
    this.stopped = true;
    this.equations.stop();
  }

  /** Runs again after `stop` (an effect React ran twice): the app may have dropped the list. */
  resume(): void {
    if (!this.stopped || this.refused === REFUSALS) return;
    this.stopped = false;
    this.busy = false;
    this.resync();
    this.work();
  }

  /** The transcript's rows as they are drawn now. */
  update(rows: readonly AcpmuxRow[], env: MetalEnv): void {
    if (!sameBase(this.env, env)) this.forget();
    else if (
      this.env?.turn !== env.turn ||
      this.env.folds !== env.folds ||
      this.env.actions !== env.actions ||
      this.env.unread !== env.unread
    )
      this.calm = false;
    if (this.env?.wraps !== env.wraps) this.rewrap();
    if (this.env?.previews !== env.previews) this.serve(this.env?.previews, env.previews);
    if (!this.env?.markdown !== !env.markdown) this.forget();
    else if (this.env?.markdown !== env.markdown) this.reword();
    this.env = env;
    if (env.markdown) this.rescope();
    this.rows = rows;
    this.work();
  }

  /** The reader sent a prompt: the transcript goes to its end now, before the prompt's row comes (VirtualTranscript.tsx
      `sendMoves`), so the app is told at once. */
  promptSent(): void {
    this.sent = true;
    this.flushSoon();
  }

  /** Whether the chat goes on after the rows of the next `update`. */
  endsEarly(goesOn: boolean): void {
    this.goesOn = goesOn;
    this.flushSoon();
  }

  /** Find looks for something else, or for nothing. */
  look(looking: Looking | undefined): void {
    this.looking = looking;
    this.flushSoon();
  }

  /** The page brings a row into view, for the app to do once it has the row; undefined: it no longer waits for one. */
  go(reveal: Reveal | undefined): void {
    // A chat's first list may take longer than the page waits.
    if (!reveal && !this.went) return;
    this.going = reveal;
    this.flushSoon();
  }

  /** Metal only: what would move the page's transcript moves the app's. */
  move(move: AppMove): void {
    this.going = withMove(this.going, move);
    this.flushSoon();
  }

  /** The comments, or what they say, are others; undefined: the app shows none. */
  note(noted: Noted | undefined): void {
    if (this.notes.set(noted)) this.flushSoon();
  }

  /** The page brings a comment's words into view; false when the list has not their reply. */
  show(shown: ShownNote): boolean {
    if (!this.reply(shown.source.messageId)) return false;
    this.going = shown;
    this.flushSoon();
    return true;
  }

  /** The list's row with the words of message `id`, or of its copy in an open fold. */
  reply(id: string): MetalRow | undefined {
    const piece = this.byId.get(id) ?? this.byId.get(`${id}:fold`);
    return piece?.laid?.find(({ k, md }) => k === "text" && md);
  }

  /** The theme may have changed: the app is told its colours if they did. */
  recolor(): void {
    this.colors.ask();
    this.flushSoon();
  }

  /** The chat's display or the theme may have changed: the app is told the chat's look if it did. */
  relook(): void {
    this.looks.ask();
    this.flushSoon();
  }

  /** The rows the page laid out are not as it would lay them out now, in a column of another width; with `all`, any row that is
   * read may be one. */
  relaid(all: boolean): void {
    if (all) this.forget();
    else {
      for (const read of this.read.values()) if (read.rows.some(({ face }) => face)) read.row = undefined;
      this.pieces.forEach((piece, at) => {
        if (!piece.rows.some(({ face }) => face)) return;
        piece.epoch = -1;
        this.touch(at);
      });
    }
    this.work();
  }

  /** The host or acpmux answered: the Markdown read without that answer is read again, a slice at a time. */
  answered(): void {
    this.unsure = this.replies.waiting();
    if (this.unsure.length) this.soon();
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
  captured(capture: Capture, rows: MetalRow[], words: Words[]): void {
    const { capture: key, row } = capture;
    const before = this.read.get(key);
    const same = before && sameJson(before.rows, rows) && sameJson(before.words, words);
    this.read.set(key, { row, rows: same ? before.rows : rows, words });
    if (this.unread.get(key)?.row === row) this.unread.delete(key);
    const piece = this.byCapture.get(key);
    if (!piece) return;
    // One that reads as it did changes nothing (a mounted card drawn again): no pass over the chat.
    const moved = !same || piece.waits;
    if (moved) this.place(piece, { ...piece });
    if (piece.laid && piece.laid !== piece.rows) {
      const from = this.pieces.lastIndexOf(piece);
      this.lay([{ from, to: from + 1, pieces: [piece] }]);
    }
    this.late ||= moved;
    if (this.backlog().length && !(moved && this.live.has(key))) this.soon();
    else if (this.late) this.flushSoon();
  }

  /** The transcript's look has another room between its rows. */
  spread(): void {
    const room = transcriptGapScale();
    if (room === this.room) return;
    this.room = room;
    this.lay([{ from: 0, to: this.pieces.length, pieces: [...this.pieces] }]);
    this.flushSoon();
  }

  lastOf(key: string): readonly MetalRow[] {
    return this.read.get(key)?.rows ?? [];
  }

  /** The Markdown row `id` shows. */
  words(id: string): Reply | undefined {
    return this.replies.of(id);
  }

  /** Row `id` of the list. */
  drawn(id: string): MetalRow | undefined {
    return this.list.find(id);
  }

  /** What draws the row that `drawn` is read from; undefined for one that is read from none. */
  captureOf({ id }: MetalRow): Capture | undefined {
    for (let at = this.pieces.length - 1; at >= 0; at -= 1)
      for (const part of this.pieces[at]!.drawn.parts)
        if (isCapture(part) && this.lastOf(part.capture).some((row) => row.id === id)) return part;
    return undefined;
  }

  /** Mounts `capture`, whose row the reader pressed. */
  hold({ capture }: Capture): void {
    this.pressed = [capture, ...this.pressed.filter((key) => key !== capture)].slice(0, HELD);
    this.want();
  }

  /** The transcript's row that `drawn` is a line of. */
  rowOf({ id, row = id }: MetalRow): AcpmuxRow | undefined {
    return this.byId.get(row)?.row;
  }

  /** The colours of a block of a row go with the next call. */
  coloured(ink: MetalInk): void {
    this.ink.push(ink);
    this.flushSoon();
  }

  /** The bytes of a picture go once the rows it is in have the box it is drawn in. */
  pictured(pic: MetalPic): void {
    this.pics.push(pic);
    this.flushSoon();
  }

  /** Runs a press on a drawn row's button, which the app has at `from`. A captured row's button is in its component: that row
   * comes back. A copy says whether it went through. */
  press(id: string, action: string, from?: AppRect): Capture | Copying | void {
    if (action === NEAR) {
      this.replies.near(id);
      this.replies.near(shotsOf(id));
      return undefined;
    }
    const card = action === WRAP && this.list.find(id);
    if (card) {
      flipWrap(card);
      return undefined;
    }
    const plain = id.replace(/#\d+$/, "");
    for (let at = this.pieces.length - 1; at >= 0; at -= 1) {
      const { drawn } = this.pieces[at]!;
      const press = drawn.press.get(plain);
      // One of a waiting message's buttons is in its component, the message's chips are not.
      const has = (row: MetalRow) =>
        row.id === plain && (!press || row.buttons?.some((button) => button.id === action));
      for (const part of drawn.parts) if (isCapture(part) && this.lastOf(part.capture).some(has)) return part;
      if (press) return press(action, from);
    }
    return undefined;
  }

  /** The piece at `at` is not what the list has of it. */
  private touch(at: number): void {
    if (at >= 0) this.stale.push(at);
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

  /** A running command began to serve a page, or stopped. */
  private serve(...pages: (PreviewChips | undefined)[]): void {
    this.pieces.forEach((piece, at) => {
      if (!piece.row.items?.some(({ tool }) => tool && pages.some((page) => page?.byTool.has(tool.id)))) return;
      piece.epoch = -1;
      this.touch(at);
    });
  }

  /** The page's names, helpers or language changed: every Markdown is read again. */
  private reword(): void {
    this.pieces.forEach((piece, at) => {
      if (!piece.words) return;
      piece.epoch = -1;
      this.touch(at);
    });
  }

  /** What a bare `#N` is read by changed: the last turn's, as the chat names something new, or every turn's. */
  private rescope(): void {
    const { pieces, known } = this;
    const references = this.env!.references();
    // There is none for a moment as the transcript goes from one reading of its rows to the next.
    if (!references || references === this.references) return;
    this.references = references;
    const over = known.length - pieces.length;
    for (let at = pieces.length - 1; at >= 0; at -= 1) {
      const { words, scope } = pieces[at]!;
      if (!words) continue;
      const now = this.env!.scopeAt(known, at + over);
      if (now === scope && now?.end !== OPEN) return;
      if (now === scope || this.rescoped(pieces[at]!, now)) continue;
      pieces[at]!.epoch = -1;
      this.touch(at);
    }
  }

  /** Whether `piece` is as it was with another `scope`: a new reading of the chat's rows gives every turn one, and few name a
   * `#N`. What a captured row draws is its component's to say. */
  private rescoped(piece: Piece, scope: ReferenceScope | null): boolean {
    if (piece.drawn.parts.some(isCapture)) return false;
    for (const { id } of piece.own) if (!this.replies.of(id)?.rescope(scope)) return false;
    piece.scope = scope;
    return true;
  }

  /** Looks at the Markdown an answer may have changed, for a slice, the last read first. */
  private recheck(until: number): void {
    while (this.unsure.length && this.ports.clock() <= until) {
      const reply = this.unsure.pop()!;
      const piece = reply.stands ? undefined : this.byId.get(reply.row);
      if (!piece) continue;
      piece.epoch = -1;
      this.touch(this.pieces.lastIndexOf(piece));
    }
    if (this.unsure.length) this.soon();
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
    if (found.news !== newsAt(this.rows, at, this.env!.unread)) return undefined;
    if (found.last !== this.endsChat(at) || !sameActions(row, found.actions, this.env!.actions)) return undefined;
    found.actions = this.env!.actions;
    if (!TURN_KINDS.has(row.kind)) return found;
    return found.turn === this.env!.turn && found.open === this.env!.turnOpen(row.id) ? found : undefined;
  }

  private dateAt(at: number): AcpmuxRow | undefined {
    const row = this.rows[at]!;
    if (row.kind === DATE) return isBubble(this.rows[at + 1]) ? row : undefined;
    const before = row.kind === "user" ? this.rows[at - 1] : undefined;
    return before?.kind === DATE && isBubble(row) ? before : undefined;
  }

  private endsChat(at: number): boolean {
    const { rows } = this;
    return isOverlayFooter(rows[at]!) && isLastFooter(rows[at]!, nextDrawnRow(rows, at));
  }

  private scopeAt(at: number): ReferenceScope | null {
    const { env, rows } = this;
    return env?.markdown ? env.scopeAt(rows, at) : null;
  }

  /** Row `at` as it is drawn now; undefined when its Markdown is not all read by `over`: the next call goes on. */
  private project(at: number, over: () => boolean): Piece | undefined {
    const row = this.rows[at]!;
    const env = this.env!;
    const date = this.dateAt(at);
    const news = newsAt(this.rows, at, env.unread);
    const drawn: Drawn =
      date === row
        ? nothing()
        : (projectRow(row, env, date, news && { ...news, own: isBubble(prevDrawnRow(this.rows, at)) }) ?? {
            parts: [{ capture: row.id, row, whole: true }],
            press: new Map(),
          });
    const turn = TURN_KINDS.has(row.kind);
    const open = turn ? env.turnOpen(row.id) : undefined;
    const scope = this.scopeAt(at);
    const own = (drawn.words ?? []).map((one): Words => {
      // A call's argument is drawn with no repository (conversation/ToolDetail.tsx).
      const options = one.plain ? one.options : { ...one.options, githubRepository: env.repositoryAt(at) };
      return { ...one, options, place: { scope } };
    });
    for (const words of own) if (!this.replies.read(words, row.id, env.markdown!.env, over)) return undefined;
    const before = this.byId.get(row.id);
    const piece: Piece = {
      row,
      mark: undefined,
      above: before?.above,
      date,
      open,
      turn: turn ? env.turn : undefined,
      actions: env.actions,
      last: this.endsChat(at),
      news,
      drawn,
      rows: [],
      waits: false,
      wraps: undefined,
      own,
      words: undefined,
      scope,
      epoch: this.epoch,
      laid: undefined,
    };
    for (const part of drawn.parts)
      if (isCapture(part)) {
        part.scope = scope;
        this.byCapture.set(part.capture, piece);
      }
    this.place(piece, before);
    this.byRow.set(row, piece);
    return piece;
  }

  /** What `piece`'s rows show as Markdown, by row, all of it read. */
  private shown(piece: Piece): Map<string, Reply | undefined> | undefined {
    const env = this.env?.markdown?.env;
    if (!env) return undefined;
    const read = piece.drawn.parts.flatMap((part) =>
      isCapture(part) ? (this.read.get(part.capture)?.words ?? []) : [],
    );
    const all = [...piece.own, ...read];
    piece.words = all.length ? all : undefined;
    return (
      piece.words && new Map(all.map((words) => [words.id, this.replies.read(words, piece.row.id, env, () => false)]))
    );
  }

  /** Fills `piece.rows`, a row that reads the same as `before`'s keeping its object. */
  private place(piece: Piece, before: Piece | undefined): void {
    const kept = new Map(before?.rows.map((row) => [row.id, row]));
    const { id: from } = piece.row;
    const seq = this.env?.recordOf(from) ?? piece.row.seq;
    piece.waits = piece.drawn.parts.some((part) => isCapture(part) && !this.read.has(part.capture));
    const replies = this.shown(piece);
    // The page draws none of a reply that streams until it knows what its first characters open (safeTail.ts).
    const silent = ({ id, k }: MetalRow) => k === "text" && replies?.get(id)?.md?.length === 0;
    const drawn = piece.drawn.parts
      .flatMap((part) => (isCapture(part) ? this.lastOf(part.capture).map((row) => inBox(row, part.run)) : [part]))
      .filter((row) => !silent(row));
    piece.rows = withBox(joined(drawn), from, this.env?.actions.editing).map((drawn, at) => {
      const row: MetalRow = { ...drawn, ...(drawn.id !== from && { row: from }), ...(seq !== undefined && { seq }) };
      if (at === 0 && piece.above !== undefined) row.above = piece.above;
      if (at === 0 && row.k === "head" && piece.news) row.news = piece.news;
      const reply = replies?.get(drawn.id);
      if (row.k === "footer" || row.k === "prompt") {
        if (piece.last && row.quiet) delete row.buttons;
        if (!this.env?.actions.times || !row.buttons) delete row.at;
      }
      // One read from its component does not say it while its Markdown shows.
      if (row.raw !== undefined) row.wrap ??= this.env?.wraps.output(row.text);
      if (reply) {
        // An output's text is what its Raw shows.
        if (row.raw === undefined) delete row.text;
        const { md = [], over } = reply;
        const [only] = md;
        // A prompt's plain words are its `text`; one with no words has no bubble.
        if (md.length === 1 && only?.b === "w" && typeof only.i === "string") row.text = only.i;
        else if (md.length || row.k !== "prompt") row.md = md;
        if (over.length) row.over = over;
        if (reply.asks) row.asks = true;
      }
      const shots = replies?.get(shotsOf(drawn.id));
      const [pictures] = shots?.md ?? [];
      if (pictures?.b === "i" && pictures.items.length) row.pictures = pictures.items;
      if (shots?.asks) row.asks = true;
      const old = kept.get(row.id);
      return old && sameRow(old, row) ? old : row;
    });
    piece.wraps = piece.rows.some((row) => row.wrap !== undefined) ? this.env?.wraps : undefined;
  }

  private work(until?: number): void {
    this.pass(until);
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
  private pass(end?: number): void {
    if (this.stopped || !this.env) return;
    const { rows, pieces, stale } = this;
    const had = pieces.length;
    // The first slice pays for its code being compiled: one row.
    const until = end ?? this.ports.clock() + (had ? SLICE_MS : 0);
    let spent = false;
    const over = () => (spent ||= this.ports.clock() > until);
    // One row at least is done, whatever it costs.
    let projected = 0;
    const look = (at: number): Piece | undefined => {
      const piece = this.piece(at);
      if (piece || (projected > 0 && over())) return piece;
      projected += 1;
      return this.project(at, over);
    };
    // The stale pieces from `first` on, each looked at alone, the last one first; those left for later stay.
    if (stale.length > 1) stale.sort((a, b) => a - b);
    const alone = (first: number, moved: number): Part[] => {
      const parts: Part[] = [];
      for (let at = stale.at(-1); at !== undefined && at >= first; at = stale.at(-1)) {
        const piece = look(at + moved);
        if (!piece) break;
        while (stale.at(-1) === at) stale.pop();
        if (piece !== pieces[at] || piece.laid !== piece.rows) parts.push({ from: at, to: at + 1, pieces: [piece] });
      }
      return parts.reverse();
    };
    const [from, kept] = this.settled();
    // Newest first: they are on screen.
    const after = alone(had - kept, rows.length - had);
    const late = stale.filter((at) => at >= had - kept);
    const next: Piece[] = [];
    const left: number[] = [];
    let at = rows.length - kept - 1;
    for (; at >= from; at -= 1) {
      let piece = look(at);
      if (!piece) {
        // The rest as it last was, or not yet: the app shows nothing of it before it is whole.
        piece = this.held(at);
        if (!piece) break;
        left.push(at);
      }
      next.push(piece);
    }
    const cut = at >= from;
    // New rows under some the list has go in together.
    if (cut && next.length + kept < Math.min(had, rows.length)) {
      this.lay(after);
      this.whole = false;
      return this.soon();
    }
    while (stale.length && (cut || stale.at(-1)! >= from)) stale.pop();
    const before = alone(0, 0);
    const parts = [...before, ...changed(pieces, cut ? 0 : from, had - kept, next.reverse()), ...after];
    this.lay(parts, { rows, end: cut ? at + 1 : 0 });
    const first = rows.length - pieces.length;
    for (const row of left) stale.push(row - first);
    for (const piece of late) stale.push(piece + pieces.length - had);
    this.known = rows;
    this.calm = true;
    this.whole = !cut && !stale.length;
    if (!this.whole) this.soon();
    this.want();
  }

  /** How many pieces at each end were made of the rows that are there now. */
  private settled(): [number, number] {
    if (!this.calm) return [0, 0];
    const { rows, known, pieces } = this;
    const shorter = Math.min(rows.length, pieces.length);
    let from = 0;
    if (pieces.length === known.length) while (from < shorter && rows[from] === known[from]) from += 1;
    // What a footer is follows from the next row that draws something.
    while (from > 0 && nextDrawnRow(rows, from - 1) !== rows[from]) from -= 1;
    let kept = 0;
    const most = shorter - from;
    while (kept < most && rows[rows.length - 1 - kept] === known[known.length - 1 - kept]) kept += 1;
    // A bubble draws the date over it, so the row beside one that changed is looked at too.
    return [Math.max(0, from - 1), Math.max(0, kept - 1)];
  }

  private soon(): void {
    if (this.scheduled) return;
    this.scheduled = true;
    this.ports.later(() => {
      this.scheduled = false;
      this.step();
    });
  }

  /** One slice of what was left. */
  private step(): void {
    if (this.stopped) return;
    const until = this.ports.clock() + SLICE_MS;
    if (this.unsure.length) this.recheck(until);
    const older = this.whole ? this.backlog() : [];
    if (older.length && !this.stale.length)
      this.mount([...this.wanted.filter((one) => this.live.has(one.capture)), ...older]);
    else this.work(until);
    if (this.pics.length) this.flushSoon();
  }

  /** Puts each of `now`, in order, in place of the pieces it names, under the rows `older` that have no piece yet. */
  private lay(now: readonly Part[], older: Older = this.older()): void {
    const { pieces } = this;
    if (!now.length) return;
    const parts = spaced(pieces, now, older);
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
    const gone: Piece[] = [];
    for (const { from: start, to } of parts)
      for (const piece of pieces.slice(start, to)) {
        piece.laid = undefined;
        if (this.byId.get(piece.row.id) === piece) this.byId.delete(piece.row.id);
        gone.push(piece);
      }
    for (const { pieces: placed } of parts)
      for (const piece of placed) {
        piece.laid = piece.rows;
        this.byId.set(piece.row.id, piece);
        for (const part of piece.drawn.parts)
          if (isCapture(part) && this.read.get(part.capture)?.row !== part.row) this.unread.set(part.capture, part);
      }
    for (const { row, words } of gone)
      if (words && !this.byId.has(row.id)) for (const { id } of words) this.replies.forget(id);
    for (const { from: start, to, pieces: placed } of parts.reverse()) replace(pieces, start, to - start, placed);
    this.list.change(changes);
    this.list.end(under(pieces, older));
  }

  private older(): Older {
    return { rows: this.known, end: this.known.length - this.pieces.length };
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
    for (const key of this.pressed) {
      const piece = this.byCapture.get(key);
      const part = piece?.laid && piece.drawn.parts.find((one) => isCapture(one) && one.capture === key);
      if (part && isCapture(part) && !newest.includes(part)) newest.push(part);
    }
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
    const settled = !this.unsure.length && !this.stale.length;
    const extra: Extra = {
      ink: firstOf(this.ink, ({ runs }) => runs.length, INK_AT_ONCE),
      pics: settled ? firstOf(this.pics, ({ data = "" }) => data.length, PICS_AT_ONCE) : undefined,
      find: this.started || ops.length ? this.found() : undefined,
      go: this.goes(),
      notes: this.started || ops.length ? this.notes.next() : undefined,
      ...this.equations.take(ops, this.list.length, this.generation),
    };
    // A list's first batch carries them; they alone send a batch only once the app has a list.
    const colors = this.colors.next(this.batch === 0);
    const look = this.looks.next(this.batch === 0);
    const { faces } = this.ports;
    if (colors && this.batch > 0 && faces?.recolor() === false) queueMicrotask(() => this.relaid(false));
    const paints = faces?.next(this.batch === 0);
    const goesOn = this.goesOn !== (this.batch > 0 && this.toldGoesOn) || undefined;
    const news = extra.ink ?? extra.pics ?? extra.find ?? extra.go ?? extra.notes ?? extra.math;
    const more = news ?? (this.started ? (colors ?? look ?? paints ?? goesOn) : undefined);
    if (!ops.length && !more && !(this.open && this.whole) && !(this.sent && this.started)) return;
    if (extra.go) [this.gone, this.going] = [this.going, undefined];
    if (colors) this.colors.sent(colors);
    if (look) this.looks.sent(look);
    if (paints) faces?.sent(paints);
    this.toldGoesOn = this.goesOn;
    this.started = true;
    this.busy = true;
    this.open = !this.whole;
    void this.deliver(ops, this.list.length, this.open, extra, {
      ...(colors && { colors }),
      ...(look && { look }),
      ...(paints && { paints }),
      ...(goesOn && { goesOn: this.goesOn }),
    });
  }

  private goes(): MetalGo | undefined {
    const { going } = this;
    if (!going || !this.whole) return undefined;
    return "source" in going ? this.notes.go(going) : goNow(going, this.rows, (at) => this.pieces[at]?.laid);
  }

  /** The list's rows of transcript row `id`, or of the edited-files card that has its id. */
  private laidFor(id: string, card: boolean): MetalRow[] | undefined {
    const is = ({ row }: Piece) => row.id === id && Boolean(row.ended) === card;
    const newest = this.byId.get(id);
    return (newest && is(newest) ? newest : this.pieces.find(is))?.laid;
  }

  /** What to tell the app of Find; undefined when it knows. */
  private found(): MetalFind | undefined {
    const { row, ...looked } = this.looking ?? CLOSED_LOOK;
    const rows = row && this.laidFor(row.id, row.card);
    const find: MetalFind = { ...looked, ...(rows?.length && { rows: [rows[0]!.id, rows.at(-1)!.id] as const }) };
    if (sameJson(find, this.finds)) return undefined;
    this.finds = find;
    return find;
  }

  /** `open`: older rows follow (`work`), so the app waits to show these. */
  private async deliver(ops: MetalOp[], count: number, open: boolean, extra: Extra, page: PageNews): Promise<void> {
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
          ...(at === 0 && page),
          ...(at === parts.length - 1 && extra),
        });
      } catch {
        reply = { resync: true };
      }
      if (this.stopped) return;
      if (reply?.resync) break;
      if (this.went) this.refused = 0;
      this.went ||= !more;
    }
    this.busy = false;
    if (reply?.resync) {
      this.refused += 1;
      if (this.refused === REFUSALS) {
        this.stop();
        this.mount([]);
        return this.ports.gaveUp();
      }
      this.resync();
      if (extra.go) this.going ??= this.gone;
    }
    this.send();
  }

  /** The app lost its place: a new list from the start. */
  resync(): void {
    this.generation += 1;
    this.batch = 0;
    this.list.restart();
    this.finds = CLOSED;
    this.notes.forget();
    this.colors.forget();
    this.looks.forget();
    this.open = false;
    this.went = false;
  }
}

type Extra = Pick<MetalBatch, "ink" | "pics" | "find" | "go" | "notes" | "math" | "fonts">;
/** What the app is told of the page beside the rows (told.ts), on a batch's first part. */
type PageNews = Pick<MetalBatch, "colors" | "look" | "paints" | "goesOn">;
const CLOSED: MetalFind = { q: "" };
const CLOSED_LOOK: Looking = CLOSED;

/** Takes the first of `waiting` to send, one at least, `most` of them in all by their `size`; undefined when none waits. */
function firstOf<One>(waiting: One[], size: (one: One) => number, most: number): One[] | undefined {
  let end = 0;
  for (let sum = 0; end < waiting.length && sum < most; end += 1) sum += size(waiting[end]!);
  return end > 0 ? waiting.splice(0, end) : undefined;
}

/** Rows that also read `MetalTurnEnv`: a turn's header and its footer, and a render call's card. */
const TURN_KINDS = new Set([WORKED, WORKING, "turnSummary", RENDER]);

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

/** A message that waits: what its component says of its own row (readRow.ts `status`) is put on it, and no time. */
function joined(rows: MetalRow[]): MetalRow[] {
  const [own, said] = rows.filter(({ k }) => k === "prompt");
  if (!own || !said) return rows;
  const { at: _, buttons: usual, ...prompt } = own;
  const buttons = said.buttons ?? usual;
  const now: MetalRow = { ...prompt, ...(buttons?.length && { buttons }) };
  return rows.flatMap((row) => (row === said ? [] : row === own ? now : row));
}

const inBox = (row: MetalRow, run: string[] | undefined): MetalRow =>
  run === undefined ? row : { ...row, run: [...run, ...(row.run ?? [])] };
