// A "Worked for" line (or a subagent group) adds or removes whole virtual rows, which the shared fold
// (fold.ts) cannot size. This file plays those toggles on the same token (`--cv-fold-duration`):
// - rows below the line slide from where they were drawn to their new place (a FLIP on `translate`,
//   which never changes layout, so nothing the virtualizer measures moves);
// - opening, the rows it reveals fade in;
// - closing, a drawn copy of the rows it hides fades out under the rows sliding up over it.
// The line and the rows above it never move here: VirtualTranscript holds the line (foldAnchor.ts)
// and the motion reads places relative to it. Reduce Motion, `data-agent-motion="off"`, a 0 ms token
// or no Web Animations: the toggle applies at once and nothing here runs.
//
// A pass runs only when the rows below the line are placed again (watchTurnFold): a row element
// mounts or unmounts, or a row's placement (`style`, its index) changes. A token streamed into a row
// changes neither, so streaming never runs one. The watcher stops when the fold ends: its timer, the
// next toggle, another chat, or the transcript unmounting.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { foldMotion, foldMs } from "./fold";
import { FOLD_SETTLE_MS } from "./foldAnchor";
import { LOAD_FADE_CLASS } from "../../shared/loadFade";
import { EXIT_EASING, exitLeadMs } from "./exitLead";
import type { LayoutGeometry } from "../conversationGeometry";

/// The fold's state on the thread while it plays: "open" or "close" (the CSS and tests read it).
export const TURN_FOLD_ATTR = "data-turn-fold";
/// A drawn copy of a row a close hides, fading out where the row was (conversation.css).
export const TURN_FOLD_GHOST = "acpmux-row--fold-ghost";

/// A row as the transcript places it: its id and top (layout px), by index.
export type PlacedRows = {
  count: number;
  /// The id of the row at `index` (read on demand: nothing here copies the whole transcript per render).
  idAt: (index: number) => string | undefined;
  tops: ArrayLike<number>;
};

/** Indexed placement consumed by the fold without materializing row tops. */
export type IndexedPlacedRows = {
  count: number;
  idAt: (index: number) => string | undefined;
  geometry: LayoutGeometry;
};

export type FoldPlacedRows = PlacedRows | IndexedPlacedRows;

function topAt(placed: FoldPlacedRows, index: number): number {
  return "geometry" in placed ? placed.geometry.topAt(index) : (placed.tops[index] ?? 0);
}

/// A row element the fold moves: where it is placed below the line, and how it plays.
type Moving = {
  id: string;
  /// Its place below the line, as last placed.
  top: number;
  /// How far above or below that place it starts (where the row was drawn at the toggle).
  delta: number;
  /// A row the open revealed: it fades in.
  reveal: boolean;
  animations: Animation[];
};

export type TurnFold = {
  /// The toggled row, and its index when last placed (a hint: rows stream in only below it).
  id: string;
  at: number;
  opening: boolean;
  sessionId?: string;
  ms: number;
  /// A close's exit lead (exitLead.ts): the copies of the rows it hides fade out over it, and nothing
  /// moves until it ends. 0 for an open.
  lead: number;
  /// When the motion started and when it stops (performance.now()). Every animation runs on this
  /// one clock, so an element that mounts mid-fold starts part way, in step with the rest.
  start: number;
  until: number;
  /// The rows as placed at the toggle: where any row below the line was then, mounted or not.
  startRows: FoldPlacedRows;
  startAt: number;
  /// `startRows`' indexes by id, made the first time a row needs one.
  startIndex?: Map<string, number>;
  /// Every row element below the line the fold has drawn, while it is mounted.
  moving: Map<HTMLElement, Moving>;
  /// The drawn copy of a row that left the mounted rows mid-fold, by row id.
  copies: Map<string, HTMLElement>;
  /// The animations this fold started, so another toggle can settle them first.
  animations: Set<Animation>;
  /// Stops the watcher (watchTurnFold) and tells the transcript the fold is over; once, at its end.
  stop?: () => void;
  /// Safety timer that clears the fold state when it finishes.
  timer?: ReturnType<typeof setTimeout>;
};

