// The running turn's live line holds still at the bottom while the reply above it chases home
// (Leo, 2026-11-11, on his NIGHTLY's reply landing: "this sequence is just absolute death ... the
// animation system is so borked and unintegrated").
//
// While the view follows a running turn, each line the reply grows by moves the scroll offset to the
// new end at once, and the follow chase (followChase.ts) draws the whole thread back by it and brings
// it home on its spring. The live line under the reply took that growth on a glide of its own
// (tailGlide.ts, the 80 ms arrival step, down) while the chase raised the thread over about 180 ms
// (up): two curves on one row, so it bobbed down and back on every line, 17 to 21 times a reply
// (agent-pane-turn-end-motion.test.ts).
//
// The followed view's last row already lies at the view's end in layout, so the one motion that keeps
// it still is none. While pinned, the chase's own frame (followChase `draw`) draws the live line
// against the thread's offset (`translate: 0 -x`) and clips the row over it at the line's drawn top
// by the same x, in the same frame, as plain px: one transform for the thread and the line, the
// reply's newest line showing from under the live line as the chase brings it up, and nothing drawn
// over the next row. The live line never glides then (tailGlide `pinned`).
//
// Pinned only while the live line is the thread's last row and the rows that come are not a send's
// (the send's rows rise out from behind the composer together, the live line with them), and never
// through the turn's end (its fold moves the rows itself). Unpinned while the thread is still drawn
// away, the line plays from where it was drawn home on the arrival step, so it never jumps.
//
// Inline `translate` and `clip-path` only: no layout, so the virtualizer's heights and the scroll
// offset stay exact. O(1) a frame: the live row and the row over it, kept from the pass. Reduce Motion
// and motion off never move the chase (x stays 0), so this draws nothing.
import { motionMode } from "../../../ui/motion/motionMode";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { LIVE_THINKING } from "./turns";
import { keyframeKinds } from "./keyframeKinds";

export const PIN_LIVE_ATTR = "data-pin-live";

type Pinned = {
  live: HTMLElement;
  /// The rows over the live line read so far (`reachAbove`), nearest first, with their layout bottoms:
  /// those its held place reaches now, and each that played a glide of its own while pinned. Each one
  /// read stays listed for the pin, so a clip set on it is cleared with the pin.
  above: { row: HTMLElement; bottom: number }[];
  /// The rows `above` lists.
  listed: Set<Element>;
  /// The next row up not yet read, and its layout bottom; null past the thread's first row.
  next: HTMLElement | null;
  nextBottom: number;
  nextHeight: number;
  /// The farthest the line's held place may reach above its top this pin (a viewport, or the chase's
  /// offset when it is drawn further away): no row past it is ever read.
  reach: number;
  /// The live line's layout top in the thread.
  top: number;
  /// The thread offset last drawn against.
  x: number;
  /// How far the line still rides with the thread: taken while the chase was drawn away, the line
  /// keeps its drawn place (it never jumps by the offset); it holds still as the thread is drawn
  /// further away and comes home with the thread as it comes back (`cap` only shrinks, to 0).
  cap: number;
  /// What the line was held back by as last painted, noted as the placement pass begins
  /// (`notePinPass`): the pass's own chase moves `x` before the pin is let go in it.
  painted?: number;
  /// The reader took the view: the line and its clips hold where they are drawn.
  held?: boolean;
  /// The nearest row over the line when it was taken, and its layout bottom: a pass that finds the line
  /// where it was under the same row keeps the pin as it is (`pinLiveLine`).
  first: Element | null;
  firstBottom: number;
  /// Where the rows lie, from the placement pass that took the pin (`PinPlaced`); none after a size
  /// observer's refresh, which reads the page.
  placed?: PinPlaced;
};

/// The transcript's own placement (tailGlide.ts PlacedRows: the `top` each row is set to and its
/// measured height), so taking the pin reads no row's box. Read from the page (offsetTop), the live
/// line's top forced a second style and layout pass in each streamed frame of 16 orchestrator children,
/// 12.7 ms/s (bench/orchestrator-16.bench.ts ORCH_LAYOUT=1). None while rows flow (a live resize):
/// the page places them.
export type PinPlaced = {
  indexOf(id: string): number;
  topAt(index: number): number;
  heightAt(index: number): number;
};

