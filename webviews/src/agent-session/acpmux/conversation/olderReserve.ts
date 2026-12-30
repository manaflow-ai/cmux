// Room above a transcript's loaded rows for the history not loaded yet.
//
// Leo (2026-10-26): "When I scroll up really far and the thing is loading, okay, the thumb just
// jitters like crazy because it's loading upwards. ... when I start from the bottom and I load my
// way up, it should just be expected that there are new elements. So you stop flickering, so you
// stop trying to recalculate the exact same thing over and over again."
//
// Without room, each page landing above the rows grows content and offset equally, so the thumb
// jumps down and shrinks once a page. With it, content starts as tall as the estimated whole chat
// and a page takes its height out of the room: total, offset and thumb stay put.
//
// One row (the pin) holds room + its top among the rows constant, so rows landing or drawing above
// it take room they fill; the pin and rows under it never move. Estimated on the first nonempty
// layout, using the prompt count available while the prompt index loads. Later counts never add
// room, even once it runs out. Row shrinkage only gives room back to the document; the last page
// removes leftover room.
//
// Estimate: loaded turns' measured height per unloaded prompt, refined as each page lands, and
// exact where this chat was seen whole at this width (transcriptHeights.ts). Leo (2026-11-11):
// "the thumb turns from a tiny thing that would imply a big chat to just a medium sized thumb at
// the top": a fixed 1.5x lean made the thumb grow by a third on the way up, then give it back.

import type { AcpmuxRow } from "../model";

/// Tallest room held, under WebKit's largest scrollable height.
export const OLDER_RESERVE_MAX = 1_000_000;

/// The tallest content a browser lays out: Chromium and WebKit place boxes in 1/64 px int32 units, so a scroller's
/// content clamps at 2^25 px (33,554,432; the 1M-row bench's scroller read exactly that, its newest rows past it).
export const LAYOUT_HEIGHT_LIMIT = 2 ** 25;

/// The most the room above and the held rows lay out to, under `LAYOUT_HEIGHT_LIMIT` by 1M px for the room under the
/// rows (the dock's, a collapse's, the newer history's) and the view.
export const ROOM_AND_ROWS_MAX = LAYOUT_HEIGHT_LIMIT - 2 ** 20;

/// The room after rows `leftAbove` px tall left the top of the held rows (a live chat's oldest records shed, direct.ts
/// `shedOlderHeld`, or a window the reader scrolls down, `shedWindowTop`): their height goes into the room, so the
/// rows in view and the thumb stay, up to what keeps the room and the rows (`rowsHeight`, without the room) under
/// `ROOM_AND_ROWS_MAX`. Without that bound a chat grown live gave every shed's rows to the room, so its content grew
/// with the whole chat: past 2^25 px (about 180k turns) the newest rows laid out past the scroller's clamped end and
/// never drew, Jump to latest included (bench/chat-felt-scroll.bench.ts at 400k and 1M rows: ~175 turns short).
/// Below the bound the room is what it was. `end` (the room plus the pin's top) moves with it. O(1).
export function roomWithLeftAbove(state: OlderReserve, leftAbove: number, rowsHeight: number): OlderReserve {
  const room = Math.min(state.room + leftAbove, Math.max(0, ROOM_AND_ROWS_MAX - rowsHeight));
  const by = room - state.room;
  return { ...state, room, end: state.end + by, unseeded: undefined };
}

/// Minimum move in px before a refined estimate changes the room.
export const OLDER_RESERVE_REFINE_PX = 64;

/// Lean over the loaded turns' average. Room taken back moves the thumb up with a reader scrolling
/// up; added room moves it against them. Leaning high means refinements shrink the room.
export const OLDER_RESERVE_LEAN = 1.02;

/// Share of each scroll-up step that pays back room a refined estimate found short (`payOlderRoom`).
/// Under the step's height, content grows less than the view rose, so the thumb still moves up.
export const OLDER_RESERVE_PAY_SHARE = 0.75;

