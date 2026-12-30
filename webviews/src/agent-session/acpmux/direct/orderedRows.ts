import type { AcpmuxBackgroundTurn, AcpmuxRow } from "../model";
import { rowFrameKey, SINCE_DIVIDER } from "../model";
import { BACKGROUND_TURN, backgroundTurnRowId } from "../conversation/backgroundTurns";
import { isVisiblyEmptyMessage } from "../conversation/visibleMessage";
import {
  markPullRequestActivityVersion,
  markPullRequestCommandVersion,
  markTranscriptSummaryVersion,
  pullRequestRowKey,
} from "../summary/transcriptPullRequests";
import { markOneRowChange } from "../rowChanges";
import { BackgroundSpans } from "./backgroundSpans";
import { noteKeptPrefix, noteKeptSuffix } from "../conversation/prefixFlatMap";
import { RowUpdates } from "../rowUpdates";
import { publishRowSeq, RowSeq } from "../rowSeq";

/// More than one slot of the kept order changed, or it was rebuilt (`OrderedRows.changedSlot`).
const MANY_SLOTS = Symbol("many");

/// Whether two texts are one message at different completeness: one holds the other's opening or
/// ending whole (40+ characters), and the shorter is at least half as long, so a short reply never
/// matches part of a long one, nor two replies a common first line. Linear; under 8 characters, only itself.
/// Takes trimmed texts (``adoptFrames`` trims each once).
function sameTrimmed(x: string, y: string): boolean {
  if (!x || !y) return false;
  if (x === y) return true;
  const [short, long] = x.length <= y.length ? [x, y] : [y, x];
  if (short.length < 8 || short.length * 2 < long.length) return false;
  const holds = (text: string, other: string) => text.includes(other.slice(0, 40)) || text.includes(other.slice(-40));
  return holds(long, short) || holds(short, long);
}

/// Transcript rows in the daemon's event order: each row keeps the seq of the event that made it,
/// so wall clocks never put a prompt under its reply. A row made without an event (prompt sending or
/// failed, notice, typing row) orders after the events seen so far; a lag rebuild, which replays
/// older events, moves it after them again.
export class OrderedRows extends Map<string, AcpmuxRow> {
  /// Whole-chat sorts, counted per update by longChatCost.test.ts.
  static sorts = 0;
  /// Snapshot arrays (`sorted()` copies) made; the streaming bench reads it per chunk (rowSeq.test.ts), the count RowSeq readers ratchet down.
  static arraysBuilt = 0;
  /// Tests: check each published RowSeq against its snapshot array (O(n) a snapshot).
  static verifyRowSeq = typeof process !== "undefined" && process.env?.CMUX_VERIFY_ROW_SEQ === "1";
  private readonly order = new Map<string, number>();
  /// Highest `order` of any row (kept past delete, reset by clear): a background started record at or past it claims no held row, so `openBackground` reads none.
  private highestOrder = Number.NEGATIVE_INFINITY;
  private putOrder(id: string, order: number): void {
    this.order.set(id, order);
    if (order > this.highestOrder) this.highestOrder = order;
  }
  /// Newest event that wrote each streamed reply (`assistant`) when it differs from the maker: a reply left mid-stream goes on past where the person left (`placeAfter`).
  private readonly lastWrite = new Map<string, number>();
  private readonly local = new Set<string>();
  /// Where each pane-made row with no record yet (a sent prompt) sorted when made. A steer keeps it once its record comes (`keepSentPlace`), also when a rebuild remakes the row. Kept past delete for that rebuild; gone with `clear`.
  private readonly sentPlaces = new Map<string, number>();
  private made = 0;
  /// The sequence number of the event being reduced.
  current: number | undefined;
  /// The newest event reduced so far.
  private latest = 0;
  /// Rows in order as of the last ``sorted()`` and each one's index: a snapshot of a long chat with only in-place changes copies this instead of re-sorting.
  private ordered: AcpmuxRow[] | undefined;
  private orderedIndex = new Map<string, number>();
  /// Array handed to snapshots. Metadata-only emits reuse this reference so derived rows stay memoized.
  private snapshot: AcpmuxRow[] | undefined;
  /// The one slot of `ordered` written in place since `snapshot` (MANY_SLOTS for any other change): the next snapshot says so (rowChanges.ts `markOneRowChange`), so the pane reads that row alone.
  private changedSlot: number | typeof MANY_SLOTS | undefined;
  /// First slot of `ordered` any change since `snapshot` could have touched (MANY_SLOTS when rebuilt or moved): the next snapshot reports rows before it as the last one's (prefixFlatMap.ts `noteKeptPrefix`), so per-snapshot passes (markRows, sessionEdits, startedNames, prefixFlatMap) start there without walking the chat. A tool call's start is a new end slot, its end an in-place write.
  private firstChanged: number | typeof MANY_SLOTS | undefined;
  /// Trailing slots of `ordered` guaranteed identical to `published` after an older-page prepend: published via `noteKeptSuffix` so row-local passes skip the retained suffix.
  private keptSuffix: number | undefined;
  /// Last snapshot handed out, which the next one's change is from.
  private published: AcpmuxRow[] | undefined;
  /// RowSeq published beside `published` (rowSeq.ts): the next copies only what changed.
  private publishedSeq: RowSeq<AcpmuxRow> | undefined;
  private pullRequestActivityVersion = Symbol();
  private pullRequestCommandVersion = Symbol();
  private transcriptSummaryVersion = {};
  private readonly artifactUpdates = new RowUpdates((id) => this.get(id));
  /// Turns the agent ran on its own (acpmux `background_turn`): each one's started and ended record seqs, once heard. A row made by an event between them is that turn's (`inBackground`). An ended record heard first waits in `backgroundEnds`.
  private readonly backgroundSpans = new BackgroundSpans();
  private readonly backgroundClaims = new Map<string, string[]>();
  private readonly backgroundEnds = new Map<string, { seq: number; turn: AcpmuxBackgroundTurn }>();
  /// Each background turn's reply rows, in order (`markBackgroundRows`).
  private readonly backgroundReplies = new Map<string, string[]>();

  /// Background turn `turn`'s reply words in order; "" for none.
  backgroundReply(turn: string): string {
    const words: string[] = [];
    for (const id of this.backgroundReplies.get(turn) ?? []) {
      const row = this.get(id);
      if (row?.kind === "assistant" && row.inBackground === turn && !isVisiblyEmptyMessage(row))
        words.push(row.text!.trim());
    }
    return words.join("\n\n");
  }

