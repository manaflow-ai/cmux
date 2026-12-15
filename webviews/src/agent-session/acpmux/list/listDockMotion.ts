// What moves the anchored list's rows with the bottom stack on a clock that is not the engine's.
// The engine places rows above the stack in one pass. On a field edit the dock observer reads
// the drawn field height and offsets the thread with followFieldHeight. The thread has no
// animation of its own. If a following view overflows, it takes its room in the idle lane once
// the field lands, or when another change needs it. This keeps the key frame free of renders.
// Under load the render in the key's frame cost the growth its frames (Leo, 2026-12-08: "the
//   composer growing animation loses frames under load"). A typed edit's growth can start in the field's own
//   observer, after the stack's observer heard of the field at its text's height: taken then, the
//   rows led the field by a line for one frame (agent-pane-queue-scroll-bottom, "a new line in the
//   composer": a gap of 78.75 px against the 56 px rest gap). The stack's observer leaves a change a
//   growth is still to claim to the growth's event, which comes in the same round.
// The stack's own change of height (an ask that comes or goes, the composer's card with no edit):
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
  type FieldGrowthDetail,
  type FieldGrowthEvent,
  growthPendingIn,
  type FieldFollower,
  followFieldHeight,
} from "../composer/fieldGrowthEvent";
import { pageLanes } from "../schedule";
import { TRAY_GHOST } from "../subagents/trayMotionModel";
import { TRANSCRIPT_ROW } from "../transcriptSelectors";
import { playRoomGiven } from "./useListTailRoom";

/// Each list's own key for its room's idle task.
let roomKeys = 0;

/// How long the view's offset is quiet before a held rise goes into it.
export const HELD_RISE_QUIET_MS = 1200;

/// The list as the stack's motion needs it: whether the view follows the latest row, and the reader's
/// move of `delta` px made for them (listEngine.ts `moveBy`), which returns how far the view went.
/// `floor`: the empty room the list keeps under a sent turn (TanStackTranscript.tsx `sendTopRoom`); the
/// stack's room is taken from it first, so a growth or shrink inside it moves no row.
export type DockMotionView = { follows: () => boolean; moveBy: (delta: number) => number; floor?: () => number };

/// The stack's motion as the measure reads it. `resized`: the stack's observer heard of a resize.
/// `toGrow`: what the prompt field has yet to grow, in px (under 0: to shrink), 0 once it rests.
/// `settle`: a growth whose room waits for the field to land takes it now (before another measure).
export type DockMotion = {
  resized: () => void;
  toGrow: () => number;
  settle: () => void;
  freeze: () => void;
  stop: () => void;
};

/**
 * Watches `dock` for what moves the rows of `view` with it. `measure(toGrow)` measures the stack and
 * draws the list over it before it returns (useListView.ts `useListDock`).
 */
