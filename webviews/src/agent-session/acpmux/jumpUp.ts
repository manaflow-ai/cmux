// Jump up (design/transcript-overlays.md): companion of Jump to latest. It goes back to where the reader left
// off (Leo, 2026-11-10: "you get jump
// to bottom, but then jump to, like, the last thread"):
//
// - the "New" line, while unread;
// - else where the view was when the reader went idle, once a full screen of new content came in below it
//   (Leo, 2026-11-12: "it's more so, like, idle detection... when you have, like, at least
//   one full screen of idleness, that's when it starts having that... instead of getting overwritten
//   by some useless noise").
//
// The idle mark (`IdleMark`) is the reader's alone: only a hand scroll (the place a third down the view) or a
// send (their prompt's row) starts an idle stretch. Restarts, reconnects, reloads, the view's own moves and
// notice rows feed it only content height. Once a screen of new content lies below the place, the mark
// pins there until the reader acts again.
//
// Shown only while that place is off screen. A press remembers the view; a second press or Esc returns.
// Pure: VirtualTranscript.tsx feeds it rows, offsets and acts.

import { sentByPerson, type AcpmuxRow } from "./model";
import { trailingTimer } from "../../ui/trailingTimer";

/// A place in the transcript: a row and the layout px into it.
export type TranscriptPlace = { rowId: string; offset: number };

/// Where the reader left off: where the idle stretch began, and when it was pinned.
export type ManualMark = { place: TranscriptPlace; at: number; why: "idle" };

/// The view when Jump up was pressed; a second press or Esc returns there.
export type JumpBack = { top: number; atLatest: boolean };

/// The reader's idle stretch: its start (`read`), content height below the place (`below`, measured on first
/// layout), newest own prompt seen (`prompt`: null for none, undefined before the first read), a send whose
/// prompt row has not come (`sent`), and the pinned mark.
export type IdleMark = {
  read?: { place: TranscriptPlace; below?: number; base?: RowsBase };
  prompt?: string | null;
  sent?: true;
  mark?: ManualMark;
};

/// The rows below a stretch's place at first measure (`settleIdle` with `rows`): the newest ROWS_BASE_MAX with
/// versions and drawn heights, the count below the place, and their newest row time. New content is a row
/// newer than that time, or growth of a row whose version moved (a streaming reply). A reload's re-measure,
/// a section folding and opening, and a redrawn older row never count.
export type RowsBase = {
  rows: Map<string, { version: number; height: number }>;
  after: number;
  newest: number;
};
/// Most rows the base holds; bounds lookups per render for a reader idle far up a long chat.
export const ROWS_BASE_MAX = 200;
type IdleRow = { id: string; version: number; at: number };

/// The base of the rows after `placeIndex`, newest first.
function rowsBase(rows: readonly IdleRow[], placeIndex: number, heightAt: (index: number) => number): RowsBase {
  const base: RowsBase = { rows: new Map(), after: rows.length - placeIndex - 1, newest: Number.NEGATIVE_INFINITY };
  for (let i = rows.length - 1; i > placeIndex && base.rows.size < ROWS_BASE_MAX; i--) {
    const row = rows[i]!;
    base.rows.set(row.id, { version: row.version, height: heightAt(i) });
    if (row.at > base.newest) base.newest = row.at;
  }
  return base;
}

/// New content after `placeIndex` since `base`, px (`RowsBase`).
function grownSince(
  base: RowsBase,
  rows: readonly IdleRow[],
  placeIndex: number,
  heightAt: (index: number) => number,
): number {
  const after = rows.length - placeIndex - 1;
  const reach = Math.min(after, base.rows.size + Math.max(0, after - base.after) + ROWS_BASE_MAX);
  let grown = 0;
  for (let i = rows.length - 1, seen = 0; i > placeIndex && seen < reach; i--, seen++) {
    const row = rows[i]!;
    const was = base.rows.get(row.id);
    if (was) {
      if (was.version !== row.version) grown += Math.max(0, heightAt(i) - was.height);
    } else if (row.at > base.newest) grown += heightAt(i);
  }
  return grown;
}

/// The reader scrolled by hand to `place`: a new stretch starts there and the pinned mark goes.
export function readerScrolled(state: IdleMark, place: TranscriptPlace | undefined): IdleMark {
  return { ...(place ? { read: { place } } : {}), ...(state.prompt !== undefined ? { prompt: state.prompt } : {}) };
}

/// The reader sent a prompt: the pinned mark goes and a stretch starts at the prompt's row once it comes.
/// Only this counts: a prompt a reconnect draws or a rebuild renames is no act of the reader's. If the row
/// lands in the same commit (`newest`, drawn within `SENT_ROW_MS` of `now`), it starts there at once.
export const SENT_ROW_MS = 5_000;
export function readerSent(state: IdleMark, newest: { id: string; at: number } | undefined, now: number): IdleMark {
  if (newest && newest.id === state.prompt && Math.abs(now - newest.at) <= SENT_ROW_MS)
    return { read: { place: { rowId: newest.id, offset: 0 } }, prompt: newest.id };
  return { ...(state.prompt !== undefined ? { prompt: state.prompt } : {}), sent: true };
}