/// The fold each thread plays now: a fold's own timer ends only that fold, not a later one.
const playing = new WeakMap<HTMLElement, TurnFold>();

/// The mounted rows of `thread` (its `.acpmux-row` articles), each with its index.
function mountedRows(thread: HTMLElement): { node: HTMLElement; id: string; index: number }[] {
  const out: { node: HTMLElement; id: string; index: number }[] = [];
  for (const node of thread.querySelectorAll<HTMLElement>(":scope > .acpmux-row[data-row-id]")) {
    const index = Number(node.getAttribute("aria-posinset")) - 1;
    if (index >= 0) out.push({ node, id: node.dataset.rowId!, index });
  }
  return out;
}

/// Where row `id` is in `placed`: at `hint` when it is still there, else found.
function indexOfRow(placed: FoldPlacedRows, id: string, hint = -1): number {
  if (hint >= 0 && placed.idAt(hint) === id) return hint;
  for (let index = 0; index < placed.count; index += 1) if (placed.idAt(index) === id) return index;
  return -1;
}

/// How far below the line row `id` was placed at the toggle; undefined for a row the toggle added.
function startTop(fold: TurnFold, id: string): number | undefined {
  if (!fold.startIndex) {
    fold.startIndex = new Map();
    for (let index = fold.startAt + 1; index < fold.startRows.count; index += 1)
      fold.startIndex.set(fold.startRows.idAt(index)!, index);
  }
  const index = fold.startIndex.get(id);
  return index === undefined ? undefined : topAt(fold.startRows, index) - topAt(fold.startRows, fold.startAt);
}

/// The fold copies each thread holds, recorded where a fold puts one in (`placeCopy`), so the
/// transcript's sweep reads only them and never walks the thread's rows.
const placedCopies = new WeakMap<HTMLElement, Set<HTMLElement>>();

/// Puts a fold's `copy` in `thread` before `before`, and records it for `sweepFoldCopies`. Every fold
/// puts its copies in through here.
export function placeCopy(thread: HTMLElement, copy: HTMLElement, before: Node | null): void {
  thread.insertBefore(copy, before);
  let copies = placedCopies.get(thread);
  if (!copies) placedCopies.set(thread, (copies = new Set()));
  copies.add(copy);
}

/// Takes out of `thread` every fold copy (`placeCopy`) that no playing fold owns, and answers how many
/// it took. A copy lives only while its fold plays: the fold that made it takes it out when it ends
/// (`settleTurnEnd`, `settleTurnFold`). One left behind drew a turn's folded messages at full ink over
/// the rows the reader scrolled to, until the page reloaded (CMUX-896). `owned`: whether a playing
/// fold holds the copy. O(1) when the thread holds no copy, else O(copies put in since the last sweep).
export function sweepFoldCopies(thread: HTMLElement | null, owned: (copy: HTMLElement) => boolean): number {
  const copies = thread ? placedCopies.get(thread) : undefined;
  if (!thread || !copies || copies.size === 0) return 0;
  let taken = 0;
  for (const copy of copies) {
    // Taken out already (its fold ended): forgotten. Put in again, it is recorded again.
    if (copy.parentElement !== thread) {
      copies.delete(copy);
      continue;
    }
    if (owned(copy)) continue;
    copy.remove();
    copies.delete(copy);
    taken += 1;
  }
  return taken;
}

/// A copy of `row` that can sit in the thread for a moment: no ids, nothing focusable or found.
/// How many px of `node`'s bottom its clip-path hides now (tailGlide.ts clips the row above a row
/// gliding down under it), or 0. One style read, only while something plays on the row.
const INSET_CLIP_RE = /^inset\(([^)]*)\)/;
const GHOST_STRIP_ATTRS = [
  "aria-posinset",
  "aria-setsize",
  "aria-label",
  "aria-current",
  "data-transcript-active",
] as const;