/// A row's layout top and height in the thread: from `placed` when it holds the row, else the page's.
/// Rounded as offsetTop and offsetHeight are, so a pin taken from either reads the same. O(1).
function boxOf(row: HTMLElement, placed: PinPlaced | undefined): { top: number; height: number } {
  const id = placed ? row.dataset.rowId : undefined;
  const index = id === undefined ? -1 : placed!.indexOf(id);
  if (index >= 0) return { top: Math.round(placed!.topAt(index)), height: Math.round(placed!.heightAt(index)) };
  return { top: row.offsetTop, height: row.offsetHeight };
}
const pinned = new WeakMap<HTMLElement, Pinned>();
const watchedGlides = new WeakSet<Animation>();

/// What the line was held back by when it was let go: the glide of the same pass (tailGlide.ts) starts
/// it from there. `used` once a glide took it.
export type PinCarry = { id: string; y: number; used: boolean };

/// How far `thread` is drawn from its layout now (its inline translate's y).
function threadY(thread: HTMLElement): number {
  const y = Number.parseFloat(thread.style.translate.split(" ")[1] ?? "");
  return Number.isFinite(y) ? y : 0;
}

function clear(rows: Pinned) {
  rows.live.style.removeProperty("translate");
  for (const { row } of rows.above) row.style.removeProperty("clip-path");
}

/// The rows over `live` (earlier siblings), nearest first, until one ends more than `reach` above it.
function rowsAbove(live: HTMLElement, reach: number): { row: HTMLElement; bottom: number }[] {
  const out: { row: HTMLElement; bottom: number }[] = [];
  for (let at = live.previousElementSibling; at; at = at.previousElementSibling) {
    if (!(at instanceof HTMLElement) || !at.classList.contains("acpmux-row")) continue;
    const bottom = at.offsetTop + at.offsetHeight;
    if (bottom < live.offsetTop - reach) break;
    if (at.offsetHeight > 0) out.push({ row: at, bottom });
  }
  return out;
}

/// Whether the nearest row over `live` is the one `rows` was taken under, ending where it did. O(1).
function sameAbove(rows: Pinned, live: HTMLElement): boolean {
  let at = live.previousElementSibling;
  while (at && !(at instanceof HTMLElement && at.classList.contains("acpmux-row"))) at = at.previousElementSibling;
  if (at !== rows.first) return false;
  if (!at) return true;
  const box = boxOf(at as HTMLElement, rows.placed);
  return box.top + box.height === rows.firstBottom;
}

/// The row over `from` (it, or its nearest earlier sibling row) as the next one `reachAbove` reads.
function stepUp(rows: Pinned, from: Element | null): void {
  for (let at = from; at; at = at.previousElementSibling)
    if (at instanceof HTMLElement && at.classList.contains("acpmux-row")) {
      const box = boxOf(at, rows.placed);
      rows.next = at;
      rows.nextHeight = box.height;
      rows.nextBottom = box.top + box.height;
      return;
    }
  rows.next = null;
}

/// Lists the rows over the live line that end within `px` above its top (at most the pin's `reach`),
/// reading each row once a pin, nearest first: O(rows the line's held place reaches), never every
/// row in view. A streamed token holds the line back by a line at most, so a pass reads a row or two;
/// a pass over 60 rows in view read all 60, 3 layout reads each (Leo, 2026-11-04: "never ...
/// acceptable ... linear time growth degradation").
function reachAbove(rows: Pinned, px: number): void {
  const floor = rows.top - Math.min(Math.max(px, 0), rows.reach);
  while (rows.next && rows.nextBottom >= floor) {
    const row = rows.next;
    const [bottom, height] = [rows.nextBottom, rows.nextHeight];
    stepUp(rows, row.previousElementSibling);
    if (height > 0 && !rows.listed.has(row)) {
      rows.above.push({ row, bottom });
      rows.listed.add(row);
    }
  }
}

/// Ends the clip animations `playing` on a row (Web Animations override its inline clip). O(its own).
function dropClipGlides(playing: readonly Animation[]) {
  for (const animation of playing) {
    if (keyframeKinds(animation.effect).clips) animation.cancel();
  }
}

const NONE: readonly Animation[] = [];

/// `Node.DOCUMENT_POSITION_PRECEDING`: the other node comes before this one.
const PRECEDING = 2;