export function watchDockMotion(
  dock: HTMLElement,
  view: HTMLElement,
  measure: (toGrow: number) => void,
  list?: DockMotionView,
): DockMotion {
  const thread = () => view.querySelector<HTMLElement>(":scope > .acpmux-spacer > .acpmux-thread");
  const roomKey = `list:growth-room:${++roomKeys}`;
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
  let growth: { field: HTMLElement; detail: FieldGrowthDetail } | undefined;
  /// The rows' move with the field.
  let rise: FieldFollower | undefined;
  /// The reader's wheel freezes the current transform without stopping the field.
  let held: { move: FieldFollower; timer: ReturnType<typeof setTimeout> | undefined } | undefined;
  /// Ends the hold. `home`: the rise plays on from where it stopped. Else it goes, and what it drew
  /// goes into the offset, so no row moves on screen.
  const release = (home: boolean) => {
    const hold = held;
    if (!hold) return;
    held = undefined;
    clearTimeout(hold.timer);
    view.removeEventListener("scroll", scrolled);
    if (rise !== hold.move) return;
    if (home && growth) return hold.move.update();
    const rows = thread();
    const before = rows?.getBoundingClientRect().top ?? 0;
    hold.move.cancel();
    rise = undefined;
    if (rows && !home) list?.moveBy(rows.getBoundingClientRect().top - before);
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
    // No read or write on the wheel frame. The observer leaves this offset alone until release.
    const move = rise;
    if (!move || !growth) return;
    held = { move, timer: undefined };
    view.addEventListener("scroll", scrolled, { passive: true });
    quietSoon();
  };
  view.addEventListener("wheel", wheeled, { capture: true, passive: true });
  const toGrow = () => {
    if (!growth) return 0;
    if (growth.field.isConnected && growth.field.getAnimations().includes(growth.detail.animation))
      return growth.detail.to - growth.field.getBoundingClientRect().height;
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
  /// Growth events heard, so a wait for one knows whether it came.
  let growths = 0;
  /// A growth whose field still moves; a landed one (its room still deferred) claims no new edit.
  const growthMoving = () =>
    !!growth && growth.field.isConnected && growth.field.getAnimations().includes(growth.detail.animation);
  const resized = () => {
    // An edit's growth is still to start: its event takes this change, on the field's curve. One no
    // growth claims by the next frame is taken then. A growth that already landed (its room waiting
    // for the idle lane) is not this edit's: taken here, the room read the field at its new line's
    // height, the rows glided there, and the growth's event then rode them up by the same line again,
    // a line over the composer until a later glide brought them back (the transcript bounce under
    // load; Leo, 2026-12-12: "the transcript keeps bouncing... esp at high load").
    if (growthPendingIn(dock) && !growthMoving()) {
      if (!waited) {
        const heard = growths;
        waited = requestAnimationFrame(() => {
          waited = 0;
          if (growths === heard) resized();
        });
      }
      return;
    }
    if (!held) rise?.update();
    const rows = thread();
    const own = ownClockMoved();
    // The field's own frames while its room waits for it to land (`deferred`): the rows ride it, and
    // nothing renders. Anything else that moved, or a field that landed elsewhere, takes the room now.
    if (deferred && growth && !own && !asksFolding()) {
      if (growth.field.getAnimations().includes(growth.detail.animation)) return;
      // perf-hot: no render in the growth's last frame composer-field-growth. The field landed where its
      // growth went, and the held transform draws the rows where the room puts them: taking the
      // room here rendered the transcript twice in the field's last frame (6 of 6 keys under load,
      // composer-shift-enter-load.test.ts). It waits for the idle lane, as the field's finish does
      // (chat-render-pipeline.md R11: work the frame does not show), or for whatever measures first.
      if (growth.field.isConnected && Math.abs(growth.field.getBoundingClientRect().height - growth.detail.to) < 0.5) {
        const move = rise;
        pageLanes().idle(roomKey, () => {
          if (rise === move && deferred) takeRoom();
        });
        return;
      }
    }
    // A field that changed height with no motion of its own while its room waited: the room goes in now
    // and the rows move with it in this frame, as the field did. Landing never starts a glide (one clock).
    takeRoom();
    if (!rows || growth || own || asksFolding()) return measure(toGrow());
    const top = drawnAt(rows);
    const before = top();
    measure(0);
    // The rows the room moved start where they were drawn and glide home, one move for all of them.
    // A second change in the glide adds its own move, so the rows never jump.
    playRoomGiven(rows, top() - before);
  };
  /// A growth whose room the list has not taken yet (`riseFirst`): the rows ride `rise` up to where the
  /// room puts them, and the room is taken once, as the field lands (`takeRoom`). `from`: the field's
  /// height as the growth started, so a retarget knows the whole rise.
  let deferred: { from: number } | undefined;
  // Commit the room once. Only a field still in flight can move the rows from here.
  function takeRoom() {
    if (!deferred) return;
    deferred = undefined;
    const rows = thread();
    if (!rows || held) return measure(toGrow());
    const top = drawnAt(rows);
    const before = top();
    rise?.cancel();
    rise = undefined;
    measure(toGrow());
    if (!growth) return;
    const { field, detail } = growth;
    const from = field.getBoundingClientRect().height;
    const delta = before - top();
    if (Math.abs(delta) >= 0.5 && from !== detail.to)
      rise = followFieldHeight(rows, field, { from, to: detail.to }, delta, 0);
  }
  const freeze = () => {
    takeRoom();
    const rows = thread();
    const move = rise;
    const before = rows?.getBoundingClientRect().top ?? 0;
    release(false);
    if (!move || rise !== move) return;
    move.cancel();
    rise = undefined;
    if (rows) list?.moveBy(rows.getBoundingClientRect().top - before);
  };
  /// Whether the room this growth makes moves the rows up by exactly `rise` px, so the rows can ride
  /// that far on the compositor and the room wait for the field to land: the view follows its latest
  /// row, overflows already (taking the room scrolls it to the end by as much), and the stack stays
  /// inside the view. Else the room is taken at once (the rows' move read off the render).
  const riseFirst = (rise: number) => {
    if (!list?.follows() || Math.abs(rise) < 0.5) return false;
    // Room under the latest turn eats the change first, so the room taken moves the rows by less than
    // the field grows, or not at all: a rise of the whole growth drew the rows up with the field and
    // then glided them back down, two motions for one edit (Leo, 2026-12-12: "the layout moves as one,
    // not multiple motions"). The room is taken now instead, and the rows move only by what it moved.
    // A sent turn's floor takes it the same way (chat-flow-shift-budget `clear draft`).
    if ((list.floor?.() ?? 0) > 0.5) return false;
    if (view.scrollHeight - view.clientHeight - view.scrollTop > 1) return false;
    if (view.scrollHeight - view.clientHeight < Math.abs(rise) + 1) return false;
    const stack = dock.getBoundingClientRect();
    const box = view.getBoundingClientRect();
    return stack.height > 0 && stack.top - rise >= box.top && stack.top < box.bottom;
  };
  const grew = (event: Event) => {
    const { detail, target } = event as FieldGrowthEvent;
    if (!(target instanceof HTMLElement)) return;
    // A send cleared the prompt: nothing here claims its shrink, so the field lands at once, and the
    // lines it gives back stay under the rows for the prompt's row (listStackRoom.ts `cleared`).
    if (detail.outside) return;
    growths++;
    growth = { field: target, detail };
    // The last height can round to the preceding one. Finish the handoff even if the dock
    // has no further resize. Ignore callbacks from a superseded growth or an unmounted dock.
    const landed = () => {
      if (growth?.detail === detail) resized();
    };
    detail.animation.addEventListener("finish", landed, { once: true });
    detail.animation.addEventListener("cancel", landed, { once: true });
    // After the edit's own task (the editor's update, the composer's render), before the frame.
    queueMicrotask(() => {
      const rows = thread();
      if (!rows || growth?.detail !== detail) return;
      // A rise the reader holds goes into the offset first, so the next one starts from rows at rest.
      release(false);
      const top = drawnAt(rows);
      const before = top();
      // perf-hot: no render in the key's frame composer-field-growth. The room under the rows takes the
      // field's end height once, as the field lands, not in the frame the key draws: the rows ride the
      // field's curve up to where that room puts them on the compositor meanwhile, so every frame of
      // the growth draws them where the room-first render did (chat-render-pipeline.md stage 7: a key
      // renders nothing in the transcript). The render was
      // about 23 ms of the key's frame at a 4x throttle (composer-shift-enter-load.test.ts).
      const start = deferred?.from ?? detail.from;
      const whole = detail.to - start;
      // A retarget of a growth whose room is still to take rides on from where the rows are drawn.
      if ((!rise || deferred) && riseFirst(whole)) {
        rise?.cancel();
        const drawn = rise ? before - top() : 0;
        deferred = { from: start };
        rise = followFieldHeight(rows, target, detail, drawn, -whole);
        return;
      }
      // Else as it always played: the room takes the end height now and the rows go home from where
      // they are drawn.
      deferred = undefined;
      rise?.cancel();
      rise = undefined;
      measure(toGrow());
      const delta = before - top();
      if (Math.abs(delta) < 0.5) return;
      rise = followFieldHeight(rows, target, detail, delta, 0);
    });
  };
  dock.addEventListener(FIELD_GROWTH_EVENT, grew);
  return {
    resized,
    toGrow,
    settle: () => takeRoom(),
    freeze,
    stop: () => {
      deferred = undefined;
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