function insetBottom(clip: string): number {
  const inset = INSET_CLIP_RE.exec(clip);
  if (!inset) return 0;
  const body = inset[1]!;
  const len = body.length;
  let token = 0;
  let first = 0;
  let pos = 0;
  while (pos <= len) {
    let end = pos;
    while (end < len && body.charCodeAt(end) > 32) end += 1;
    if (token === 0) first = Number.parseFloat(body.slice(pos, end)) || 0;
    else if (token === 2) return Number.parseFloat(body.slice(pos, end)) || 0;
    if (end >= len) break;
    while (end < len && body.charCodeAt(end) <= 32) end += 1;
    pos = end;
    token += 1;
  }
  return first;
}

export function clippedBottom(node: HTMLElement): number {
  if (isPageHidden(node.ownerDocument) || !node.getAnimations?.().length) return 0;
  const clip = (node.ownerDocument.defaultView ?? window).getComputedStyle(node).clipPath;
  if (!clip || clip === "none") return 0;
  const bottom = insetBottom(clip);
  return bottom > 0.5 ? bottom : 0;
}

/// A drawn copy of `row`, inert, for a fold to move while the row itself goes. A row clipped as its
/// copy is taken (tailGlide.ts, over the row gliding under it) keeps that clip on the copy: a clone
/// takes none of the row's animations, so the copy drew its whole box at once, its last lines over
/// the row under it (the turn-end fold's ghost of the reply over the live line).
/// A drawn row that is a running turn's clock: the live line, or the turn's header in its running
/// phase (turns.ts `turnHeaderId`), which holds the ended line's chevron slot unseen (WorkingFor.tsx).
export const isLiveClockNode = (node: Element) =>
  node.classList.contains("acpmux-working") || node.querySelector(".cv-worked__chevron.is-reserved") !== null;

export function ghostOf(row: HTMLElement): HTMLElement {
  const clip = clippedBottom(row);
  const copy = row.cloneNode(true) as HTMLElement;
  if (clip > 0) copy.style.clipPath = `inset(-4096px -4096px ${Math.ceil(clip)}px -4096px)`;
  copy.removeAttribute("id");
  copy.removeAttribute("data-row-id");
  copy.removeAttribute("tabindex");
  const stripped = copy.querySelectorAll<HTMLElement>("[id], [data-row-id], [tabindex]");
  for (let i = 0; i < stripped.length; i += 1) {
    const node = stripped[i]!;
    node.removeAttribute("id");
    node.removeAttribute("data-row-id");
    node.removeAttribute("tabindex");
  }
  for (let i = 0; i < GHOST_STRIP_ATTRS.length; i += 1) copy.removeAttribute(GHOST_STRIP_ATTRS[i]!);
  copy.classList.remove("acpmux-row--enter", "acpmux-row--message-enter", "acpmux-row--older");
  // A row that arrived while the chat loaded keeps the load fade's class, and a PR card in it its own
  // (shared/loadFade.ts): copied, the ghost would play that fade again from opacity 0.
  copy.classList.remove(LOAD_FADE_CLASS);
  for (const node of copy.querySelectorAll<HTMLElement>(`.${LOAD_FADE_CLASS}, [data-load-fade]`)) {
    node.classList.remove(LOAD_FADE_CLASS);
    node.removeAttribute("data-load-fade");
  }
  for (const node of copy.querySelectorAll<HTMLElement>(".acpmux-row__message-presentation"))
    node.classList.remove("acpmux-row__message-presentation");
  copy.classList.add(TURN_FOLD_GHOST);
  copy.setAttribute("aria-hidden", "true");
  copy.setAttribute("inert", "");
  return copy;
}

/// A row's path on the fold's clock, in the view's coordinates: its top where the clock starts and
/// where it lands, and the band its text draws in (its box less its paddings: a row's bottom padding
/// is its gap to the next row). `clip`: what a clip hides of its bottom where the clock starts, opening
/// on the same clock (turnEndFold.ts clips a row that drew over the row under it when the turn ended).
/// Its opening is not linear in the clock past the row's padding, so it is read at the first frame only;
/// the turn end's fold keeps such a row's copies below its bottom at rest (`covers`), where it hides
/// nothing of them at the last frame either.
export type CoverPath = { from: number; to: number; height: number; padTop: number; padBottom: number; clip?: number };

