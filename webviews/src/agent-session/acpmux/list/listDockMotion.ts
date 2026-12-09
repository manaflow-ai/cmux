// What moves the anchored list's rows with the bottom stack on a clock that is not the engine's.
// The engine places the rows over the stack's reach in the pass that hears of it, so a stack that
// changes height would move every row of a view that follows in one frame. Two changes ease instead,
// as on the shipped list (VirtualTranscript's dock effect), each with the thread's `translate` alone
// on top of the engine's final layout: no height the engine reads changes, and nothing here writes an offset.
// - The prompt field's growth (composer/fieldGrowth.ts): the field draws from the height it showed to
//   its text's height on its own short motion. The stack is measured as it is once the field lands,
//   once, in the task after the frame the motion starts in, and the rows go home on the field's
//   curve and clock. In that frame they lead by the room on the same curve, a transform with no
//   render: the key's task renders nothing outside the composer (keystroke-renders-only-the-composer.md
//   rule 4; chat-render-pipeline.md stage 7, R6, R11). So the rows rest the same distance over the
//   composer on every frame, and no other frame of the motion measures or renders. A typed edit's growth can start in the field's own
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
  curveAt,
  FIELD_GROWTH_EVENT,
  type FieldGrowthEvent,
  growthLead,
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
export type DockMotion = { resized: () => void; toGrow: () => number; stop: () => void };

/**
 * Watches `dock` for what moves the rows of `view` with it. `measure(toGrow)` measures the stack and
 * draws the list over it before it returns (useListView.ts `useListDock`). `roomAhead(toGrow)`: the
 * room the stack will take once the field has grown `toGrow` px more, against the room drawn, read
 * with no render.
 */
export function watchDockMotion(
  dock: HTMLElement,
  view: HTMLElement,
  measure: (toGrow: number) => void,
  list?: DockMotionView,
  roomAhead?: (toGrow: number) => number,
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
  /// The growth whose room the list has yet to take, and its timer (`grew`).
  let taking: { timer: ReturnType<typeof setTimeout>; take: () => void; lead?: Animation } | undefined;
  /// Takes a growth's room now: one that is pending when another starts, the stack resizes for
  /// another reason, or the list stops.
  const takeNow = () => {
    const pending = taking;
    if (!pending) return;
    clearTimeout(pending.timer);
    pending.take();
  };
  let waited = 0;
  const resized = () => {
    // A growth's room is still to take: its take measures the stack as it is then.
    if (taking) return;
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
    takeNow();
    growth = { field: target, to: detail.to };
    const options = {
      duration: detail.duration,
      easing: detail.progress ? "linear" : detail.easing,
      composite: "add",
    } as const;
    // perf-hot: the key's task (the field's observer, the round after the edit's layout). Budget: two
    // rects and one animation, no render (chat-render-pipeline.md stage 7, R11). The list rendering
    // the room here cost 30 to 50 ms a key on a 4x throttled Chromium, in the frame the growth starts
    // in (composer-shift-enter-load.test.ts SHIFT_ENTER_CPU_PROFILE).
    queueMicrotask(() => {
      const rows = thread();
      if (!rows || growth?.field !== target) return;
      // Where the field starts: its progress when the list takes the room is read against it.
      const from = target.getBoundingClientRect().height;
      // Followed, the room moves the rows by what it grows. The rows lead by that on the field's
      // curve and clock, a transform with no layout, until the list draws the room. Scrolled up the
      // room stays as it was (listStackRoom.ts): no row moves, so none leads.
      const ahead = roomAhead && list?.follows() ? roomAhead(toGrow()) : 0;
      // The growth's clock, kept: by the take the field may move on in an animation of its own on the
      // same clock (fieldGrowth.ts), and this one reads no start time. A move with none waits for its
      // next frame and draws the rows where it starts, a line off the field (transcript-composer-grow-anchor).
      const start = detail.animation.startTime;
      let lead: Animation | undefined;
      if (Math.abs(ahead) >= 0.5 && typeof rows.animate === "function") {
        lead = rows.animate(growthLead(detail, ahead), options);
        if (start !== null) lead.startTime = start;
      }
      // The list takes the room in one render after the frame the growth starts in, never in the
      // key's task (keystroke-renders-only-the-composer.md rule 4, cmux#45791).
      const take = () => {
        taking = undefined;
        if (!rows.isConnected) {
          lead?.cancel();
          return measure(toGrow());
        }
        // A rise the reader holds goes into the offset first, so the next one starts from rows at rest.
        release(false);
        const top = drawnAt(rows);
        const before = top();
        // How far the growth has come on its curve: the rows go home over what is left of it. Read on
        // the clock the lead ran on and the move runs on; the field's box can still show its first
        // frame (fieldGrowth.ts holdFirstFrame) when a late task takes the room, and a move scaled to
        // that box drew the rows 3 px off the field in the next frame (transcript-composer-grow-anchor).
        const at = detail.animation.startTime ?? start;
        const now = target.getBoundingClientRect().height;
        const span = detail.to - from;
        const done =
          curveAt(detail, at, target.ownerDocument) ??
          (Math.abs(span) < 0.5 ? 1 : Math.min(1, Math.max(0, (now - from) / span)));
        lead?.cancel();
        rise?.cancel();
        rise = undefined;
        measure(toGrow());
        // Where the rows lie against where they were drawn: they start there and go home.
        const delta = before - top();
        if (Math.abs(delta) < 0.5 || done >= 1 || typeof rows.animate !== "function") return;
        // Keyframes over the whole curve that reach `delta` at the progress the clock shows now.
        const move = rows.animate(growthTranslate(detail, delta / (1 - done)), options);
        if (at !== null) move.startTime = at;
        rise = move;
        move.addEventListener("finish", () => {
          if (rise === move) rise = undefined;
        });
      };
      taking = { timer: setTimeout(take, 0), take, lead };
    });
  };
  dock.addEventListener(FIELD_GROWTH_EVENT, grew);
  return {
    resized,
    toGrow,
    stop: () => {
      dock.removeEventListener(FIELD_GROWTH_EVENT, grew);
      view.removeEventListener("wheel", wheeled, { capture: true });
      view.removeEventListener("scroll", scrolled);
      clearTimeout(held?.timer);
      held = undefined;
      if (waited) cancelAnimationFrame(waited);
      if (taking) clearTimeout(taking.timer);
      taking?.lead?.cancel();
      taking = undefined;
      rise?.cancel();
      growth = undefined;
    },
  };
}
