// What moves the anchored list's rows with the bottom stack on a clock that is not the engine's.
// The engine places the rows over the stack's reach in the pass that hears of it, so a stack that
// changes height would move every row of a view that follows in one frame. Two changes ease instead,
// as on the shipped list (VirtualTranscript's dock effect), each with the thread's `translate` alone
// on top of the engine's final layout: no height the engine reads changes, and nothing here writes an offset.
// - The prompt field's growth (composer/fieldGrowth.ts): the field draws from the height it showed to
//   its text's height on its own short motion. The stack is measured as it is once the field lands,
//   once, as the motion starts, and the rows start where they were drawn and go home on the field's
//   curve and clock. So the rows rest the same distance over the composer on every frame, and no
//   frame of the motion measures or renders again. A typed edit's growth can start in the field's own
//   observer, after the stack's observer heard of the field at its text's height: taken then, the
//   rows led the field by a line for one frame (agent-pane-queue-scroll-bottom, "a new line in the
//   composer": a gap of 78.75 px against the 56 px rest gap). The stack's observer leaves a change a
//   growth is still to claim to the growth's event, which comes in the same round.
// - The stack's own change of height (an ask that comes or goes, the composer's card with no edit):
//   the room takes the new height at once, and the rows glide home on the fold's clock.
// The running tray, the queue and an ask that folds move on clocks of their own, frame by frame: the
// room takes each frame's height and the rows ride with it, with no glide on top.
//
// The reader's wheel up wins over the rise: the rows stop where they are drawn (the rise is held, not
// played on under their scroll), as the shipped list's `freezeGrowthRise` holds them on its chase.
// Back at the latest row the rise plays on and the rows go home. Left up in the chat, what the rise
// had yet to draw goes into the offset once the scroll is quiet: a write that moves nothing on screen.
// Scrolled up, the room stays as it was (listStackRoom.ts), so no row moved and nothing plays.

import {
  FIELD_GROWTH_EVENT,
  type FieldGrowthEvent,
  growthPendingIn,
  growthTranslate,
} from "../composer/fieldGrowthEvent";
import { TRAY_GHOST } from "../subagents/trayMotionModel";
import { TRANSCRIPT_ROW } from "../transcriptSelectors";
import { playRoomGiven } from "./useListTailRoom";

/// How long the view's offset is quiet before a held rise goes into it.
export const HELD_RISE_QUIET_MS = 1200;

/// The list as the stack's motion needs it: whether the view follows the latest row, and the reader's
/// move of `delta` px made for them (listEngine.ts `moveBy`), which returns how far the view went.
export type DockMotionView = { follows: () => boolean; moveBy: (delta: number) => number };

/// The stack's motion as the measure reads it. `resized`: the stack's observer heard of a resize.
/// `toGrow`: what the prompt field has yet to grow, in px (under 0: to shrink), 0 once it rests.
/// `land`: takes a room a growth holds now, whole (true if one was held; it measured).
export type DockMotion = { resized: () => void; toGrow: () => number; land: () => boolean; stop: () => void };

/**
 * Watches `dock` for what moves the rows of `view` with it. `measure(toGrow)` measures the stack and
 * draws the list over it before it returns (useListView.ts `useListDock`); `measure(toGrow, true)`
 * draws nothing and returns how far the room would move (NaN: no room over the view).
 */