/// The bottom a ghost's own clip hides (ghostOf keeps the clip its row had when the turn ended).
export function clippedBottomOf(copy: HTMLElement): number {
  const clip = copy.style.clipPath;
  if (!clip) return 0;
  return Math.max(0, insetBottom(clip));
}

/// The clip that keeps a copy of a row that went out from under the rows coming over it, as its two
/// keyframes, or undefined when no row comes over it. The copy fades where it was (or tucks) while the
/// rows that stay slide over its place; still faint, its text drew under theirs: the copy of a call
/// the turn folded ("Checked git status") under the reply sliding up over it, in the fold's first
/// frames (agent-pane-stream-row-overlap, since #41078 counted a copy's text: Leo, 2026-11-11, "a
/// breif moment where ther'es overlapping text between the sent out text (from you) and the subequent
/// tool calls/thinking"). So the copy draws only outside the rows over it, as a row under a glass card
/// would: its bottom up to the text top of the rows that start under it, its top down to the text
/// bottom of the rows that start over it. Every row and the copy move linearly in the fold's progress,
/// so each overlap is linear in it too, and the clip at the first and the last frame, played on the
/// same clock, covers every frame between (the largest of lines, read at both ends, is never under
/// any of them). O(mounted rows) per copy, from what the pass already read.
export function coverClip(
  copy: CoverPath,
  rows: readonly CoverPath[],
  own: number,
  ownEnd = own,
): [Keyframe, Keyframe] | undefined {
  let bottomFrom = own;
  let bottomTo = ownEnd;
  let topFrom = 0;
  let topTo = 0;
  for (const row of rows) {
    if (row.from >= copy.from) {
      bottomFrom = Math.max(bottomFrom, copy.from + copy.height - (row.from + row.padTop));
      bottomTo = Math.max(bottomTo, copy.to + copy.height - (row.to + row.padTop));
    } else {
      topFrom = Math.max(topFrom, row.from + row.height - Math.max(row.padBottom, row.clip ?? 0) - copy.from);
      topTo = Math.max(topTo, row.to + row.height - row.padBottom - copy.to);
    }
  }
  // Only what reaches past the copy's own paddings hides any of its text.
  const hides =
    Math.max(bottomFrom, bottomTo) > Math.max(own, copy.padBottom) + 0.5 ||
    Math.max(topFrom, topTo) > copy.padTop + 0.5;
  if (!hides) return undefined;
  const inset = (top: number, bottom: number) =>
    `inset(${Math.max(0, Math.ceil(top))}px -4096px ${Math.max(0, Math.ceil(bottom))}px -4096px)`;
  return [{ clipPath: inset(topFrom, bottomFrom) }, { clipPath: inset(topTo, bottomTo) }];
}

/// A box's height and paddings: where its text draws (`coverClip`). One style read.
export function boxOf(node: HTMLElement): { height: number; padTop: number; padBottom: number } {
  const style = (node.ownerDocument.defaultView ?? window).getComputedStyle(node);
  return {
    height: node.offsetHeight,
    padTop: Number.parseFloat(style.paddingTop) || 0,
    padBottom: Number.parseFloat(style.paddingBottom) || 0,
  };
}