/// What the transcript shows now: a place row's layout top (undefined if not loaded), total content height,
/// view height, the reader's newest own prompt.
export type IdleLayout = {
  topOf: (place: TranscriptPlace) => number | undefined;
  /// Optional rows, drawn heights and the place's row: with them new content is told from rows measuring or
  /// folding (`RowsBase`); without, it is content height growth.
  rows?: readonly IdleRow[];
  heightAt?: (index: number) => number;
  indexOf?: (place: TranscriptPlace) => number;
  totalHeight: number;
  viewHeight: number;
  lastPrompt?: string;
  now: number;
};

/// The idle stretch read against the layout. A new own prompt after a send (`readerSent`) starts it at its
/// row; other new prompts are only noted. The first read (a load) notes the newest prompt, starting there
/// only if nothing was kept. A full view height of new content below the place pins the mark there,
/// measured from the place, not the last row (a running turn's live line stays last). Rows paging in above,
/// or measuring to drawn heights, move place and total alike, so never count. Returns `state` if unchanged.
export function settleIdle(state: IdleMark, layout: IdleLayout): IdleMark {
  let next = state;
  const prompt = layout.lastPrompt ?? null;
  if (next.prompt === undefined)
    next =
      next.read || next.mark || prompt === null
        ? { ...next, prompt }
        : { read: { place: { rowId: prompt, offset: 0 } }, prompt };
  else if (prompt !== null && prompt !== next.prompt)
    next = next.sent ? { read: { place: { rowId: prompt, offset: 0 } }, prompt } : { ...next, prompt };
  if (next.mark || !next.read || !(layout.viewHeight > 0)) return next;
  const read = next.read;
  const top = layout.topOf(read.place);
  if (top === undefined || !Number.isFinite(top)) return next;
  const { rows, heightAt, indexOf } = layout;
  if (rows && heightAt && indexOf) {
    const index = indexOf(read.place);
    if (index < 0) return next;
    if (!read.base) return { ...next, read: { ...read, base: rowsBase(rows, index, heightAt) } };
    if (grownSince(read.base, rows, index, heightAt) < layout.viewHeight) return next;
    return { ...next, mark: { place: read.place, at: layout.now, why: "idle" } };
  }
  const below = layout.totalHeight - top;
  // First layout measures the start; content that went (fold, shorter measure, live line gone) lowers it.
  if (read.below === undefined || below < read.below) return { ...next, read: { ...read, below } };
  if (below - read.below < layout.viewHeight) return next;
  return { ...next, mark: { place: next.read.place, at: layout.now, why: "idle" } };
}

/// Where Jump up goes: the unread line (`sinceRowId`) first, else the pinned idle mark.
export function jumpUpTarget(
  sinceRowId: string | undefined,
  mark: ManualMark | undefined,
): TranscriptPlace | undefined {
  if (sinceRowId !== undefined) return { rowId: sinceRowId, offset: 0 };
  return mark?.place;
}

/// What a chat keeps across a reload: the place and pinned mark. Not the measured height (the reload's own
/// layout is measured afresh, never pinning by itself), nor the prompt seen (prompts present on load are no send).
export function keptIdle(state: IdleMark): IdleMark {
  return {
    ...(state.read ? { read: { place: state.read.place } } : {}),
    ...(state.mark ? { mark: state.mark } : {}),
  };
}

const IDLE_KEY = "cmux.acpmux.jumpUpIdle";
/// Chats kept, newest first; older ones drop.
const IDLE_KEPT = 64;
type IdleStore = Pick<Storage, "getItem" | "setItem">;
const place = (value: unknown): TranscriptPlace | undefined => {
  const each = value as { rowId?: unknown; offset?: unknown } | undefined;
  return typeof each?.rowId === "string" && typeof each.offset === "number" && Number.isFinite(each.offset)
    ? { rowId: each.rowId, offset: each.offset }
    : undefined;
};
const readAll = (store: IdleStore | undefined): [string, unknown][] => {
  try {
    const parsed: unknown = JSON.parse(store?.getItem(IDLE_KEY) ?? "[]");
    return Array.isArray(parsed) ? parsed.filter((each): each is [string, unknown] => Array.isArray(each)) : [];
  } catch {
    return [];
  }
};