/// The animations on each row over the line (not their children or pseudo-elements, as `row.getAnimations()`
/// reads them), from one read of the thread's: O(animations playing in it). A read per row cost each streamed
/// update a style check per row in view, 1.4 ms of a token or tool call in a chat of short turns (60 rows in
/// view, against 0.04 to 0.19 ms with 31; bench/transcript-replay.bench.ts PROFILE=1, FIXTURE=god).
/// A row over the line not yet listed that plays a translate of its own (a glide, tailGlide.ts) is listed
/// now, within the pin's reach: drawn down from its place it can pass the line's top from farther up than
/// the held place reaches, and only it can.
function playingOn(thread: HTMLElement, rows: Pinned): Map<Element, Animation[]> {
  const out = new Map<Element, Animation[]>();
  if (typeof thread.getAnimations !== "function") return out;
  const listed = rows.listed;
  for (const animation of thread.getAnimations({ subtree: true })) {
    const effect = animation.effect as KeyframeEffect | null;
    const target = effect?.target;
    if (!target || effect.pseudoElement) continue;
    if (!listed.has(target)) {
      if (
        target.parentElement !== thread ||
        !(target instanceof HTMLElement) ||
        !target.classList.contains("acpmux-row") ||
        !(rows.live.compareDocumentPosition(target) & PRECEDING) ||
        translatingOf([animation]).length === 0
      )
        continue;
      const height = target.offsetHeight;
      const bottom = target.offsetTop + height;
      if (height <= 0 || bottom < rows.top - rows.reach) continue;
      rows.above.push({ row: target, bottom });
      listed.add(target);
    }
    const list = out.get(target);
    if (list) list.push(animation);
    else out.set(target, [animation]);
  }
  return out;
}

/// Draws the pinned live line of `thread` against the thread's offset `x`: the chase's frame calls
/// it with the thread's translate. Each row over it is clipped where it would pass the line's drawn
/// top. Nothing pinned: nothing drawn.
export function drawPinned(thread: HTMLElement, x: number): void {
  const rows = pinned.get(thread);
  if (!rows || rows.held) return;
  drawPinRows(thread, rows, x);
}

function drawPinRows(thread: HTMLElement, rows: Pinned, x: number): void {
  rows.cap = Math.max(0, Math.min(rows.cap, x));
  rows.x = x;
  // Held back by what the thread is drawn away past the line's cap.
  const held = x - rows.cap;
  // Read every gliding offset before changing any row's translate or clip: first the rows the held
  // place reaches, then any row farther up that a glide draws down.
  reachAbove(rows, held);
  const playing = playingOn(thread, rows);
  const above = rows.above.map(({ row, bottom }) => {
    const own = playing.get(row) ?? NONE;
    const slides = translatingOf(own);
    const translate = slides.length ? row.ownerDocument.defaultView?.getComputedStyle(row).translate : undefined;
    const offset = Number.parseFloat(translate?.split(" ")[1] ?? "") || 0;
    return { row, own, slides, over: bottom + held + offset - rows.top };
  });
  if (Math.abs(held) < 0.25) rows.live.style.removeProperty("translate");
  else rows.live.style.translate = `0 ${-held}px`;
  for (const { row, own, slides, over } of above) {
    for (const slide of slides) {
      if (watchedGlides.has(slide)) continue;
      watchedGlides.add(slide);
      const done = () => {
        slide.removeEventListener("finish", done);
        slide.removeEventListener("cancel", done);
        refreshPinned(thread);
      };
      slide.addEventListener("finish", done);
      slide.addEventListener("cancel", done);
    }
    if (over > 0.25) {
      // A glide's clip on the row (tailGlide.ts) would win over this one: where the line's held place
      // reaches the row, the pin's clip is its whole clip, so that one ends. Only there: a row the line
      // does not reach keeps the clip a glide set against a row gliding under it (rows that came over
      // the pinned line glide among themselves).
      dropClipGlides(own);
      row.style.clipPath = `inset(-4096px -4096px ${Math.ceil(over)}px -4096px)`;
    } else row.style.removeProperty("clip-path");
  }
}

/// The live line `thread` holds pinned now, if any: its translate is the pin's while it is held, so
/// a motion's settle (VirtualTranscript.tsx `settleMotion`) leaves it on. O(1).
/// Whether drawing the pin can move `row` on its own (its inline translate): the live row and the rows
/// read over it. Any other row moves only with the thread. O(1).
export function pinMovesRow(thread: HTMLElement | null, row: Element): boolean {
  const rows = thread ? pinned.get(thread) : undefined;
  return rows !== undefined && (rows.live === row || rows.listed.has(row));
}

export function pinnedLiveRow(thread: HTMLElement | null): HTMLElement | undefined {
  return thread ? pinned.get(thread)?.live : undefined;
}