/// Starts the fold of row `id` the reader toggled, or undefined when it applies at once. `opening`:
/// the row was closed. Reads the rows as they are drawn now, before the toggle's render.
export function startTurnFold(
  thread: HTMLElement | null,
  id: string,
  opening: boolean,
  placed: FoldPlacedRows,
  sessionId: string | undefined,
  now = performance.now(),
): TurnFold | undefined {
  if (!thread || isPageHidden(thread.ownerDocument)) return undefined;
  const ms = foldMs(thread);
  if (ms <= 0) return undefined;
  const at = indexOfRow(placed, id);
  if (at < 0) return undefined;
  const moving = new Map<HTMLElement, Moving>();
  for (const row of mountedRows(thread)) {
    if (row.index <= at || placed.idAt(row.index) !== row.id) continue;
    const top = topAt(placed, row.index) - topAt(placed, at);
    moving.set(row.node, { id: row.id, top, delta: 0, reveal: false, animations: [] });
  }
  thread.setAttribute(TURN_FOLD_ATTR, opening ? "open" : "close");
  const lead = opening ? 0 : exitLeadMs(ms, 1, thread);
  const fold: TurnFold = {
    id,
    at,
    opening,
    sessionId,
    ms,
    lead,
    start: now,
    until: now + lead + ms + FOLD_SETTLE_MS,
    startRows: "geometry" in placed ? placed : { ...placed, tops: Float64Array.from(placed.tops as ArrayLike<number>) },
    startAt: at,
    moving,
    copies: new Map(),
    animations: new Set(),
  };
  playing.set(thread, fold);
  // The state goes when the fold is over even if nothing renders the transcript again by then.
  fold.timer = setTimeout(
    () => {
      fold.timer = undefined;
      endTurnFold(thread, fold);
    },
    lead + ms + FOLD_SETTLE_MS,
  );
  return fold;
}

/// Ends `fold`: its watcher stops, the thread's state attribute goes, and any leftover copies are removed.
export function endTurnFold(thread: HTMLElement | null, fold: TurnFold | undefined): void {
  if (!fold) return;
  if (fold.timer !== undefined) {
    clearTimeout(fold.timer);
    fold.timer = undefined;
  }
  const stop = fold.stop;
  fold.stop = undefined;
  stop?.();
  fold.until = 0;
  for (const copy of fold.copies.values()) copy.remove();
  fold.copies.clear();
  fold.moving.clear();
  fold.animations.clear();
  fold.startIndex = undefined;
  fold.startRows = { count: 0, idAt: () => undefined, tops: [] };
  if (!thread || playing.get(thread) !== fold) return;
  playing.delete(thread);
  thread.removeAttribute(TURN_FOLD_ATTR);
}

/// Ends `fold` at once, drawn where it lands: the copies of rows it hid go now and its animations finish.
/// Before another toggle measures its line, when the page hides, and when the chat changes.
export function settleTurnFold(thread: HTMLElement | null, fold: TurnFold | undefined, ghosts: Set<HTMLElement>): void {
  if (!fold) return;
  fold.until = 0;
  for (const copy of fold.copies.values()) copy.remove();
  fold.copies.clear();
  for (const ghost of ghosts) ghost.remove();
  ghosts.clear();
  for (const animation of fold.animations) {
    try {
      animation.finish();
    } catch {
      try {
        animation.cancel();
      } catch {
        // Ignore already-detached animations.
      }
    }
  }
  fold.animations.clear();
  fold.moving.clear();
  endTurnFold(thread, fold);
}