export type OlderReserve = {
  sessionId?: string;
  /// The row the room is held against, and its last index.
  pinId: string;
  pinIndex: number;
  rowCount: number;
  /// Room plus the pin's top among the rows: held as pages land, reduced if rows shrink.
  end: number;
  /// The room this pass held.
  room: number;
  /// Loaded rows plus reserve, held while the native scrollbar owns the offset.
  height: number;
  /// No unloaded-history count known yet: the first count seeds the room once (first frame before
  /// its summary). After seeding or a whole history, counts never add room.
  unseeded?: true;
  /// Most prompts the chat was known to hold (loaded plus unloaded); a later smaller count (capped
  /// prompt index) does not shrink the estimate.
  prompts?: number;
  /// Room found short, added back as the reader scrolls up (`payOlderRoom`).
  owed?: number;
  /// The input's `rose` this state has paid for.
  rose?: number;
  /// A page's estimate held during a native thumb drag; refine on release.
  deferred?: true;
};

export type OlderReserveInput = {
  sessionId?: string;
  rows: readonly AcpmuxRow[];
  /// Row tops and total without room (layout tops less ConversationLayout.origin).
  rowTop: (index: number) => number;
  rowsHeight: number;
  canLoadOlder: boolean;
  /// Prompts older than the rows (snapshot `earlierPrompts`), when read.
  earlier?: number;
  /// Prompt count while the chat is not whole (snapshot `promptCount`).
  promptCount?: number;
  /// History height above a row from when this chat was last whole at this width
  /// (transcriptHeights.ts), for the pin.
  knownAbove?: (row: AcpmuxRow) => number | undefined;
  /// Total scroll-up among the rows while room was owed; what it rose since the last pass pays
  /// some of it (`payOlderRoom`).
  rose?: number;
  /// Keep the thumb's range while the pointer owns it, consuming only the space pages fill.
  dragging?: boolean;
  /// Reader is actively scrolling: hold pin position identically across prepends and defer
  /// downward reserve refinement until the scroll rests so mid-fling scrollTop writes stay zero.
  scrolling?: boolean;
  /// The bounded history window (composerSettings.ts `boundedChatWindow`): room for at most this many
  /// unloaded prompts, the next older window, so the scrollbar covers the loaded rows and that window
  /// rather than the whole chat (Leo: "size it per the loaded chat, and simply load "enough" and have
  /// that sliding window and favour recency"). Pages past it land above the loaded rows, which keep
  /// their place on screen.
  windowPrompts?: number;
};

type PromptCountEntry = {
  length: number;
  first: AcpmuxRow | undefined;
  last: AcpmuxRow | undefined;
  count: number;
};

const loadedPromptsCache = new WeakMap<readonly AcpmuxRow[], PromptCountEntry>();

/// The pin's current index, tracked through prepended pages or a search; -1 if it left the rows.
function findPin(state: OlderReserve, rows: readonly AcpmuxRow[]): number {
  const pinId = state.pinId;
  if (rows[state.pinIndex]?.id === pinId) return state.pinIndex;
  const shifted = state.pinIndex + rows.length - state.rowCount;
  if (rows[shifted]?.id === pinId) return shifted;
  for (let index = 0; index < rows.length; index += 1) {
    if (rows[index]!.id === pinId) return index;
  }
  return -1;
}

/// First prompt among the rows (bounded: pages start with whole turns), else the first row.
function firstPrompt(rows: readonly AcpmuxRow[]): number {
  const limit = rows.length < 64 ? rows.length : 64;
  for (let index = 0; index < limit; index += 1) if (rows[index]!.kind === "user") return index;
  return 0;
}

function loadedPrompts(rows: readonly AcpmuxRow[]): number {
  const len = rows.length;
  if (len === 0) return 0;
  const first = rows[0];
  const last = rows[len - 1];
  const cached = loadedPromptsCache.get(rows);
  if (cached !== undefined && cached.length === len && cached.first === first && cached.last === last) {
    return cached.count;
  }
  let loaded = 0;
  for (let index = 0; index < len; index += 1) {
    if (rows[index]!.kind === "user") loaded += 1;
  }
  loadedPromptsCache.set(rows, { length: len, first, last, count: loaded });
  return loaded;
}