export function watchDockMotion(
  dock: HTMLElement,
  view: HTMLElement,
  measure: (toGrow: number, dry?: boolean) => number,
  list?: DockMotionView,
): DockMotion {
  const thread = () => view.querySelector<HTMLElement>(":scope > .acpmux-spacer > .acpmux-thread");
  /// Reads where the rows are drawn: the top of the last row drawn, the one the room under the rows
  /// moves. The thread's own box moves with each height read over the view too (a row that mounts
  /// there in the same pass, drawn taller than its estimate), and no row in view moves by that.
  const drawnAt = (rows: HTMLElement) => {
    const all = rows.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW);
    const mark = all[all.length - 1] ?? rows;
    let last = 0;
    // A row that went in the pass tells no move: the rows land with no glide.
    return () => (mark.isConnected ? (last = mark.getBoundingClientRect().top) : last);
  };
  /// The field whose growth plays, and the height it lands on.
  let growth: { field: HTMLElement; to: number } | undefined;
  /// The rows' move with the field.
  let rise: Animation | undefined;
  /// The rise the reader's wheel holds, and its timer and listener.
  let held: { move: Animation; timer: ReturnType<typeof setTimeout> | undefined } | undefined;
  /// How far the thread is drawn from its layout, in px (the moves on it, composed).
  const drawnY = (rows: HTMLElement) => {
    const value = getComputedStyle(rows).translate;
    return value && value !== "none" ? Number.parseFloat(value.split(" ")[1] ?? "") || 0 : 0;
  };
  /// Ends the hold. `home`: the rise plays on from where it stopped. Else it goes, and what it drew
  /// goes into the offset, so no row moves on screen.
  const release = (home: boolean) => {
    const hold = held;
    if (!hold) return;
    held = undefined;
    clearTimeout(hold.timer);
    view.removeEventListener("scroll", scrolled);
    if (rise !== hold.move) return;
    if (home) return hold.move.play();
    const rows = thread();
    const before = rows ? drawnY(rows) : 0;
    hold.move.cancel();
    rise = undefined;
    if (rows) list?.moveBy(drawnY(rows) - before);
  };
  const quietSoon = () => {
    if (!held) return;
    clearTimeout(held.timer);
    held.timer = setTimeout(() => release(list?.follows() === true), HELD_RISE_QUIET_MS);
  };
  /// The view's offset moved under a held rise: back at the latest row the rows go home.
  function scrolled() {
    // At the end by the scroller's own measure too: this event can come before the list hears it.
    const atEnd = view.scrollHeight - view.clientHeight - view.scrollTop < 2;
    if (atEnd && list?.follows()) release(true);
    else quietSoon();
  }
  /// The reader's wheel up while the rows rise with the field: the rise stops where it is drawn.
  const wheeled = (event: WheelEvent) => {
    if (!list || event.deltaY >= 0 || event.ctrlKey) return;
    land();
    if (held) return quietSoon();
    const move = rise;
    if (!move || move.playState !== "running") return;
    // A pause alone takes at the next frame, a frame of the rise later than the rows are drawn: the
    // time it shows now, set again, takes at once.
    const at = move.currentTime;
    move.pause();
    if (at !== null) move.currentTime = at;
    held = { move, timer: undefined };
    view.addEventListener("scroll", scrolled, { passive: true });
    quietSoon();
  };
  view.addEventListener("wheel", wheeled, { capture: true, passive: true });
  // A growth's room, held off the motion's frames. Taking it at once was a whole render of the list
  // (`measure` flushes the stack's state) in the field's own observer, the motion's first frame: under
  // load the motion lost its first frames to it. Leo, 2026-12-08: "also shift entering in the composer
  // the composer growing animation loses frames under load". A composer key renders no transcript
  // (docs/design/chat-render-pipeline.md, stage 7), and work over a frame's budget defers the part the
  // frame does not show (R11): the room changes no pixel while the rows are drawn where it puts them.
  // So, following the latest row, the rows are drawn there on the field's curve and clock (a translate
  // on the thread, one per growth, added up), and the room is taken once the field rests, in a task of
  // its own: one render, where nothing moves, and the rows land where they are drawn.
  let holds: Animation[] = [];
  /// The room the holds draw, in px from the room last taken.
  let heldRoom = 0;
  let landing: ReturnType<typeof setTimeout> | undefined;
  const land = (): boolean => {
    if (!holds.length) return false;
    clearTimeout(landing);
    landing = undefined;
    const rows = thread();
    const top = rows ? drawnAt(rows) : undefined;
    const before = top?.();
    for (const move of holds) move.cancel();
    holds = [];
    heldRoom = 0;
    measure(toGrow());
    if (!rows || !top || before === undefined) return true;
    // Taken early (the reader's wheel, the view resized) or with a change the hold did not draw: the
    // rows start where they showed. Following, they glide home; left up in the chat, the offset takes it.
    const off = top() - before;
    if (Math.abs(off) < 0.5) return true;
    if (list && !list.follows()) list.moveBy(off);
    else playRoomGiven(rows, off);
    return true;
  };
  /// Holds the room `detail`'s growth takes: false where the rows could not be drawn there (the view
  /// does not follow, or has too little to scroll for the room to move every row by it).
  const hold = (rows: HTMLElement, detail: FieldGrowthEvent["detail"]): boolean => {
    if (!list?.follows() || !(detail.duration > 0) || typeof rows.animate !== "function") return false;
    const room = measure(toGrow(), true);
    if (!Number.isFinite(room)) return false;
    if (view.scrollHeight - view.clientHeight < Math.max(1, -room)) return false;
    const more = room - heldRoom;
    if (Math.abs(more) < 0.5) return holds.length > 0;
    const move = rows.animate(
      (detail.progress ?? [0, 1]).map((value) => ({ translate: `0 ${-more * value}px` })),
      {
        duration: detail.duration,
        easing: detail.progress ? "linear" : detail.easing,
        composite: "add",
        fill: "forwards",
      },
    );
    if (detail.animation.startTime !== null) move.startTime = detail.animation.startTime;
    holds.push(move);
    heldRoom = room;
    clearTimeout(landing);
    landing = undefined;
    move.addEventListener("finish", () => {
      if (!holds.includes(move) || !holds.every((held) => held.playState === "finished")) return;
      clearTimeout(landing);
      landing = setTimeout(land, 0);
    });
    return true;
  };
  const toGrow = () => {
    if (!growth) return 0;
    if (growth.field.isConnected && growth.field.getAnimations().length > 0)
      return growth.to - growth.field.getBoundingClientRect().height;
    const left = !growth.field.isConnected;
    growth = undefined;
    // A rise the reader holds outlives the field's growth: it stays where it is drawn until they are
    // back at the latest row or their scroll is quiet (a fold here moved the rows under their wheel).
    if (held && !left) return 0;
    // A motion cut short (Reduce Motion turned on, the chat left) lands the rows with the field.
    release(false);
    rise?.cancel();
    rise = undefined;
    return 0;
  };
  // The parts that move on clocks of their own, at the heights last drawn.
  const ownClock = () => [
    dock.querySelector(`:scope > .acpmux-running-tray:not(.${TRAY_GHOST})`)?.getBoundingClientRect().height ?? 0,
    dock.querySelector(".acpmux-composer-queue")?.getBoundingClientRect().height ?? 0,
  ];
  let ownClockDrawn = ownClock();
  const ownClockMoved = () => {
    const now = ownClock();
    const moved = now.some((height, part) => Math.abs(height - ownClockDrawn[part]!) >= 0.5);
    ownClockDrawn = now;
    return moved;
  };
  const asksFolding = () => dock.querySelector(":scope > .acpmux-asks-stack [data-fold-clip]") !== null;
  let waited = 0;
  const resized = () => {
    // A held room: the field's own frames resize the stack; the room is taken as the field rests.
    if (holds.length) return;
    // An edit's growth is still to start: its event takes this change, on the field's curve. One no
    // growth claims by the next frame is taken then.
    if (!growth && growthPendingIn(dock)) {
      if (!waited)
        waited = requestAnimationFrame(() => {
          waited = 0;
          if (!growth) resized();
        });
      return;
    }
    const rows = thread();
    const own = ownClockMoved();
    if (!rows || growth || own || asksFolding()) return measure(toGrow());
    const top = drawnAt(rows);
    const before = top();
    measure(0);
    // The rows the room moved start where they were drawn and glide home, one move for all of them.
    // A second change in the glide adds its own move, so the rows never jump.
    playRoomGiven(rows, top() - before);
  };
  const grew = (event: Event) => {
    const { detail, target } = event as FieldGrowthEvent;
    if (!(target instanceof HTMLElement)) return;
    // A send cleared the prompt: nothing here claims its shrink, so the field lands at once, and the
    // lines it gives back stay under the rows for the prompt's row (listStackRoom.ts `cleared`).
    if (detail.outside) return;
    growth = { field: target, to: detail.to };
    // After the edit's own task (the editor's update, the composer's render), before the frame.
    queueMicrotask(() => {
      const rows = thread();
      if (!rows || growth?.field !== target) return;
      // A rise the reader holds goes into the offset first, so the next one starts from rows at rest.
      release(false);
      if (hold(rows, detail)) return;
      land();
      const top = drawnAt(rows);
      const before = top();
      rise?.cancel();
      rise = undefined;
      measure(toGrow());
      // Where the rows lie against where they were drawn: they start there and go home.
      const delta = before - top();
      if (Math.abs(delta) < 0.5 || typeof rows.animate !== "function") return;
      const move = rows.animate(growthTranslate(detail, delta), {
        duration: detail.duration,
        easing: detail.progress ? "linear" : detail.easing,
        composite: "add",
      });
      if (detail.animation.startTime !== null) move.startTime = detail.animation.startTime;
      rise = move;
      move.addEventListener("finish", () => {
        if (rise === move) rise = undefined;
      });
    });
  };
  dock.addEventListener(FIELD_GROWTH_EVENT, grew);
  return {
    resized,
    toGrow,
    land,
    stop: () => {
      clearTimeout(landing);
      for (const move of holds) move.cancel();
      holds = [];
      dock.removeEventListener(FIELD_GROWTH_EVENT, grew);
      view.removeEventListener("wheel", wheeled, { capture: true });
      view.removeEventListener("scroll", scrolled);
      clearTimeout(held?.timer);
      held = undefined;
      if (waited) cancelAnimationFrame(waited);
      rise?.cancel();
      growth = undefined;
    },
  };
}