/// One pass of `fold` after the rows were placed again. Each row below the line slides, on the
/// fold's clock, from where it was drawn at the toggle to its place, or fades in when the open
/// revealed it; one that mounts mid-fold joins part way, and one that leaves leaves a drawn copy that
/// goes on (a row the close hid fades out). False once the fold is over or another chat shows.
export function playTurnFold(
  fold: TurnFold,
  thread: HTMLElement,
  placed: FoldPlacedRows,
  sessionId: string | undefined,
  ghosts: Set<HTMLElement>,
  now = performance.now(),
): boolean {
  if (isPageHidden(thread.ownerDocument) || now > fold.until || fold.sessionId !== sessionId) return false;
  const at = indexOfRow(placed, fold.id, fold.at);
  if (at < 0) return false;
  fold.at = at;
  const easing = foldMotion.easing(thread);
  // The move starts when the close's exit lead ends; until then each row holds where it starts
  // (`backwards`), and the copies fade out (`exit`).
  const clock = { duration: fold.ms, delay: Math.min(0, fold.start - now) + fold.lead, easing };
  const play = (node: HTMLElement, keyframes: Keyframe[], fill?: FillMode) => {
    const held: FillMode | undefined = fold.lead > 0 ? (fill === "forwards" ? "both" : (fill ?? "backwards")) : fill;
    const animation = node.animate(keyframes, held ? { ...clock, fill: held } : clock);
    fold.animations.add(animation);
    return animation;
  };
  /// A copy's ink going to 0 on the exit's clock: the lead, from the fold's start.
  const exit = (node: HTMLElement) => {
    const animation = node.animate([{ opacity: 1 }, { opacity: 0 }], {
      duration: fold.lead,
      delay: Math.min(0, fold.start - now),
      easing: EXIT_EASING,
      fill: "both",
    });
    fold.animations.add(animation);
    return animation;
  };
  const all = mountedRows(thread);
  const rows: typeof all = [];
  const mounted = new Set<HTMLElement>();
  const mountedIds = new Set<string>();
  for (let i = 0; i < all.length; i += 1) {
    const row = all[i]!;
    mounted.add(row.node);
    if (row.index > at && placed.idAt(row.index) === row.id) {
      rows.push(row);
      mountedIds.add(row.id);
    }
  }
  for (const row of rows) {
    // The row is drawn again: its copy goes.
    const copy = fold.copies.get(row.id);
    if (copy) {
      fold.copies.delete(row.id);
      ghosts.delete(copy);
      copy.remove();
    }
    const top = topAt(placed, row.index) - topAt(placed, at);
    const from = startTop(fold, row.id);
    const reveal = from === undefined && fold.opening;
    const delta = from === undefined ? 0 : from - top;
    const last = fold.moving.get(row.node);
    if (last && Math.abs(last.delta - delta) < 0.5 && last.reveal === reveal) {
      last.top = top;
      continue;
    }
    for (const animation of last?.animations ?? []) {
      animation.cancel();
      fold.animations.delete(animation);
    }
    const animations: Animation[] = [];
    if (Math.abs(delta) >= 0.5) animations.push(play(row.node, [{ translate: `0 ${delta}px` }, { translate: "0 0" }]));
    if (reveal) animations.push(play(row.node, [{ opacity: 0 }, { opacity: 1 }]));
    fold.moving.set(row.node, { id: row.id, top, delta, reveal, animations });
  }
  // Row elements that left the mounted rows. Only while a fold plays (its time, about a fifth of a
  // second, is the only window this runs in) and only in a pass where a row left: the rows below the
  // line are indexed once for that pass.
  let index: Map<string, number> | undefined;
  let paths: CoverPath[] | undefined;
  const below = rows[0]?.node ?? null;
  for (const [node, row] of fold.moving) {
    if (mounted.has(node)) continue;
    fold.moving.delete(node);
    if (mountedIds.has(row.id) || fold.copies.has(row.id)) continue;
    if (!index) {
      index = new Map<string, number>();
      for (let pos = at + 1; pos < placed.count; pos += 1) {
        index.set(placed.idAt(pos)!, pos);
      }
    }
    const place = index.get(row.id);
    // A live clock is replaced by Worked for or the activity line, rather than folded work.
    // Keeping its old words as a fading copy draws two clocks while the replacement is present.
    if (place === undefined && isLiveClockNode(node)) continue;
    // Still a row, past the mounted ones: the copy slides on to its place. Gone (the close hid it):
    // it fades out where it was, under the rows sliding over it, over the whole fold (a shorter fade
    // left a blank band behind).
    const to = place === undefined ? 0 : topAt(placed, place) - topAt(placed, at) - row.top;
    const first: Keyframe = {};
    const end: Keyframe = {};
    let hasMotion = false;
    if (Math.abs(row.delta) >= 0.5 || Math.abs(to) >= 0.5) {
      first.translate = `0 ${row.delta}px`;
      end.translate = `0 ${to}px`;
      hasMotion = true;
    }
    // Gone (the close hid it): its text leaves on the exit lead, before anything moves over its place.
    const exits = place === undefined && fold.lead > 0;
    if (place === undefined && !exits) {
      first.opacity = 1;
      end.opacity = 0;
      hasMotion = true;
    } else if (place !== undefined && row.reveal) {
      first.opacity = 0;
      end.opacity = 1;
      hasMotion = true;
    }
    if (!hasMotion && !exits) continue;
    const ghost = ghostOf(node);
    placeCopy(thread, ghost, below);
    ghosts.add(ghost);
    fold.copies.set(row.id, ghost);
    const drop = () => {
      ghosts.delete(ghost);
      if (fold.copies.get(row.id) === ghost) fold.copies.delete(row.id);
      ghost.remove();
    };
    // The copy lasts its move, or its exit when it only fades; either ending drops it.
    const motion = hasMotion ? play(ghost, [first, end], "forwards") : undefined;
    const faded = exits ? exit(ghost) : undefined;
    const last = motion ?? faded!;
    last.onfinish = drop;
    last.oncancel = drop;
    // The copy draws only outside the rows sliding over its place, on the same clock, so its fading
    // text never shows under theirs (`coverClip`, as the turn end's fold does: turnEndFold.ts).
    // Read only in a pass where a copy is made: each mounted row's path and box, then the copy's.
    if (!paths) {
      paths = [];
      for (let i = 0; i < rows.length; i += 1) {
        const mountedNode = rows[i]!.node;
        const moving = fold.moving.get(mountedNode);
        if (moving) paths.push({ from: moving.top + moving.delta, to: moving.top, ...boxOf(mountedNode) });
      }
    }
    const cover = coverClip(
      { from: row.top + row.delta, to: row.top + (end.translate === undefined ? row.delta : to), ...boxOf(ghost) },
      paths,
      clippedBottomOf(ghost),
    );
    if (cover) play(ghost, cover, "forwards");
    // A hidden page suspends its animations: the copy never outlasts the fold.
    setTimeout(drop, Math.max(0, fold.until - now));
  }
  return true;
}