/// Prompts older than the rows, per this pass's counts.
function unloadedPrompts(input: OlderReserveInput, loaded: number): number {
  const unloaded =
    input.earlier !== undefined && input.earlier > 0
      ? input.earlier
      : input.promptCount !== undefined
        ? input.promptCount - loaded
        : 0;
  return input.windowPrompts !== undefined ? Math.min(unloaded, input.windowPrompts) : unloaded;
}

function estimateOlderHeightWithLoaded(
  input: OlderReserveInput,
  loaded: number,
  knownPrompts: number,
): number | undefined {
  const unloaded = Math.max(unloadedPrompts(input, loaded), knownPrompts - loaded);
  if (!(unloaded > 0) || input.rowsHeight <= 0) return undefined;
  const perPrompt = input.rowsHeight / Math.max(1, loaded);
  return Math.min(OLDER_RESERVE_MAX, Math.round(unloaded * perPrompt * OLDER_RESERVE_LEAN));
}

/// Estimated height of unloaded history: loaded height per prompt times unloaded prompts.
/// Undefined when that count is unknown.
export function estimateOlderHeight(input: OlderReserveInput, knownPrompts = 0): number | undefined {
  return estimateOlderHeightWithLoaded(input, loadedPrompts(input.rows), knownPrompts);
}

function computeEstimate(
  input: OlderReserveInput,
  known: number | undefined,
  top: number,
  loaded: number,
  prompts: number | undefined,
): number | undefined {
  return known !== undefined
    ? Math.min(OLDER_RESERVE_MAX, Math.max(0, Math.round(known - top)))
    : estimateOlderHeightWithLoaded(input, loaded, prompts ?? 0);
}

/// This pass's room and the next pass's state.
export function olderReserve(
  state: OlderReserve | undefined,
  input: OlderReserveInput,
): { reserve: number; state: OlderReserve | undefined } {
  const { rows } = input;
  const rose = input.rose ?? 0;
  const same = state?.sessionId === input.sessionId ? state : undefined;
  // Scroll-up since the last pass pays owed room first.
  let previous: OlderReserve | undefined;
  if (same) {
    const paid = input.dragging ? same : payOlderRoom(same, rose - (same.rose ?? rose))!;
    previous = paid.rose === rose ? paid : { ...paid, rose };
  }
  // Zero is final (no pin search or scan after exhaustion) unless never seeded.
  if (previous?.room === 0 && !previous.unseeded) return { reserve: 0, state: previous };
  // An empty first snapshot has nothing to estimate; once room was held, keep the exhausted state
  // so the session cannot seed again.
  if (rows.length === 0)
    return {
      reserve: 0,
      state: previous ? { ...previous, room: 0, end: 0, height: 0, unseeded: undefined } : undefined,
    };
  const found = previous ? findPin(previous, rows) : -1;
  const pin = found >= 0 ? found : firstPrompt(rows);
  const top = input.rowTop(pin);
  // Room above the first row: exact from a whole visit, else the estimate.
  const known = input.knownAbove?.(rows[pin]!);
  const loaded = loadedPrompts(rows);
  const unloaded = unloadedPrompts(input, loaded);
  const prompts = Math.max(previous?.prompts ?? 0, unloaded > 0 ? loaded + unloaded : 0) || undefined;
  let reserve: number;
  let unseeded: true | undefined;
  let owed = 0;
  let deferred: true | undefined;
  if (input.dragging && previous && !previous.unseeded) {
    reserve = Math.min(OLDER_RESERVE_MAX, Math.max(0, previous.height - input.rowsHeight));
    owed = previous.owed ?? 0;
    deferred = true;
  } else if (!input.canLoadOlder) reserve = 0;
  else if (!previous || previous.unseeded) {
    const first = computeEstimate(input, known, top, loaded, prompts);
    reserve = first ?? 0;
    unseeded = first === undefined ? true : undefined;
  } else {
    const held = Math.min(previous.room, Math.max(0, found >= 0 ? previous.end - top : previous.room));
    // A page landed: the larger sample improves the estimate, and the room takes it if it moved over
    // a few lines. Between pages, room is only what the pin's place leaves.
    const landed = found >= 0 && found !== previous.pinIndex;
    // Room over the estimate goes at once (thumb moves up with the reader); room under it is owed and
    // paid via `payOlderRoom`. If landed turns run longer than the tail's, owed room uses the larger of
    // the whole sample's average and the landed rows' own.
    if (input.scrolling && held > 0) {
      // Preserve reserve + top === previous.end identically while actively scrolling; refine at rest.
      reserve = held;
      owed = previous.owed ?? 0;
      if (landed || previous.deferred) deferred = true;
    } else {
      const refined =
        (landed || previous.deferred) && held > 0
          ? refine(computeEstimate(input, known, top, loaded, prompts), input, pin, top, loaded, prompts, known)
          : undefined;
      if (refined !== undefined && held - refined > OLDER_RESERVE_REFINE_PX) {
        reserve = refined;
        owed = 0;
      } else {
        reserve = held;
        owed =
          refined !== undefined
            ? refined - held > OLDER_RESERVE_REFINE_PX
              ? refined - held
              : 0
            : held > 0
              ? (previous.owed ?? 0)
              : 0;
      }
    }
  }
  const nextState: OlderReserve = {
    sessionId: input.sessionId,
    pinId: rows[pin]!.id,
    pinIndex: pin,
    rowCount: rows.length,
    // Rebase after shrinkage or a lost pin: later growth consumes the room still held.
    end: reserve + top,
    room: reserve,
    height: reserve + input.rowsHeight,
    rose,
  };
  if (unseeded) nextState.unseeded = unseeded;
  if (prompts) nextState.prompts = prompts;
  if (owed > 0) nextState.owed = owed;
  if (deferred) nextState.deferred = deferred;
  return { reserve, state: nextState };
}

