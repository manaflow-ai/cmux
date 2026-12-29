// Which rows of the anchored list arrive with a motion, decided as VirtualTranscript's TranscriptView
// decides it ("Rows arriving live"), from the rows of each render alone:
// - a row that arrives live (a reply, a tool call, the live line, a sent prompt) enters once;
// - a row that arrives while the chat loads fades in once (shared/loadFade.ts);
// - a page of older history that lands late, with the reader resting at the top of the loaded rows,
//   fades in once (transcript/OlderRowFade.ts).
// Rows at the first render, many at once (another chat, a page of history), history from before the
// chat was opened, rows this page drew before, rows that land under the reader's scroll or while the
// page is away: all draw in place.
//
// No DOM and no React: `useListArrivals.ts` hands it each render's rows and what the view does.

import { LoadFadeWindow } from "../../shared/loadFade";
import { entranceAllowed } from "../../shared/pageReveal";
import { sendPopEnabled } from "../chatDisplay";
import { type ChatOpen, drawnKey, happenedAfterOpen } from "../conversation/openBreakpoint";
import { PendingEntrances } from "../conversation/pendingEntrances";
import { type AcpmuxRow, isLineRow, rowFrameKey } from "../model";
import { type RowsChange } from "../threadMinimap/model";
import { OlderRowFade } from "../transcript/OlderRowFade";
import { type RowFrameSources } from "../transcript/rowFrames";

/// More new rows than this in one update are a load (another chat, older history), not live rows.
/// VirtualTranscript.tsx keeps the same numbers under the same names.
export const LIVE_ROWS_PER_UPDATE = 3;
/// Keys of rows gone from the list that the known rows keep before they are dropped.
const KNOWN_ROWS_SLACK = 512;
/// How recent an empty chat's first prompt is when its transcript mounts, to enter.
const FIRST_SEND_FRESH_MS = 2000;
/// Viewports from the top of the loaded rows within which a page of older history came late.
export const OLDER_LATE_VIEWPORTS = 1;

/// One render's rows, and what the chat and its view do as they arrive.
export type Arrival = {
  rows: readonly AcpmuxRow[];
  /// Another chat than the last committed one is being drawn: a load, never a live arrival.
  switched: boolean;
  /// This open of the chat (openBreakpoint.ts): its tick, and the rows the page drew for it.
  opened: ChatOpen;
  /// The chat still reads its rows.
  loading: boolean;
  /// Prompts sent from this pane.
  sends: number;
  /// The open's number while its rows have not shown (`VirtualTranscriptProps.coldOpen`).
  coldOpen: number | undefined;
  /// How far this computer's clock is ahead of the agent host's.
  clockOffset: number;
  /// The reader moves the view now. Asked only when rows arrived.
  moving: () => boolean;
  /// The view rests near the first loaded row, read before a page lands above it. Asked once per page.
  atLoadedTop: () => boolean;
  /// A "Worked for" the reader opened reveals rows now: they fade in with its fold (turnFold.ts).
  foldOpening: () => boolean;
};

export class ListArrivals {
  /// Rows that arrived live and have not mounted (conversation/pendingEntrances.ts).
  readonly entering = new PendingEntrances();
  readonly loadFade = new LoadFadeWindow();
  readonly older: OlderRowFade;
  /// What the row frames read these from (`drawRowFrames`).
  readonly sources: RowFrameSources;
  /// Where the rows first differ from the last ones taken, found once for every reader (the minimaps'
  /// turns, threadMinimap/model.ts `minimapTurns`), as VirtualTranscript sets it.
  readonly rowsChange: { current: RowsChange | undefined } = { current: undefined };
  /// The frame keys of the rows seen, and the rows they were last read from.
  private known: Set<string> | null = null;
  private knownFor: readonly AcpmuxRow[] | null = null;

  constructor(root: () => HTMLElement | null) {
    this.older = new OlderRowFade(root);
    this.sources = { entering: { current: this.entering }, loadFade: this.loadFade, older: this.older };
  }

  /// Takes a render's rows: the ones that arrived are noted to enter or to fade in on their first mount.
  take(arrival: Arrival) {
    const { rows, switched } = arrival;
    // Row ids are local to a chat: one waiting to fade belongs to the chat shown before.
    if (switched) {
      this.loadFade.clear();
      this.older.clear();
    }
    this.loadFade.phase(arrival.loading);
    if (this.known === null || switched) this.start(arrival, this.known === null);
    // A render of the same rows (a scroll, a new window) brings none.
    else if (this.knownFor !== rows) this.arrive(arrival, this.known, this.knownFor ?? []);
    this.knownFor = rows;
  }

  private frameKeySet(rows: readonly AcpmuxRow[]): Set<string> {
    const out = new Set<string>();
    for (let i = 0; i < rows.length; i += 1) out.add(rowFrameKey(rows[i]!));
    return out;
  }