  /// A background turn's started record at `seq`: how it ended if its ended record came first, and whether rows made before this record was heard draw something (`hasRows`).
  openBackground(id: string, seq: number): { ended?: AcpmuxBackgroundTurn; hasRows: boolean } {
    if (this.backgroundSpans.get(id)) return { hasRows: false };
    const ended = this.backgroundEnds.get(id);
    this.backgroundSpans.add({ id, from: seq, to: ended?.seq });
    this.backgroundEnds.delete(id);
    let hasRows = false;
    const claimed: string[] = [];
    // A live start (no held row newer) claims none, so reads no row of a long chat.
    if (seq >= this.highestOrder) return { ended: ended?.turn, hasRows };
    // An older page read later: rows its events made before this record was heard are the turn's too.
    for (const [rowId, order] of this.order) {
      if (this.local.has(rowId) || order <= seq || (ended !== undefined && order >= ended.seq)) continue;
      const row = this.get(rowId);
      if (!row || row.kind === BACKGROUND_TURN || row.kind === "user" || row.inBackground === id) continue;
      if (this.promptsReply(rowId, row, id)) continue;
      const tagged = { ...row, inBackground: id };
      claimed.push(rowId);
      if (!isVisiblyEmptyMessage(tagged)) hasRows = true;
      if (row.kind === "assistant") {
        const replies = this.backgroundReplies.get(id);
        if (replies) replies.push(rowId);
        else this.backgroundReplies.set(id, [rowId]);
      }
      super.set(rowId, tagged);
      const at = this.orderedIndex.get(rowId);
      if (this.ordered && at !== undefined) {
        this.ordered[at] = tagged;
        this.trimKeptSuffix(at, this.ordered.length);
      } else this.keptSuffix = undefined;
      this.snapshot = undefined;
      this.changedSlot = MANY_SLOTS;
      this.changedFrom(this.ordered && at !== undefined ? at : MANY_SLOTS);
      this.transcriptSummaryVersion = {};
    }
    if (!ended && claimed.length) this.backgroundClaims.set(id, claimed);
    return { ended: ended?.turn, hasRows };
  }

  /// A row of background turn `turn` that draws something: its line opens to it. Replies are kept by id (a few per turn) for the call their reaction goes onto.
  private markBackgroundRows(turn: string, row: AcpmuxRow): void {
    if (row.kind === "assistant") {
      const replies = this.backgroundReplies.get(turn);
      if (!replies) this.backgroundReplies.set(turn, [row.id]);
      else if (!replies.includes(row.id)) replies.push(row.id);
    }
    if (isVisiblyEmptyMessage(row)) return;
    const id = backgroundTurnRowId(turn);
    const line = this.get(id);
    if (!line?.background || line.background.hasRows) return;
    this.set(id, { ...line, version: line.version + 1, background: { ...line.background, hasRows: true } });
  }

  /// A background turn's ended record at `seq`, saying how it ended (`turn`).
  closeBackground(seq: number, turn: AcpmuxBackgroundTurn): void {
    const span = this.backgroundSpans.get(turn.id);
    // A span a prompt already closed (`openBackgroundsBefore`) keeps that end: acpmux's later ended record says how the turn ended but never takes the prompt's rows back.
    if (span) this.backgroundSpans.close(turn.id, seq);
    else this.backgroundEnds.set(turn.id, { seq, turn });
    // An older page's start can arrive before its end while newer rows are held; the start attributed them provisionally, the end bounds it.
    const claimed = this.backgroundClaims.get(turn.id) ?? [];
    this.backgroundClaims.delete(turn.id);
    for (const id of claimed) {
      const row = this.get(id);
      if (row?.inBackground !== turn.id || this.orderOf(id) < seq) continue;
      const { inBackground: _background, ...untagged } = row;
      const owner = this.backgroundAt(this.orderOf(id));
      const restored = owner === undefined ? untagged : { ...untagged, inBackground: owner };
      super.set(id, restored);
      const at = this.orderedIndex.get(id);
      if (this.ordered && at !== undefined) {
        this.ordered[at] = restored;
        this.trimKeptSuffix(at, this.ordered.length);
      } else this.keptSuffix = undefined;
      this.snapshot = undefined;
      this.changedSlot = MANY_SLOTS;
      this.changedFrom(this.ordered && at !== undefined ? at : MANY_SLOTS);
      this.transcriptSummaryVersion = {};
    }
    const replies = this.backgroundReplies.get(turn.id);
    if (replies)
      this.backgroundReplies.set(
        turn.id,
        replies.filter((id) => this.get(id)?.inBackground === turn.id),
      );
  }

  /// Background turns open at `seq`: started before it, no ended record heard.
  openBackgroundsBefore(seq: number): string[] {
    return this.backgroundSpans.openBefore(seq);
  }

  /// Whether a reply row is a prompt's turn's own whatever span its event falls in: acpmux names a reply's row by a segment starting with its turn, or "-" for an agent-run turn (hub/stream.rs `before_agent_update`). A background finish's turn is bracketed by the pane (bgDoneNotice.ts), so its replies stay its own.
  private promptsReply(id: string, row: AcpmuxRow, turn: string): boolean {
    if (row.kind !== "assistant" || turn.startsWith("bg-done-")) return false;
    const owner = /^assistant-([^.]+)\.[^.]+\.\d+$/.exec(id)?.[1];
    return owner !== undefined && owner !== "-";
  }

  /// The background turn an event at `order` belongs to.
  private backgroundAt(order: number): string | undefined {
    return this.backgroundSpans.at(order);
  }

  /// Restores the earlier object of each row a rebuild remade unchanged (same kind, version, plain fields; a turn's totals change with earlier folds, not version), so object-keyed state (heights, memoized rows, reused turns) survives, e.g. paging older history. A background turn's line is compared whole: how it ended is in `background`, and a prompt-ended line whose result arrived late has the same version either way.
  keepSame(previous: ReadonlyMap<string, AcpmuxRow>): void {
    const plainSame = (a: AcpmuxRow, b: AcpmuxRow) => {
      for (const key in a) {
        if (!Object.prototype.hasOwnProperty.call(a, key)) continue;
        const k = key as keyof AcpmuxRow;
        const av = a[k];
        if (typeof av !== "object" && av !== b[k]) return false;
      }
      for (const key in b) {
        if (!Object.prototype.hasOwnProperty.call(b, key) || Object.prototype.hasOwnProperty.call(a, key)) continue;
        const k = key as keyof AcpmuxRow;
        const av = a[k];
        if (typeof av !== "object" && av !== b[k]) return false;
      }
      return sameBackgroundTurn(a.background, b.background);
    };
    let changed = false;
    // Only rows `previous` holds can be kept (a rebuild past a cut passes refolded ones).
    for (const [id, old] of previous) {
      const row = this.get(id);
      if (!row || old === row || old.kind !== row.kind || old.version !== row.version || !plainSame(old, row)) continue;
      super.set(id, old);
      const at = this.orderedIndex.get(id);
      if (this.ordered && at !== undefined) this.ordered[at] = old;
      changed = true;
    }
    if (changed) {
      this.snapshot = undefined;
      this.changedSlot = MANY_SLOTS;
      this.firstChanged = MANY_SLOTS;
      this.keptSuffix = undefined;
    }
  }

  /// Frame each message remade under a new id keeps drawing in (``adoptFrames``).
  private readonly frames = new Map<string, string>();
  /// Reverse index of `frames` (frame -> holder id), keeping `releaseFrame` O(1).
  private readonly frameHolders = new Map<string, string>();

  private setFrame(holder: string, frame: string): void {
    const previous = this.frames.get(holder);
    if (previous !== undefined && this.frameHolders.get(previous) === holder) this.frameHolders.delete(previous);
    this.frames.set(holder, frame);
    this.frameHolders.set(frame, holder);
  }

  private deleteFrame(holder: string): void {
    const frame = this.frames.get(holder);
    if (frame === undefined) return;
    this.frames.delete(holder);
    if (this.frameHolders.get(frame) === holder) this.frameHolders.delete(frame);
  }

  private clearFrames(): void {
    this.frames.clear();
    this.frameHolders.clear();
  }
  /// Running turn's rows from the open read, by id, with how many items were read: each row written carries it as `readAtOpen` (client's `noteReadWork`). Client's, so a refold keeps it.
  readAtOpen: ReadonlyMap<string, number> | undefined;