/// A placement pass started or retargeted tail glides after taking the pin: update its clips before paint.
/// `geometry`: a size observer can settle DOM heights before another placement takes the pin. Rebuild
/// only the span its held position reaches, plus the first clear predecessor; chase frames keep using
/// that cache without layout reads. Retain the pin's cap and held offset, so this refresh moves no line.
export function refreshPinned(thread: HTMLElement | null, geometry = false): void {
  if (!thread) return;
  const rows = pinned.get(thread);
  if (!rows) return;
  if (!geometry) {
    drawPinned(thread, threadY(thread));
    return;
  }
  const previous = rows.above;
  // Heights the observer just settled are the page's before the placement holds them.
  rows.placed = undefined;
  rows.top = rows.live.offsetTop;
  rows.above = [];
  rows.listed = new Set();
  stepUp(rows, rows.live.previousElementSibling);
  rows.first = rows.next;
  rows.firstBottom = rows.nextBottom;
  drawPinRows(thread, rows, rows.held ? rows.x : threadY(thread));
  // Rows no longer reached by the pin release their old clip in this same refresh.
  for (const { row } of previous) if (!rows.listed.has(row)) row.style.removeProperty("clip-path");
}

/// The placement pass begins: what the pin holds the line back by now is what the reader sees. A
/// line let go in this pass carries that, never the rise this pass's chase notes before the pin
/// is let go (the pass's glide already starts the line from that: counted twice, the line jumped
/// 105 px when a steer prompt came over it in turn-transition-jumps steer-tools). O(1).
export function notePinPass(thread: HTMLElement | null): void {
  const rows = thread ? pinned.get(thread) : undefined;
  if (rows) rows.painted = rows.x - rows.cap;
}

/// Pins the live line in `thread` (or unpins it, `pin` false) for this placement pass, which draws it
/// with `refreshPinned` once its tail glides start. Let go while
/// it was held away from the thread's offset, it returns what it was held back by for the pass's glide
/// to start from; `settle` plays it home if no glide takes it (`finish`).
/// Whether `row` plays a translate of its own (a glide, a send's rise, a carry home). O(its own).
function moving(row: HTMLElement): boolean {
  return translating(row).length > 0;
}

function translating(row: HTMLElement): Animation[] {
  return typeof row.getAnimations === "function" ? translatingOf(row.getAnimations()) : [];
}

/// Of the animations on a row, those that play a translate.
function translatingOf(animations: readonly Animation[]): Animation[] {
  return animations.filter((animation) => {
    if (animation.playState === "finished" || animation.playState === "idle") return false;
    return keyframeKinds(animation.effect).translates;
  });
}

/// `hold`: the reader took the view. What the pin draws holds where it is (as the chase and the row
/// glides hold, tailGlide `hold`), never played home under the reader's own scroll; the pin draws on
/// once the view follows again.
/// `placed`: where this placement pass put the rows (`PinPlaced`); without it the page is read.
export function pinLiveLine(
  thread: HTMLElement | null,
  pin: boolean,
  hold = false,
  placed?: PinPlaced,
): PinCarry | undefined {
  if (!thread) return undefined;
  const was = pinned.get(thread);
  if (was && !pin && hold && was.live.isConnected) {
    was.held = true;
    return undefined;
  }
  // The line the pin holds is still the thread's live row: no query for it. O(1).
  const still = pin && was?.live.parentElement === thread && was.live.dataset.rowId === LIVE_THINKING ? was.live : null;
  const found =
    still ?? (pin ? thread.querySelector<HTMLElement>(`:scope > .acpmux-row[data-row-id="${LIVE_THINKING}"]`) : null);
  // A line that plays a translate of its own (a send's rise, a carry home) finishes it first: taken
  // mid-way, the pin's translate would lose to it, or cancelling it would jump the line. The next pass
  // takes it.
  const live = found && (was?.live === found || !moving(found)) ? found : null;
  if (live) {
    const x = threadY(thread);
    const top = boxOf(live, placed).top;
    // A streamed token that leaves the line where it was, under the same row, keeps the pin: its rows
    // read, its translate and clips as drawn. Taken again each pass, every token cleared the line's
    // translate and each clip and the pass wrote them back (two style changes a row), re-read the row
    // over it and queried the thread for the line (bench/transcript-replay.bench.ts, token).
    if (was && was.live === live && was.top === top && sameAbove({ ...was, placed }, live)) {
      // Its attribute is on since it was taken (cleared only with the pin).
      was.held = undefined;
      was.placed = placed;
      return undefined;
    }
    // A row over the line lies under its held place by at most the most the chase holds back.
    const reach = Math.max(Math.abs(x), thread.ownerDocument.defaultView?.innerHeight ?? 0);
    // Taken fresh, the line is drawn where the thread draws it (`cap` the thread's offset): the pin
    // starts from there, never jumping it by the offset the chase is still bringing home (105 px in
    // turn-transition-jumps steer-tools, the line taken again mid-chase after a steer's rise).
    const kept = was?.live === live;
    const cap = kept ? was.cap : Math.max(0, x);
    const rows: Pinned = {
      live,
      above: [],
      listed: new Set(),
      next: null,
      nextBottom: 0,
      nextHeight: 0,
      reach,
      top,
      x: kept ? was.x : x,
      cap,
      first: null,
      firstBottom: 0,
      placed,
    };
    stepUp(rows, live.previousElementSibling);
    rows.first = rows.next;
    rows.firstBottom = rows.nextBottom;
    // The old pin's translate and clips are cleared only after the row over the line is read: neither
    // moves a row's layout box, but cleared first they dirtied style and `stepUp` forced a style and
    // layout pass of its own, the fourth or fifth in a streamed frame of 16 orchestrator children
    // (bench/orchestrator-16.bench.ts ORCH_LAYOUT=1, 101 forced, 9.6 ms/s).
    if (was) clear(was);
    pinned.set(thread, rows);
    thread.setAttribute(PIN_LIVE_ATTR, "");
    // Not drawn here: the placement pass draws it once, after its tail glides start (`refreshPinned`),
    // at this same offset (the glides move rows, never the thread, and skip the pinned line). Drawn here
    // too, each streamed token read every animation in the thread twice (`playingOn`): 0.24 ms a token
    // in a chat of short turns, which mounts twice the rows (bench/transcript-replay.bench.ts PAIRED=1).
    return undefined;
  }
  if (!was) return undefined;
  pinned.delete(thread);
  thread.removeAttribute(PIN_LIVE_ATTR);
  clear(was);
  const held = was.painted ?? was.x - was.cap;
  if (!was.live.isConnected || Math.abs(held) < 0.5) return undefined;
  // Drawn `held` short of where the thread draws it now (its layout place when the cap is 0).
  return { id: LIVE_THINKING, y: held, used: false };
}