/// Refined estimate after a page landed: loaded average (`overall`) or, if larger, the average of
/// rows above the pin, per unloaded prompt. Exact (`known`) wins.
function refine(
  overall: number | undefined,
  input: OlderReserveInput,
  pin: number,
  top: number,
  loaded: number,
  prompts: number | undefined,
  known: number | undefined,
): number | undefined {
  if (known !== undefined || overall === undefined) return overall;
  let above = 0;
  for (let index = 0; index < pin; index += 1) if (input.rows[index]!.kind === "user") above += 1;
  if (above === 0 || !(top > 0)) return overall;
  const unloaded = Math.max(unloadedPrompts(input, loaded), (prompts ?? 0) - loaded);
  if (!(unloaded > 0)) return overall;
  const recent = Math.min(OLDER_RESERVE_MAX, Math.round((top / above) * unloaded * OLDER_RESERVE_LEAN));
  return Math.max(overall, recent);
}

/// Pays owed room (`OlderReserve.owed`) for a scroll up of `rose` px, at most
/// OLDER_RESERVE_PAY_SHARE of it so the thumb keeps moving up. Unchanged if nothing owed.
export function payOlderRoom(state: OlderReserve | undefined, rose: number): OlderReserve | undefined {
  if (!state?.owed || !(rose > 0) || state.room <= 0) return state;
  const pay = Math.min(state.owed, rose * OLDER_RESERVE_PAY_SHARE, OLDER_RESERVE_MAX - state.room);
  if (!(pay > 0.5)) return state;
  const owed = state.owed - pay;
  const next: OlderReserve = {
    sessionId: state.sessionId,
    pinId: state.pinId,
    pinIndex: state.pinIndex,
    rowCount: state.rowCount,
    end: state.end + pay,
    room: state.room + pay,
    height: state.height + pay,
  };
  if (state.unseeded) next.unseeded = state.unseeded;
  if (state.prompts !== undefined) next.prompts = state.prompts;
  if (owed > 0.5) next.owed = owed;
  if (state.rose !== undefined) next.rose = state.rose;
  if (state.deferred) next.deferred = state.deferred;
  return next;
}