  /// Rewrites `ids` so each carries the current `readAtOpen`.
  restampRead(ids: Iterable<string>): void {
    for (const id of ids) {
      const row = this.get(id);
      if (row) this.set(id, row, false);
    }
  }

  /// Keeps each prompt and reply a rebuild remade under a new id drawing in its old element. A reply's id is its first held chunk, so a turn repaired from stored records (`checkFinishedTurn`, lag reread), an older page or a reconnect replay renames it; as a new frame it unmounted and faded in again while id-keyed tool calls stayed (Leo, 2026-11-11: "it keeps
  /// showing and then hiding, and then showing and then hiding your responses, or my responses").
  /// Each gone message gives its frame to the new message of its kind whose words it holds or that holds its words, nearest in length (an older page brings many new replies; only one is the cut one); later updates keep the frame (``set``). Gone and new messages are few; a page naming no shown message again leaves none gone and returns at once.
  adoptFrames(previous: ReadonlyMap<string, AcpmuxRow>): void {
    const gone: AcpmuxRow[] = [];
    for (const row of previous.values()) {
      if ((row.kind === "user" || row.kind === "assistant") && !this.has(row.id)) gone.push(row);
    }
    // Written outside any event: the row keeps its place and last write.
    const current = this.current;
    this.current = undefined;
    // A frame whose own row came back is that row's again: two rows never share a frame.
    if (this.frames.size > 0) {
      for (const [id, frame] of this.frames) {
        if (this.has(id) && !this.has(frame)) continue;
        this.deleteFrame(id);
        const row = this.get(id);
        if (row?.frame === frame) this.set(id, { ...row, frame: undefined });
      }
    }
    if (gone.length === 0) {
      this.current = current;
      return;
    }
    const fresh: AcpmuxRow[] = [];
    const texts: string[] = [];
    // Frames in use now. `previous` includes rows shown before a reset, which may name a frame a row since took; a frame in use is never reassigned.
    const inUse = new Set<string>();
    for (const row of this.values()) {
      inUse.add(rowFrameKey(row));
      if ((row.kind === "user" || row.kind === "assistant") && row.frame === undefined && !previous.has(row.id)) {
        fresh.push(row);
        texts.push(row.text?.trim() ?? "");
      }
    }
    for (const old of gone) {
      const frame = rowFrameKey(old);
      if (inUse.has(frame)) continue;
      const text = old.text?.trim() ?? "";
      const length = text.length;
      if (length === 0) continue;
      let best: AcpmuxRow | undefined;
      let bestLength = 0;
      // A tie goes to the newer row: the one a rebuild named anew is the newest copy.
      for (let at = 0; at < fresh.length; at += 1) {
        const row = fresh[at]!;
        const other = texts[at]!;
        const shorter = Math.min(length, other.length);
        if (
          row.kind !== old.kind ||
          (other.length !== length && (shorter < 8 || shorter * 2 < Math.max(length, other.length))) ||
          this.frames.has(row.id) ||
          !sameTrimmed(text, other) ||
          (best && Math.abs(other.length - length) > Math.abs(bestLength - length))
        )
          continue;
        best = row;
        bestLength = other.length;
      }
      if (!best) continue;
      inUse.add(frame);
      this.setFrame(best.id, frame);
      this.set(best.id, best);
    }
    this.current = current;
  }

  /// Rows drawing in `frame` give it up and draw in their own (``adoptFrames``'s rule: two rows never share a frame).
  private releaseFrame(frame: string): void {
    const holder = this.frameHolders.get(frame);
    if (holder === undefined) return;
    this.frameHolders.delete(frame);
    this.frames.delete(holder);
    const row = this.get(holder);
    if (row?.frame !== frame) return;
    // Written outside any event: the row keeps its place and last write.
    const current = this.current;
    this.current = undefined;
    try {
      this.set(holder, { ...row, frame: undefined }, false);
    } finally {
      this.current = current;
    }
  }

  // Producers identify stream progress from the event, even when its row retains settled tools.
  override set(id: string, row: AcpmuxRow, summaryChanged = !row.streaming): this {
    const adopted = this.frames.get(id);
    if (adopted !== undefined && row.frame !== adopted) row = { ...row, frame: adopted };
    // A row coming back under the id another row adopted as its frame (a second load replaying the
    // original records) takes its frame back: two rows sharing a React key leave orphaned rows
    // drawn over the transcript.
    if (this.frames.size > 0 && !this.has(id)) this.releaseFrame(id);
    const read = this.readAtOpen?.get(id);
    if (row.readAtOpen !== read) {
      if (read === undefined) {
        const { readAtOpen: _read, ...rest } = row;
        row = rest;
      } else row = { ...row, readAtOpen: read };
    }
    const known = this.order.has(id);
    const previous = this.get(id);
    const unchanged = known && previous === row;
    if (!unchanged && pullRequestRowKey(previous) !== pullRequestRowKey(row, true, previous)) {
      this.pullRequestActivityVersion = Symbol();
      if (row.kind === "activity") this.pullRequestCommandVersion = Symbol();
    }
    if (!unchanged && (!known || summaryChanged)) this.transcriptSummaryVersion = {};
    if (!unchanged) this.snapshot = undefined;
    if (!known) {
      if (this.current !== undefined) {
        this.putOrder(id, this.current);
        this.latest = Math.max(this.latest, this.current);
      } else {
        const place = this.latest + 0.5 + (this.made += 1e-6);
        this.putOrder(id, place);
        this.local.add(id);
        if (!this.sentPlaces.has(id)) this.sentPlaces.set(id, place);
      }
    } else if (this.current !== undefined) {
      this.latest = Math.max(this.latest, this.current);
      if (row.kind === "assistant") this.lastWrite.set(id, this.current);
      if (!unchanged && this.current > (this.order.get(id) ?? Infinity)) this.noteChange(id, this.current);
    }
    // A row made by a background turn's event is that turn's, whoever updates it later. A prompt never is: it starts its own turn (acpmux ends the background turn first).
    let turn: string | undefined;
    if (this.backgroundSpans.size && row.kind !== BACKGROUND_TURN && row.kind !== "user" && !this.local.has(id)) {
      turn = this.backgroundAt(this.order.get(id)!);
      if (turn !== undefined && this.promptsReply(id, row, turn)) turn = undefined;
      if (turn !== undefined && row.inBackground !== turn) row = { ...row, inBackground: turn };
    }
    if (!known && this.prepending && (this.order.get(id) ?? Infinity) < this.prepending.below)
      this.prepending.made.push(id);
    if (this.ordered && !unchanged) this.keepOrdered(id, row, known);
    if (this.prepending) {
      if (previous !== undefined) {
        if (!this.prependCreated.has(id) && !this.prependSaved.has(id)) this.prependSaved.set(id, previous);
      } else {
        this.prependCreated.add(id);
      }
    }
    if (row.kind === "compaction") this.compactionIds.add(id);
    else if (previous?.kind === "compaction") this.compactionIds.delete(id);
    if (row.backgroundTask) this.backgroundTaskIds.add(id);
    else if (previous?.backgroundTask) this.backgroundTaskIds.delete(id);
    this.indexToolCalls(id, previous, row);
    if (
      previous !== row &&
      !(
        previous?.kind === "user" &&
        row.kind === "user" &&
        previous.promptId === row.promptId &&
        (previous.steer !== undefined) === (row.steer !== undefined)
      )
    ) {
      this.notePromptId(previous, -1);
      this.notePromptId(row, 1);
    }
    super.set(id, row);
    if (!unchanged) this.artifactUpdates.note(row, this.current ?? this.order.get(id) ?? row.at);
    if (turn !== undefined) this.markBackgroundRows(turn, row);
    return this;
  }