/// What a row's placement changes on its element: its offset (`style`) and its index.
const PLACED: MutationObserverInit = { attributes: true, attributeFilter: ["style", "aria-posinset"] };
const isRow = (node: Node): node is HTMLElement =>
  node.nodeType === 1 &&
  (node as Element).classList.contains("acpmux-row") &&
  (node as Element).hasAttribute("data-row-id");

/// Plays `fold` each time the rows below its line are placed again: the thread's row elements
/// mount or unmount, or a mounted row's placement changes. `read` gives the rows as placed now.
/// `done` runs once when the fold ends (its timer, a settle, or another chat); the observer stops then.
export function watchTurnFold(
  fold: TurnFold,
  thread: HTMLElement,
  read: () => { placed: FoldPlacedRows; sessionId: string | undefined },
  ghosts: Set<HTMLElement>,
  done: () => void,
): void {
  const Observer = thread.ownerDocument.defaultView?.MutationObserver;
  if (!Observer) {
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) settleTurnFold(thread, fold, ghosts);
    }, thread.ownerDocument);
    fold.stop = () => {
      stopVisibility();
      done();
    };
    if (isPageHidden(thread.ownerDocument)) settleTurnFold(thread, fold, ghosts);
    return;
  }
  const observer = new Observer((records) => {
    let moved = false;
    for (const record of records) {
      // Rows are the only nodes watched for attributes.
      if (record.type === "attributes") moved = true;
      for (const node of record.addedNodes)
        if (isRow(node)) {
          observer.observe(node, PLACED);
          moved = true;
        }
      for (const node of record.removedNodes) if (isRow(node)) moved = true;
    }
    if (!moved) return;
    const now = read();
    if (!playTurnFold(fold, thread, now.placed, now.sessionId, ghosts)) settleTurnFold(thread, fold, ghosts);
  });
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) settleTurnFold(thread, fold, ghosts);
  }, thread.ownerDocument);
  fold.stop = () => {
    stopVisibility();
    observer.disconnect();
    done();
  };
  if (isPageHidden(thread.ownerDocument)) {
    settleTurnFold(thread, fold, ghosts);
    return;
  }
  observer.observe(thread, { childList: true });
  for (const node of thread.children) if (isRow(node)) observer.observe(node, PLACED);
}