/// Plays a line let go and not taken by a glide home from where it was held, on `step`. With Reduce
/// Motion (or motion off) the line stays at its layout place, where the glide would have ended.
export function finishCarry(
  thread: HTMLElement | null,
  carry: PinCarry | undefined,
  step: (px: number) => { ms: number; easing: string },
): void {
  const doc = thread?.ownerDocument;
  if (!thread || !carry || carry.used || isPageHidden(doc)) return;
  const row = thread.querySelector<HTMLElement>(`:scope > .acpmux-row[data-row-id="${carry.id}"]`);
  if (!row || typeof row.animate !== "function") return;
  if (motionMode(doc, row) !== "full") return;
  const { ms, easing } = step(carry.y);
  if (!(ms > 0)) return;
  const timed = { duration: ms, easing };
  const started: Animation[] = [row.animate([{ translate: `0 ${-carry.y}px` }, { translate: "0 0" }], timed)];
  // Played home from up over the rows above it, each of them is clipped where the line's drawn top
  // passes, on the same clock: the overlap is `bottom - top + offset`, linear in the line's offset, so
  // the clip's two keyframes match it on every frame (a negative inset clips nothing).
  if (carry.y > 0) {
    const top = row.offsetTop;
    for (const { row: above, bottom } of rowsAbove(row, carry.y)) {
      const from = bottom - top + carry.y;
      if (from <= 0.25 || typeof above.animate !== "function") continue;
      started.push(
        above.animate(
          [{ clipPath: clipBottom(Math.ceil(from)) }, { clipPath: clipBottom(Math.floor(bottom - top)) }],
          timed,
        ),
      );
    }
  }
  if (typeof doc?.addEventListener === "function") {
    const pending = new Set<Animation>(started);
    let stopVisibility: (() => void) | undefined;
    const clearVisibility = () => {
      stopVisibility?.();
      stopVisibility = undefined;
    };
    const doneFor = (animation: Animation) => () => {
      pending.delete(animation);
      if (pending.size === 0) clearVisibility();
    };
    for (const animation of started) {
      const done = doneFor(animation);
      animation.addEventListener?.("finish", done);
      animation.addEventListener?.("cancel", done);
      if (animation.finished && typeof animation.finished.then === "function") {
        void animation.finished.then(done, done);
      }
    }
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      clearVisibility();
      const active = Array.from(pending);
      pending.clear();
      for (const animation of active) animation.cancel();
    }, doc);
  }
}

const clipBottom = (px: number) => `inset(-4096px -4096px ${px}px -4096px)`;