  /// Updates the kept order for `row`: in its slot if only content changed, appended if it sorts after every row, else ``sorted()`` re-sorts.
  private keepOrdered(id: string, row: AcpmuxRow, known: boolean): void {
    const ordered = this.ordered!;
    const index = this.orderedIndex.get(id);
    // An older page's row while it folds (`beginPrepend`) waits to be merged; held rows' order stands.
    const prepend = this.prepending;
    if (prepend && index === undefined && (this.order.get(id) ?? Infinity) < prepend.below) {
      if (!known) prepend.pending.push(id);
      this.changedSlot = MANY_SLOTS;
      this.firstChanged = MANY_SLOTS;
      return;
    }
    if (known && index !== undefined && (ordered[index]!.at === row.at || this.ownsSlot(index))) {
      ordered[index] = row;
      this.changedSlot = this.changedSlot === undefined || this.changedSlot === index ? index : MANY_SLOTS;
      this.changedFrom(index);
      this.trimKeptSuffix(index, ordered.length);
      return;
    }
    this.changedSlot = MANY_SLOTS;
    this.keptSuffix = undefined;
    const last = ordered.at(-1);
    const order = this.order.get(id) ?? 0;
    const lastOrder = last ? (this.order.get(last.id) ?? 0) : -Infinity;
    if (!known && (order > lastOrder || (order === lastOrder && row.at >= last!.at))) {
      this.orderedIndex.set(id, ordered.length);
      this.changedFrom(ordered.length);
      ordered.push(row);
      return;
    }
    this.ordered = undefined;
    this.pullRequestActivityVersion = Symbol();
    this.pullRequestCommandVersion = Symbol();
    this.transcriptSummaryVersion = {};
  }

  /// Notes a change at slot `index` of the kept order (MANY_SLOTS: anywhere).
  private changedFrom(index: number | typeof MANY_SLOTS): void {
    const first = this.firstChanged;
    this.firstChanged =
      index === MANY_SLOTS || first === MANY_SLOTS ? MANY_SLOTS : first === undefined ? index : Math.min(first, index);
  }

  /// Shrinks `keptSuffix` so it never includes slot `at` (which was just rewritten in place).
  private trimKeptSuffix(at: number, orderedLength: number): void {
    if (this.keptSuffix === undefined) return;
    const remaining = orderedLength - 1 - at;
    this.keptSuffix = remaining > 0 ? Math.min(this.keptSuffix, remaining) : undefined;
  }

  /// Whether the row at `index` sorts by its event alone, so a time change (the tie-break, moved by streamed deltas) cannot move it.
  private ownsSlot(index: number): boolean {
    const ordered = this.ordered!;
    const order = this.order.get(ordered[index]!.id);
    const before = ordered[index - 1];
    const after = ordered[index + 1];
    return (!before || this.order.get(before.id) !== order) && (!after || this.order.get(after.id) !== order);
  }

  /// Moves `id` after every row of the event being reduced, before the next event's: a steer its stopped turn never read goes below that turn's end (`deferLateSteers`).
  placeAfterCurrent(id: string): void {
    if (!this.has(id) || this.current === undefined) return;
    this.putOrder(id, this.current + 0.25);
    this.local.delete(id);
    this.pullRequestActivityVersion = Symbol();
    this.pullRequestCommandVersion = Symbol();
    this.transcriptSummaryVersion = {};
    this.ordered = undefined;
    this.keptSuffix = undefined;
    this.snapshot = undefined;
  }

  /// Where "New since you looked" goes for a person who had seen through event `seq`: right after it, or before a reply that started at or before it and streamed past, so the rest reads as new. One pass over rows, only when the line is placed.
  placeAfter(seq: number): number {
    let place = seq + 0.5;
    for (const [id, last] of this.lastWrite) {
      const first = this.order.get(id);
      if (first !== undefined && first <= seq && last > seq) place = Math.min(place, first - 0.25);
    }
    return place;
  }

  /// The event that made row `id` (or the one just before where it sorts): what a kept place reads the
  /// page around on a reopen. Pane-local rows and the divider have none.
  madeAt(id: string): number | undefined {
    const first = this.order.get(id);
    if (first === undefined || this.local.has(id) || id === SINCE_DIVIDER) return undefined;
    const seq = Math.floor(first);
    return Number.isSafeInteger(seq) && seq > 0 ? seq : undefined;
  }

  /// Newest event that made or wrote row `id`. Pane-local rows and the divider have none to count as seen.
  seqOf(id: string): number | undefined {
    const first = this.order.get(id);
    if (first === undefined || this.local.has(id) || id === SINCE_DIVIDER) return undefined;
    return Math.max(Math.floor(first), this.lastWrite.get(id) ?? -1);
  }

  /// Counts agent turns written after a persisted seen cursor; a still-streaming reply counts as one so the return marker covers an unfinished turn.
  turnsAfter(seq: number): number {
    let turns = 0;
    let writing = false;
    for (const [id, row] of this) {
      const through = this.seqOf(id);
      if (through === undefined || through <= seq) continue;
      if (row.kind === "turnSummary") turns += 1;
      else if (row.kind === "assistant" || row.kind === "activity") writing = true;
    }
    return turns || (writing ? 1 : 0);
  }

  /// Sets `row` to sort at `place` (`placeAfter`): "New since you looked" (`SINCE_DIVIDER`), which no event makes.
  setAt(place: number, row: AcpmuxRow): void {
    if (this.order.get(row.id) !== place) {
      this.putOrder(row.id, place);
      this.local.delete(row.id);
      this.ordered = undefined;
      this.keptSuffix = undefined;
      this.transcriptSummaryVersion = {};
    } else if (this.ordered) {
      // Same place, new content (a recap arrived or was dismissed): its slot of the kept order too.
      const at = this.orderedIndex.get(row.id);
      if (at === undefined) {
        this.ordered = undefined;
        this.keptSuffix = undefined;
      } else {
        this.ordered[at] = row;
        this.trimKeptSuffix(at, this.ordered.length);
      }
    }
    super.set(row.id, row);
    this.snapshot = undefined;
    this.changedSlot = MANY_SLOTS;
    this.firstChanged = MANY_SLOTS;
  }

  /// Place `id` sorts at: its event's seq, or just after the events seen before it.
  orderOf(id: string): number {
    return this.order.get(id) ?? Infinity;
  }

  /// Each write of a row by a later record than its maker, in record order: record seq and row id. Folding forward appends; a refold past a cut or older page adds nothing (writes are already here or older than any cut). A reply's chunks take one entry.
  private changeSeqs: number[] = [];
  private changeIds: string[] = [];
  /// Where each changed row sorts (its maker's seq), kept so a row a later record deleted still spans the records between.
  private changeOrders: number[] = [];

  private noteChange(id: string, seq: number, order = this.order.get(id) ?? Infinity): void {
    const last = this.changeSeqs.length - 1;
    if (last < 0 || seq >= this.changeSeqs[last]!) {
      if (last >= 0 && this.changeIds[last] === id && this.changeOrders[last] === order) this.changeSeqs[last] = seq;
      else {
        this.changeSeqs.push(seq);
        this.changeIds.push(id);
        this.changeOrders.push(order);
      }
      return;
    }
    // A write by an older record than the newest noted (repair refolded past a cut, older page) goes in its place: a later cut between it and its row must still see it.
    const at = this.changesFrom(seq + 1);
    this.changeSeqs.splice(at, 0, seq);
    this.changeIds.splice(at, 0, id);
    this.changeOrders.splice(at, 0, order);
  }