/// The idle stretch chat `sessionId` kept (`keepIdle`), or an empty one.
export function loadIdle(store: IdleStore | undefined, sessionId: string | undefined): IdleMark {
  if (!sessionId) return {};
  const kept = readAll(store).find(([id]) => id === sessionId)?.[1] as
    | { read?: unknown; mark?: { place?: unknown; at?: unknown } }
    | undefined;
  const read = place(kept?.read);
  const markPlace = place(kept?.mark?.place);
  const at = kept?.mark?.at;
  return {
    ...(read ? { read: { place: read } } : {}),
    ...(markPlace && typeof at === "number" ? { mark: { place: markPlace, at, why: "idle" as const } } : {}),
  };
}

/// Keeps chat `sessionId`'s stretch (`keptIdle`) for its next load; missing or full storage keeps nothing.
export function keepIdle(store: IdleStore | undefined, sessionId: string | undefined, state: IdleMark): void {
  if (!sessionId || !store) return;
  const kept = keptIdle(state);
  const entry = { ...(kept.read ? { read: kept.read.place } : {}), ...(kept.mark ? { mark: kept.mark } : {}) };
  const rest = readAll(store).filter(([id]) => id !== sessionId);
  const all = entry.read || entry.mark ? [[sessionId, entry], ...rest] : rest;
  try {
    store.setItem(IDLE_KEY, JSON.stringify(all.slice(0, IDLE_KEPT)));
  } catch {
    // Storage unavailable or full: the stretch lives until the page goes.
  }
}

/// Whether a place at `top` lies outside `[viewTop, viewTop + viewHeight)`, with `margin` px at the edges
/// counted off screen (header and dock cover them).
export function placeOffScreen(top: number | undefined, viewTop: number, viewHeight: number, margin = 0): boolean {
  if (top === undefined || !Number.isFinite(top)) return false;
  return top < viewTop + margin || top > viewTop + viewHeight - margin;
}

/// What the reader sees, in layout px (VirtualTranscript.tsx): `shownTop` is the layout offset at the view's
/// top (scroll offset less `lift`); rows draw `threadTop` under their layout tops, below a floating tab row's
/// `topInset`. The view is `height` tall; the composer dock covers its last `dockSpace`.
export type RowsView = { shownTop: number; height: number; threadTop: number; topInset: number; dockSpace: number };

/// Whether a place at layout `top` is out of sight: above the view's top, or under the dock. Measured where
/// the row draws, not its bare layout top, which counted a chat's first prompt scrolled a few px off while
/// its bubble was in plain sight, so Jump up stood over the live line (gallery
/// agent-pane.transcript#codex-turn-raw-commands).
export function placeOffView(top: number | undefined, view: RowsView): boolean {
  if (top === undefined) return false;
  return placeOffScreen(top + view.threadTop, view.shownTop, view.height - view.topInset - view.dockSpace);
}

/// A press goes back to `back` when held (second press), else to the target, holding the current view.
export type JumpUpPress = { kind: "back"; back: JumpBack } | { kind: "go"; back: JumpBack };
export function pressJumpUp(held: JumpBack | undefined, now: JumpBack): JumpUpPress {
  return held ? { kind: "back", back: held } : { kind: "go", back: now };
}

/// Shown while the place is off screen or a return is `held` (so the second press is there).
export function jumpUpShown(offScreen: boolean, held: boolean): boolean {
  return offScreen || held;
}

/// Whether a row is a prompt the reader sent by hand: one the scroll rail ticks (model.ts `sentByPerson`),
/// and in a shared chat not another person's. `me` is this pane's author id (multiplayer/presenceClient.ts
/// `selfId`); the owner's prompts carry no author and acpmux names the owner `owner`.
export function ownPrompt(row: AcpmuxRow, me = "owner"): boolean {
  if (!sentByPerson(row)) return false;
  return (row.author?.id ?? "owner") === me;
}

/// What `lastOwnPrompt` read last: whose prompts, row count, last row id, and the prompt found.
export type PromptScan = { me?: string; length: number; lastId?: string; found?: { id: string; at: number } };

/// The reader's newest own prompt (`ownPrompt`), where a send's stretch starts. When the rows read last are
/// still the head of these, only the new rows are scanned (O(new rows) per render); otherwise (another chat,
/// rebuild, another author id) one scan back from the end, stopping at the first own prompt.
export function lastOwnPrompt(
  rows: readonly AcpmuxRow[],
  scan: { current: PromptScan },
  me = "owner",
): { id: string; at: number } | undefined {
  const last = scan.current;
  const appended =
    last.me === me && last.length > 0 && rows.length >= last.length && rows[last.length - 1]?.id === last.lastId;
  const from = appended ? last.length : 0;
  let found = appended ? last.found : undefined;
  for (let i = rows.length - 1; i >= from; i--) {
    const row = rows[i]!;
    if (ownPrompt(row, me)) {
      found = { id: row.id, at: row.at };
      break;
    }
  }
  scan.current = { me, length: rows.length, lastId: rows[rows.length - 1]?.id, found };
  return found;
}