  /// The first rows of a transcript, or of another chat in it: none is new, except an empty chat's first send.
  private start({ rows, opened, sends, coldOpen }: Arrival, mounting: boolean) {
    this.known = this.frameKeySet(rows);
    // An empty chat draws no transcript: it mounts with the first prompt just sent (and its thinking
    // line), which enter on the send's clock like later prompts (conversation.css SEND-ENTRANCE). A
    // prompt drawn while its chat still starts (pending, `queued`) is this pane's send too, drawn
    // before the send counted in `sends`. A transcript mounted over rows this page drew is none.
    if (
      mounting &&
      !opened.drewBefore &&
      (sends > 0 || rows.some((row) => row.kind === "user" && row.pending === true && row.queued !== undefined)) &&
      coldOpen === undefined &&
      rows.length <= LIVE_ROWS_PER_UPDATE &&
      rows.some((row) => row.kind === "user" && Date.now() - row.at < FIRST_SEND_FRESH_MS) &&
      entranceAllowed()
    )
      for (const row of rows) this.entering.add(rowFrameKey(row));
  }

  private arrive(arrival: Arrival, known: Set<string>, previous: readonly AcpmuxRow[]) {
    const { rows, opened, coldOpen } = arrival;
    // Rows before the first changed one were all there last time.
    let from = 0;
    while (from < rows.length && from < previous.length && rows[from] === previous[from]) from += 1;
    this.rowsChange.current = { base: previous, rows, from };
    // A page of older history lands above the first row seen before (a date divider moves to the
    // page's first turn): those rows never take a live entrance. When `from > 0` the prefix is
    // unchanged, so checking `rows[0]` avoids scanning the whole transcript on every live update.
    let oldFirst = -1;
    if (from > 0 && known.has(rowFrameKey(rows[0]!))) {
      oldFirst = 0;
    } else {
      for (let i = 0; i < rows.length; i += 1) {
        if (known.has(rowFrameKey(rows[i]!))) {
          oldFirst = i;
          break;
        }
      }
    }
    const arrived: AcpmuxRow[] = [];
    let olderLate: boolean | undefined;
    // During the reader's scroll history draws settled, so its first frame is whole.
    const moving = arrival.moving();
    // The chat still loads, or its read just landed: arrivals fill a blank view, so they fade in. A
    // cold open's first rows fade with the whole transcript (`fadeInOpenedChat`), taking no row fade.
    const loadArrival = this.loadFade.open && coldOpen === undefined && !moving;
    // The running turn's live line keeps one id across turns (turns.ts LIVE_THINKING): a line the last
    // rows did not end with is new, with its prompt, so it enters on the send's clock.
    const liveBefore = previous.at(-1)?.below ? rowFrameKey(previous.at(-1)!) : undefined;
    // A page of older history keeps every row under it as the same objects: only the span between
    // the kept head and the kept tail is read.
    let to = rows.length;
    for (let kept = previous.length; to > from && kept > from && rows[to - 1] === previous[kept - 1]; kept -= 1)
      to -= 1;
    for (let index = from; index < to; index += 1) {
      const row = rows[index]!;
      const key = rowFrameKey(row);
      // A row taking over a frame on screen is drawn all the same.
      const redrawn = opened.drawn.has(drawnKey(row));
      if (known.has(key) && !(row.below && index === rows.length - 1 && key !== liveBefore)) continue;
      known.add(key);
      // A row this page drew for the chat, under another frame now (a reconnect's replay, a transcript
      // cleared and filled again), draws in place.
      if (redrawn) continue;
      if (index < oldFirst) {
        // A page that lands under a scroll is part of that motion and draws in full ink. Only one
        // that lands with the reader at rest at the top of the loaded rows fades in.
        olderLate = olderLate ?? (!moving && arrival.atLoadedTop());
        if (olderLate) this.older.add(row.id);
        else if (loadArrival) this.loadFade.arrive(row.id);
      } else if (loadArrival) this.loadFade.arrive(row.id);
      // History the chat held before the reader opened it (the read behind the first slice, a
      // reconnect's replay) is not live: it draws in place.
      else if (!moving && happenedAfterOpen(row, opened.at, arrival.clockOffset)) arrived.push(row);
    }
    // Rows the client shed leave for good, and their keys with them: built again only past twice the rows held.
    if (known.size > 2 * rows.length + KNOWN_ROWS_SLACK) this.known = this.frameKeySet(rows);
    // A row that arrives while the page is away draws in place (shared/pageReveal.ts). Rows a
    // reader-opened "Worked for" reveals fade in with its fold.
    if (!entranceAllowed() || arrival.foldOpening()) return;
    // A live update's rows all enter. An update with more (a turn ending and the next starting in one)
    // still enters its end lines and the live line on the live fade, and a prompt sent in it pops in as
    // a sent one does (conversation.css SEND-POP), unless another agent sent it or the pop is off.
    const live = arrived.length <= LIVE_ROWS_PER_UPDATE;
    const popping = sendPopEnabled();
    for (const row of arrived)
      if (live || row.below || isLineRow(row) || (popping && row.kind === "user" && !row.incoming))
        this.entering.add(rowFrameKey(row));
  }
}