  /// Index of the first change noted at or after record `seq`.
  private changesFrom(seq: number): number {
    let low = 0;
    let high = this.changeSeqs.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (this.changeSeqs[middle]! < seq) low = middle + 1;
      else high = middle;
    }
    return low;
  }

  /// A refold past a cut at `seq` rewrites every change from it on: drop the noted ones first so the log doesn't grow per repair.
  forgetChangesFrom(seq: number): void {
    const at = this.changesFrom(seq);
    this.changeSeqs.length = at;
    this.changeIds.length = at;
    this.changeOrders.length = at;
  }

  /// Oldest place of a row made before record `seq` that a record from `seq` on changed: a rebuild cut at `seq` would redraw it from partial records (direct.ts `rebuild`). Infinity when none. O(changes from `seq`).
  spanningFrom(seq: number): number {
    let from = Infinity;
    for (let index = this.changeSeqs.length - 1; index >= 0 && this.changeSeqs[index]! >= seq; index -= 1) {
      const order = this.changeOrders[index]!;
      if (order < seq) from = Math.min(from, order);
    }
    return from;
  }

  /// The rows `spanningFrom` finds, with places: a shed keeping some across its cut (direct.ts `shedOlderHeld`) moves the cut back only for the others. O(changes from `seq`).
  spanningRows(seq: number): Map<string, number> {
    const rows = new Map<string, number>();
    for (let index = this.changeSeqs.length - 1; index >= 0 && this.changeSeqs[index]! >= seq; index -= 1) {
      const order = this.changeOrders[index]!;
      if (order < seq) rows.set(this.changeIds[index]!, order);
    }
    return rows;
  }

  /// A full rebuild refolds every record, noting each change again.
  forgetChanges(): void {
    this.changeSeqs = [];
    this.changeIds = [];
    this.changeOrders = [];
  }

  /// Row `from`, made by record `made`, was merged into older row `into` (an older page's fold joins a compaction's notes or a shell's end to rows it brought): `from`'s changes and maker record become `into`'s. Kept in record order; O(changes), older pages only.
  mergeChanges(from: string, into: string, made: number): void {
    const order = this.order.get(into) ?? Infinity;
    for (let index = 0; index < this.changeIds.length; index += 1)
      if (this.changeIds[index] === from) {
        this.changeIds[index] = into;
        this.changeOrders[index] = order;
      }
    if (!Number.isFinite(made)) return;
    const at = this.changesFrom(made + 1);
    this.changeSeqs.splice(at, 0, made);
    this.changeIds.splice(at, 0, into);
    this.changeOrders.splice(at, 0, order);
  }

  /// An event was reduced (it may have made no row).
  saw(seq: number): void {
    this.latest = Math.max(this.latest, seq);
  }

  override delete(id: string): boolean {
    // Every text delta drops the typing row, usually already gone.
    if (!this.has(id)) return false;
    const previous = this.get(id);
    this.pullRequestActivityVersion = Symbol();
    this.pullRequestCommandVersion = Symbol();
    this.transcriptSummaryVersion = {};
    // A row a later record deletes changed too: a cut between them would redraw it.
    const made = this.order.get(id);
    if (this.current !== undefined && made !== undefined && made < this.current)
      this.noteChange(id, this.current, made);
    this.dropOrdered(id);
    this.snapshot = undefined;
    if (this.prepending && previous !== undefined && !this.prependCreated.has(id) && !this.prependSaved.has(id)) {
      this.prependSaved.set(id, previous);
    }
    this.compactionIds.delete(id);
    this.backgroundTaskIds.delete(id);
    this.indexToolCalls(id, previous, undefined);
    this.notePromptId(previous, -1);
    this.order.delete(id);
    this.local.delete(id);
    this.lastWrite.delete(id);
    return super.delete(id);
  }

  override clear(): void {
    this.pullRequestActivityVersion = Symbol();
    this.pullRequestCommandVersion = Symbol();
    this.transcriptSummaryVersion = {};
    this.ordered = undefined;
    this.keptSuffix = undefined;
    this.snapshot = undefined;
    this.order.clear();
    this.highestOrder = Number.NEGATIVE_INFINITY;
    this.local.clear();
    this.sentPlaces.clear();
    this.lastWrite.clear();
    this.clearFrames();
    this.latest = 0;
    this.backgroundSpans.clear();
    this.backgroundClaims.clear();
    this.backgroundEnds.clear();
    this.compactionIds.clear();
    this.backgroundTaskIds.clear();
    this.toolCallIds.clear();
    this.prependSaved.clear();
    this.prependCreated.clear();
    if (this.userPromptIds.size > 0) {
      this.userPromptIds.clear();
      this.userPromptIdsVersion += 1;
    }
    if (this.steerPromptIds.size > 0) {
      this.steerPromptIds.clear();
      this.steerPromptIdsVersion += 1;
    }
    this.forgetChanges();
    super.clear();
  }

  /// Removes row `id` from the kept order so the next ``sorted()`` needn't re-sort (``retain`` batches deletes and mends once, from the oldest).
  private dropOrdered(id: string): void {
    const ordered = this.ordered;
    if (!ordered) return;
    const at = this.orderedIndex.get(id);
    if (this.dropping) {
      if (at !== undefined) this.dropping.from = Math.min(this.dropping.from, at);
      return;
    }
    if (at === undefined) {
      // An older page's row not yet merged: the merge leaves out what is gone.
      if (this.prepending && (this.order.get(id) ?? Infinity) < this.prepending.below) return;
      this.ordered = undefined;
      this.keptSuffix = undefined;
      return;
    }
    // Removing a row shifts the rows after it up one: O(rows after it), which for a turn's few dropped
    // rows (typing row, retry line) is small. Re-sorting every row cost once per turn, live and in rebuilds.
    ordered.splice(at, 1);
    this.orderedIndex.delete(id);
    for (let index = at; index < ordered.length; index += 1) this.orderedIndex.set(ordered[index]!.id, index);
    this.changedSlot = MANY_SLOTS;
    // Rows from its slot on moved: the next snapshot keeps only those before it.
    this.changedFrom(at);
    if (this.keptSuffix !== undefined) {
      const remaining = ordered.length - at;
      this.keptSuffix = remaining > 0 ? Math.min(this.keptSuffix, remaining) : undefined;
    }
  }

  /// Oldest slot of the kept order deleted by a running ``retain``.
  private dropping: { from: number } | undefined;

  /// Compaction row ids: a turn's start and end settle running ones (`settleCompactions`) without walking every row.
  private readonly compactionIds = new Set<string>();
  private readonly backgroundTaskIds = new Set<string>();
  private readonly toolCallIds = new Map<string, string | Set<string>>();
  /// Held rows overwritten or deleted while `prepending` is active (O(touched), never O(N_held)).
  private prependSaved = new Map<string, AcpmuxRow>();
  /// Row ids created fresh during `prepending` (absent before `beginPrepend`).
  private prependCreated = new Set<string>();
  /// Held user rows' promptIds (and the subset that are steers), refcounted in O(1) so `shownEarlierPrompts`
  /// and `shownLaterPrompts` deduplicate carried steers across page cuts without walking rows or indexing columns.
  private readonly userPromptIds = new Map<string, number>();
  private readonly steerPromptIds = new Map<string, number>();
  private userPromptIdsVersion = 0;
  private steerPromptIdsVersion = 0;

  private notePromptId(row: AcpmuxRow | undefined, delta: 1 | -1): void {
    if (row?.kind !== "user" || !row.promptId) return;
    const pid = row.promptId;
    const prev = this.userPromptIds.get(pid) ?? 0;
    const next = prev + delta;
    if (next <= 0) {
      if (prev > 0) {
        this.userPromptIds.delete(pid);
        this.userPromptIdsVersion += 1;
      }
    } else {
      this.userPromptIds.set(pid, next);
      if (prev === 0) this.userPromptIdsVersion += 1;
    }
    if (row.steer !== undefined) {
      const sPrev = this.steerPromptIds.get(pid) ?? 0;
      const sNext = sPrev + delta;
      if (sNext <= 0) {
        if (sPrev > 0) {
          this.steerPromptIds.delete(pid);
          this.steerPromptIdsVersion += 1;
        }
      } else {
        this.steerPromptIds.set(pid, sNext);
        if (sPrev === 0) this.steerPromptIdsVersion += 1;
      }
    }
  }

  get heldPromptIdsVersion(): number {
    return this.userPromptIdsVersion;
  }

  get heldSteerPromptIdsVersion(): number {
    return this.steerPromptIdsVersion;
  }

  heldUserPromptIds(): ReadonlyMap<string, number> {
    return this.userPromptIds;
  }

  heldSteerPromptIds(): ReadonlyMap<string, number> {
    return this.steerPromptIds;
  }

  /// The compaction rows, unordered: O(compactions), not O(rows).
  compactionRows(): AcpmuxRow[] {
    const rows: AcpmuxRow[] = [];
    for (const id of this.compactionIds) {
      const row = this.get(id);
      if (row?.kind === "compaction") rows.push(row);
    }
    return rows;
  }

  /// Rows carrying a `backgroundTask` payload, O(background tasks) instead of scanning all held rows.
  backgroundTaskRows(): AcpmuxRow[] {
    const rows: AcpmuxRow[] = [];
    for (const id of this.backgroundTaskIds) {
      const row = this.get(id);
      if (row?.backgroundTask) rows.push(row);
    }
    return rows;
  }

  /// Rows currently containing a tool item with `callId`, O(matching rows) instead of scanning all held rows.
  rowsForToolCall(callId: string): AcpmuxRow[] {
    const entry = this.toolCallIds.get(callId);
    if (entry === undefined) return [];
    if (typeof entry === "string") {
      const row = this.get(entry);
      return row ? [row] : [];
    }
    const rows: AcpmuxRow[] = [];
    for (const id of entry) {
      const row = this.get(id);
      if (row) rows.push(row);
    }
    return rows;
  }

  /// Pre-prepend held rows that were overwritten or deleted during the last `beginPrepend..endPrepend`.
  prependedSavedHeld(): ReadonlyMap<string, AcpmuxRow> {
    return this.prependSaved;
  }

  /// Row ids created fresh during the last `beginPrepend..endPrepend` (not held before it).
  prependedCreatedIds(): ReadonlySet<string> {
    return this.prependCreated;
  }

  private indexToolCalls(id: string, previous: AcpmuxRow | undefined, next: AcpmuxRow | undefined): void {
    const prevItems = previous?.items;
    const nextItems = next?.items;
    if (prevItems === nextItems) return;
    if (prevItems) {
      for (const entry of prevItems) {
        const callId = entry.tool?.id;
        if (!callId) continue;
        const existing = this.toolCallIds.get(callId);
        if (existing === id) {
          this.toolCallIds.delete(callId);
        } else if (existing instanceof Set) {
          existing.delete(id);
          if (existing.size === 0) this.toolCallIds.delete(callId);
          else if (existing.size === 1) this.toolCallIds.set(callId, existing.values().next().value!);
        }
      }
    }
    if (nextItems) {
      for (const entry of nextItems) {
        const callId = entry.tool?.id;
        if (!callId) continue;
        const existing = this.toolCallIds.get(callId);
        if (existing === undefined) {
          this.toolCallIds.set(callId, id);
        } else if (typeof existing === "string") {
          if (existing !== id) this.toolCallIds.set(callId, new Set([existing, id]));
        } else {
          existing.add(id);
        }
      }
    }
  }

  /// Drops every row `keep` rejects; event order restarts (a lag rebuild replays events) and kept rows
  /// go after the replayed events (``placeLocalLast()``). The kept order is mended from the oldest
  /// dropped row, so `rebuild`'s cut costs the rows after it, not a full sort.
  retain(keep: (row: AcpmuxRow) => boolean): void {
    this.drop(this.values(), keep);
  }

  /// ``retain`` for rows from event `seq` on and rows made without an event; older rows stay and
  /// only the rows read are paid for (`rebuild`'s cut).
  retainFrom(seq: number, keep: (row: AcpmuxRow) => boolean): void {
    const read = [...this.rowsFrom(seq)];
    for (const id of this.local) {
      const row = this.get(id);
      if (row && this.orderOf(id) < seq) read.push(row);
    }
    this.drop(read, keep);
  }

  /// Rows from event `seq` on, oldest first: binary search of the kept order, O(rows returned).
  rowsFrom(seq: number): readonly AcpmuxRow[] {
    const ordered = this.inOrder();
    let low = 0;
    let high = ordered.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (this.orderOf(ordered[middle]!.id) < seq) low = middle + 1;
      else high = middle;
    }
    return ordered.slice(low);
  }

  /// Drops rows made from `from` up to `before` (record seqs; either end open), except those `keep`
  /// accepts and rows made without a record, with their order and change-log entries and the background
  /// turns wholly inside: a run of held records at one end of the held window leaves in place
  /// (direct.ts `dropHeldRun`). Nothing is refolded; remaining rows keep their objects and order.
  /// Rows after the run move up its length in the kept order; the rest costs O(what leaves).
  /// Returns the ids dropped.
  dropMade(from: number, before: number, keep: (row: AcpmuxRow) => boolean): Set<string> {
    this.inOrder();
    const ordered = this.ordered!;
    const firstAt = (seq: number) => {
      let low = 0;
      let high = ordered.length;
      while (low < high) {
        const middle = (low + high) >>> 1;
        if (this.orderOf(ordered[middle]!.id) < seq) low = middle + 1;
        else high = middle;
      }
      return low;
    };
    const start = from === -Infinity ? 0 : firstAt(from);
    const end = before === Infinity ? ordered.length : firstAt(before);
    const gone = new Set<string>();
    for (let index = start; index < end; index += 1) {
      const row = ordered[index]!;
      if (!this.local.has(row.id) && !keep(row)) gone.add(row.id);
    }
    if (gone.size > 0) {
      // Not a later record's change: no record is being reduced.
      const current = this.current;
      this.current = undefined;
      this.dropping = { from: Infinity };
      try {
        for (const id of gone) {
          this.deleteFrame(id);
          this.delete(id);
        }
      } finally {
        this.current = current;
        this.dropping = undefined;
      }
      // The kept order closes over the run: one splice, the rows after it an index each.
      let write = start;
      for (let index = start; index < end; index += 1) {
        const row = ordered[index]!;
        if (gone.has(row.id)) this.orderedIndex.delete(row.id);
        else ordered[write++] = row;
      }
      if (write < end) {
        ordered.splice(write, end - write);
        for (let index = start; index < ordered.length; index += 1) this.orderedIndex.set(ordered[index]!.id, index);
      }
      this.snapshot = undefined;
      this.changedSlot = MANY_SLOTS;
      this.changedFrom(start);
      this.keptSuffix = undefined;
    }
    // Change log: one splice removes the leaving records' writes (record order). No row spans the
    // caller's run, so no kept record wrote to a row that left.
    const low = from === -Infinity ? 0 : this.changesFrom(from);
    const high = before === Infinity ? this.changeSeqs.length : this.changesFrom(before);
    if (low < high) {
      this.changeSeqs.splice(low, high - low);
      this.changeIds.splice(low, high - low);
      this.changeOrders.splice(low, high - low);
    }
    // Background turns that began and ended in the run, and their replies.
    this.backgroundSpans.retain((span) => {
      const inside = span.from >= from && span.to !== undefined && span.to < before;
      if (inside) this.backgroundReplies.delete(span.id);
      return !inside;
    });
    for (const [id, end] of this.backgroundEnds)
      if (end.seq >= from && end.seq < before) this.backgroundEnds.delete(id);
    return gone;
  }

  private drop(rows: Iterable<AcpmuxRow>, keep: (row: AcpmuxRow) => boolean): void {
    this.dropping = { from: Infinity };
    // A Map visits entries left after a delete, so deleting while iterating is safe.
    try {
      for (const row of rows) if (!keep(row)) this.delete(row.id);
    } finally {
      const from = this.dropping.from;
      this.dropping = undefined;
      const ordered = this.ordered;
      if (ordered && from !== Infinity) {
        const tail: AcpmuxRow[] = [];
        for (let i = from; i < ordered.length; i += 1) {
          const row = ordered[i]!;
          this.orderedIndex.delete(row.id);
          if (super.get(row.id) === row) tail.push(row);
        }
        ordered.length = from;
        for (let i = 0; i < tail.length; i += 1) {
          const row = tail[i]!;
          this.orderedIndex.set(row.id, ordered.length);
          ordered.push(row);
        }
        this.changedSlot = MANY_SLOTS;
        this.changedFrom(from);
        this.keptSuffix = undefined;
      }
    }
    this.latest = 0;
    // The replay hears the background turns' records again.
    this.backgroundSpans.clear();
    this.backgroundClaims.clear();
    this.backgroundEnds.clear();
  }

  /// Moves rows made without an event after every event, keeping their order: what a lag rebuild
  /// replayed happened before them.
  placeLocalLast(): void {
    this.pullRequestActivityVersion = Symbol();
    this.pullRequestCommandVersion = Symbol();
    this.transcriptSummaryVersion = {};
    // With no such rows the kept order stands.
    if (this.local.size > 0) {
      this.ordered = undefined;
      this.keptSuffix = undefined;
    }
    this.snapshot = undefined;
    if (this.local.size === 0) return;
    const local = [...this.local].sort((a, b) => (this.order.get(a) ?? 0) - (this.order.get(b) ?? 0));
    for (let index = 0; index < local.length; index += 1) {
      const id = local[index]!;
      const after = this.latest + 0.5 + (index + 1) * 1e-6;
      // A steer still in flight keeps its send place (`sentPlaces`); a replay of fewer records (seek
      // back) puts it after them.
      const sent = this.get(id)?.delivery?.queued === true ? this.sentPlaces.get(id) : undefined;
      const place = sent !== undefined && sent < after ? sent : after;
      this.putOrder(id, this.withinTurn(id, place));
    }
  }

  /// A steer's row, once its record (at the event being reduced) arrives, keeps the place the person
  /// sent it at (`sentPlaces`): rows that came in after the send stay under it and no row above moves
  /// (Leo, 2026-11-22: "Then you sent stuff then my steer
  /// WENT UNDER IT"). The record's own place is where acpmux heard it, after whatever the agent wrote
  /// meanwhile, so sorting there sank the steer under rows drawn at send. Only within the turn it went
  /// into: if a turn ended or a prompt opened one between send and record, the record's place stands.
  /// Looks over the few rows made since the send.
  keepSentPlace(id: string): void {
    const row = this.get(id);
    const sent = this.sentPlaces.get(id);
    const now = this.order.get(id);
    if (!row?.steer || sent === undefined || now === undefined || sent >= now) return;
    for (const between of this.rowsFrom(sent)) {
      const order = this.order.get(between.id) ?? Infinity;
      if (order >= now) break;
      if (between.kind === "turnSummary" || (between.kind === "user" && !between.steer && !between.pending)) return;
    }
    this.putOrder(id, this.withinTurn(id, sent));
    this.ordered = undefined;
    this.keptSuffix = undefined;
    this.snapshot = undefined;
  }

  /// Drops any remembered optimistic send place for `id` (e.g. a steer that acpmux queued instead
  /// of steering immediately, so steering it later places it at its dequeue/user_message position
  /// instead of teleporting it back above intervening assistant messages).
  forgetSentPlace(id: string): void {
    this.sentPlaces.delete(id);
  }

  /// An optimistic row accepted by an event keeps its id; the event becomes its order.
  adoptEventOrder(id: string): void {
    if (!this.has(id)) return;
    this.local.delete(id);
    if (this.current !== undefined) {
      this.putOrder(id, this.withinTurn(id, this.current));
      this.latest = Math.max(this.latest, this.current);
    }
    this.ordered = undefined;
    this.keptSuffix = undefined;
    this.snapshot = undefined;
  }

  /// Where a steer row may sort given `place`: never after the end of its turn. Its echo or a rebuild
  /// can land after that turn's summary (busy daemon, reconnect), which drew the message under the
  /// agent's answer and opened the next turn with it (Leo, 2026-11-12: "in this case you didnt respond to me at all...").
  /// It keeps its send place, or goes just before that summary.
  private withinTurn(id: string, place: number): number {
    const row = this.get(id);
    if (!row?.steer || !row.turnId) return place;
    const end = this.order.get(`summary-${row.turnId}`);
    if (end === undefined || place < end) return place;
    const sent = this.order.get(id);
    return sent !== undefined && sent < end ? sent : end - 0.5;
  }

  /// Rows in event order, as `sorted()` has them, without a snapshot: reading the newest rows walks
  /// back from the end, O(rows read), while the order is kept.
  inOrder(): readonly AcpmuxRow[] {
    if (this.ordered && this.prepending?.pending.length) this.mergePrepended();
    if (!this.ordered) {
      // A whole sort also takes in a folding page's rows, so none waits to be merged.
      if (this.prepending) this.prepending.pending = [];
      OrderedRows.sorts += 1;
      this.changedSlot = MANY_SLOTS;
      this.firstChanged = MANY_SLOTS;
      this.keptSuffix = undefined;
      this.ordered = [...this.values()].sort(
        (a, b) => (this.order.get(a.id) ?? 0) - (this.order.get(b.id) ?? 0) || a.at - b.at,
      );
      this.orderedIndex.clear();
      for (let index = 0; index < this.ordered.length; index += 1) {
        this.orderedIndex.set(this.ordered[index]!.id, index);
      }
    }
    return this.ordered;
  }

  /// An older page folding in above every held row (`foldOlder`): its rows, all ordered before
  /// `below`, wait in `pending` and merge into the kept order once (`mergePrepended`). Each of the
  /// page's turn ends reads the order back to its prompt (`turnTotals`), and every row made before it
  /// threw the kept order away: a 500-turn page sorted the held chat 500 times, most of an older
  /// page's 0.2-1.8 s on a 100k-row chat (bench/transcript-scroll-up.bench.ts, FIXTURE=flat).
  /// `made` lists the page's rows in creation (record) order, for `turnTotals`.
  private prepending: { below: number; pending: string[]; made: string[] } | undefined;

  /// Starts an older page's fold above rows ordered from `below` on (`prepending`).
  beginPrepend(below: number): void {
    this.inOrder();
    if (this.published && this.firstChanged === undefined && this.ordered) this.keptSuffix = this.ordered.length;
    this.prependSaved = new Map();
    this.prependCreated = new Set();
    this.prepending = { below, pending: [], made: [] };
  }

  /// Ends the fold `beginPrepend` started: its rows go into the kept order.
  endPrepend(): void {
    if (this.ordered && this.prepending?.pending.length) this.mergePrepended();
    this.prepending = undefined;
  }

  /// Rows the folding page made, oldest first (`prepending`); undefined outside a fold.
  prependedRows(): readonly string[] | undefined {
    return this.prepending?.made;
  }

  /// Merges the folding page's rows into the kept order: sort the page, fast-concat when wholly
  /// before the held head (avoiding O(held) comparator calls and Map lookups), else two-pointer
  /// merge. Preserves `keptSuffix` for trailing rows untouched since the last published snapshot.
  private mergePrepended(): void {
    const prepend = this.prepending!;
    const ordered = this.ordered!;
    const key = (row: AcpmuxRow) => this.order.get(row.id) ?? 0;
    const seen = new Set<string>();
    const page: AcpmuxRow[] = [];
    for (const id of prepend.pending) {
      if (seen.has(id)) continue;
      seen.add(id);
      const row = this.get(id);
      if (row) page.push(row);
    }
    prepend.pending = [];
    if (page.length === 0) return;
    page.sort((a, b) => key(a) - key(b) || a.at - b.at);
    const prevSuffix = this.keptSuffix ?? 0;
    let merged: AcpmuxRow[];
    let untouchedTail: number;
    const lastPage = page[page.length - 1]!;
    const firstHeld = ordered[0];
    if (
      !firstHeld ||
      key(lastPage) < key(firstHeld) ||
      (key(lastPage) === key(firstHeld) && lastPage.at <= firstHeld.at)
    ) {
      merged = page.concat(ordered);
      untouchedTail = ordered.length;
    } else {
      merged = [];
      let left = 0;
      let right = 0;
      while (left < page.length && right < ordered.length) {
        const a = page[left]!;
        const b = ordered[right]!;
        if (key(a) - key(b) < 0 || (key(a) === key(b) && a.at <= b.at)) merged.push(page[left++]!);
        else merged.push(ordered[right++]!);
      }
      untouchedTail = left === page.length ? ordered.length - right : 0;
      while (left < page.length) merged.push(page[left++]!);
      while (right < ordered.length) merged.push(ordered[right++]!);
    }
    this.ordered = merged;
    this.orderedIndex = new Map();
    for (let index = 0; index < merged.length; index += 1) this.orderedIndex.set(merged[index]!.id, index);
    const nextSuffix = Math.min(prevSuffix, untouchedTail);
    this.keptSuffix = nextSuffix > 0 ? nextSuffix : undefined;
    this.changedSlot = MANY_SLOTS;
    this.firstChanged = MANY_SLOTS;
    this.snapshot = undefined;
  }

  /// The rows in event order (wall-clock time breaks a tie).
  sorted(): AcpmuxRow[] {
    const ordered = this.inOrder();
    if (!this.snapshot) {
      const from = this.published;
      OrderedRows.arraysBuilt += 1;
      this.snapshot = ordered.slice();
      this.publishedSeq = this.nextSeq(ordered);
      publishRowSeq(this.snapshot, this.publishedSeq);
      if (typeof this.changedSlot === "number" && from && from.length === this.snapshot.length)
        markOneRowChange(this.snapshot, from, this.changedSlot);
      if (from && this.firstChanged !== MANY_SLOTS)
        noteKeptPrefix(
          this.snapshot,
          from,
          Math.min(this.firstChanged ?? Infinity, from.length, this.snapshot.length),
          true,
        );
      else if (from && this.keptSuffix !== undefined && this.keptSuffix > 0) {
        const suffix = Math.min(this.keptSuffix, from.length, this.snapshot.length);
        if (suffix > 0) {
          if (OrderedRows.verifyRowSeq) {
            for (let offset = 1; offset <= suffix; offset += 1) {
              if (this.snapshot[this.snapshot.length - offset] !== from[from.length - offset]) {
                // l10n-allow: an internal invariant error, not shown
                throw new Error(`keptSuffix differs from previous snapshot at tail offset ${offset}`);
              }
            }
          }
          noteKeptSuffix(this.snapshot, from, suffix, true);
        }
      }
      this.published = this.snapshot;
      this.changedSlot = undefined;
      this.firstChanged = undefined;
      this.keptSuffix = undefined;
      this.artifactUpdates.publish(this.snapshot);
      markPullRequestActivityVersion(this.snapshot, this.pullRequestActivityVersion);
      markPullRequestCommandVersion(this.snapshot, this.pullRequestCommandVersion);
      markTranscriptSummaryVersion(this.snapshot, this.transcriptSummaryVersion);
    }
    return this.snapshot;
  }

  /// The RowSeq of `ordered` from the last published one: one chunk for an in-place write, chunks
  /// from the first changed slot on otherwise; whole only when the order was rebuilt (MANY_SLOTS).
  /// Read before `sorted()` clears `changedSlot` and `firstChanged`.
  private nextSeq(ordered: readonly AcpmuxRow[]): RowSeq<AcpmuxRow> {
    const last = this.publishedSeq;
    let seq: RowSeq<AcpmuxRow>;
    if (!last || this.firstChanged === MANY_SLOTS) seq = RowSeq.from(ordered);
    else if (typeof this.changedSlot === "number" && last.length === ordered.length)
      seq = last.with(this.changedSlot, ordered[this.changedSlot]!);
    else seq = last.withTail(this.firstChanged ?? Infinity, ordered);
    if (OrderedRows.verifyRowSeq) {
      // l10n-allow: an internal invariant error, not shown
      if (seq.length !== ordered.length) throw new Error(`RowSeq length ${seq.length}, rows ${ordered.length}`);
      for (let index = 0; index < ordered.length; index += 1)
        // l10n-allow: an internal invariant error, not shown
        if (seq.at(index) !== ordered[index]) throw new Error(`RowSeq differs from the snapshot at row ${index}`);
    }
    return seq;
  }
}

function sameBackgroundTurn(a: AcpmuxBackgroundTurn | undefined, b: AcpmuxBackgroundTurn | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (
    a.id !== b.id ||
    a.trigger !== b.trigger ||
    a.running !== b.running ||
    a.quiet !== b.quiet ||
    a.reason !== b.reason ||
    a.hasRows !== b.hasRows ||
    a.attached !== b.attached ||
    a.ownTurn !== b.ownTurn
  ) {
    return false;
  }
  const ca = a.cause;
  const cb = b.cause;
  if (ca !== cb) {
    if (
      !ca ||
      !cb ||
      ca.kind !== cb.kind ||
      ca.status !== cb.status ||
      ca.weight !== cb.weight ||
      ca.origin !== cb.origin ||
      ca.summary !== cb.summary
    ) {
      return false;
    }
  }
  const sa = a.source;
  const sb = b.source;
  if (sa === sb) return true;
  if (!sa || !sb) return false;
  return (
    sa.command === sb.command &&
    sa.description === sb.description &&
    sa.ownerId === sb.ownerId &&
    sa.ownerTitle === sb.ownerTitle
  );
}