/// Wait before a changed stretch is kept (`keepIdle`); a hand scroll changes it every step.
export const IDLE_KEEP_MS = 400;

/// One transcript's idle stretch across chats (VirtualTranscript.tsx): the chat, the stretch, and its keeping.
/// A plain object held for the transcript's life: renders read it without refs, handlers change it. Keeping
/// is debounced by IDLE_KEEP_MS; switching chats or `keepNow` writes pending changes at once, even ones no
/// render read yet.
type KeptIdleSnapshot = {
  hasRead: boolean;
  readRowId: string | undefined;
  readOffset: number;
  hasMark: boolean;
  markRowId: string | undefined;
  markOffset: number;
  markAt: number;
  markWhy: "idle" | undefined;
};

function sameJsonNumber(a: number, b: number): boolean {
  return a === b || (!Number.isFinite(a) && !Number.isFinite(b));
}

function snapshotKeptIdle(state: IdleMark): KeptIdleSnapshot {
  const read = state.read ? state.read.place : undefined;
  const mark = state.mark;
  return {
    hasRead: read !== undefined,
    readRowId: read?.rowId,
    readOffset: read?.offset ?? 0,
    hasMark: mark !== undefined,
    markRowId: mark?.place.rowId,
    markOffset: mark?.place.offset ?? 0,
    markAt: mark?.at ?? 0,
    markWhy: mark?.why,
  };
}

function sameKeptIdle(kept: KeptIdleSnapshot | undefined, state: IdleMark): boolean {
  if (!kept) return false;
  const read = state.read ? state.read.place : undefined;
  if (kept.hasRead !== (read !== undefined)) return false;
  if (read && (kept.readRowId !== read.rowId || !sameJsonNumber(kept.readOffset, read.offset))) return false;
  const mark = state.mark;
  if (kept.hasMark !== (mark !== undefined)) return false;
  if (
    mark &&
    (kept.markRowId !== mark.place.rowId ||
      !sameJsonNumber(kept.markOffset, mark.place.offset) ||
      !sameJsonNumber(kept.markAt, mark.at) ||
      kept.markWhy !== mark.why)
  ) {
    return false;
  }
  return true;
}

export class IdleTracker {
  private sessionId: string | undefined;
  private opened = false;
  private enabled = false;
  private current: IdleMark = {};
  private kept: KeptIdleSnapshot | undefined;
  /// One timer per quiet stretch, however many scroll frames move the place (ui/trailingTimer.ts).
  private timer = trailingTimer(() => this.keepNow());
  /// The place row's index last found (`settle`'s lookup hint).
  readonly hint = { current: -1 };

  constructor(private readonly store: () => IdleStore | undefined = () => globalThis.localStorage) {}

  /// The stretch for chat `sessionId`: the last chat's is kept first, and this one's loads.
  open(sessionId: string | undefined, enabled: boolean): void {
    if (this.opened && sessionId === this.sessionId && enabled === this.enabled) return;
    if (this.opened) this.keepNow();
    this.opened = true;
    this.sessionId = sessionId;
    this.enabled = enabled;
    this.current = enabled ? loadIdle(this.store(), sessionId) : {};
    this.kept = snapshotKeptIdle(this.current);
    this.hint.current = -1;
  }

  get state(): IdleMark {
    return this.current;
  }

  /// The reader scrolled by hand to `place` (`readerScrolled`).
  scrolled(place: TranscriptPlace | undefined): void {
    if (!this.enabled) return;
    this.current = readerScrolled(this.current, place);
    this.keepSoon();
  }

  /// The reader sent a prompt (`readerSent`); `newest` is their newest own prompt seen.
  sent(newest: { id: string; at: number } | undefined): void {
    if (!this.enabled) return;
    this.current = readerSent(this.current, newest, Date.now());
    this.keepSoon();
  }

  /// The stretch read against the layout (`settleIdle`, `now` its clock). Keeping is the caller's (`keepSoon`).
  settle(layout: Omit<IdleLayout, "now">): IdleMark {
    if (!this.enabled) return this.current;
    this.current = settleIdle(this.current, { ...layout, now: Date.now() });
    return this.current;
  }

  /// Keeps the stretch after IDLE_KEEP_MS if what is kept changed.
  keepSoon(): void {
    if (!this.enabled || !this.sessionId) return;
    if (sameKeptIdle(this.kept, this.current)) return;
    this.timer.push(IDLE_KEEP_MS);
  }

  /// Keeps the stretch now if changed, dropping the pending write.
  keepNow(): void {
    this.timer.cancel();
    if (!this.enabled || !this.sessionId) return;
    if (sameKeptIdle(this.kept, this.current)) return;
    this.kept = snapshotKeptIdle(this.current);
    keepIdle(this.store(), this.sessionId, this.current);
  }
}
