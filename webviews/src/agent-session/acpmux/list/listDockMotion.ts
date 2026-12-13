// What moves the anchored list's rows with the bottom stack on a clock that is not the engine's.
// The engine places the rows over the stack's reach in the pass that hears of it, so a stack that
// changes height would move every row of a view that follows in one frame. Two changes ease instead,
// as on the shipped list (VirtualTranscript's dock effect), each with the thread's `translate` alone
// on top of the engine's final layout: no height the engine reads changes, and nothing here writes an offset.
// - The prompt field's growth (composer/fieldGrowth.ts): the field draws from the height it showed to
//   its text's height on its own short motion. The stack is measured as it is once the field lands,
//   once, as the motion starts, and the rows start where they were drawn and go home on the field's
//   curve and clock. So the rows rest the same distance over the composer on every frame, and no
//   frame of the motion measures or renders again. A view that follows its latest row and overflows
//   renders nothing in the key's frame (chat-render-pipeline.md stage 7): its rows ride the field's
//   curve up by the growth on `translate` (the compositor), and the room takes the end height once,
//   in the idle lane after the field lands, or at once when anything else moves (`takeRoom`).
//   Under load the render in the key's frame cost the growth its frames (Leo, 2026-12-08: "the
//   composer growing animation loses frames under load"). A typed edit's growth can start in the field's own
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
  type FieldGrowthDetail,
  type FieldGrowthEvent,
  growthPendingIn,
  growthTranslate,
  shiftTranslate,
} from "../composer/fieldGrowthEvent";
import { deferFieldGrowth } from "../composer/fieldGrowthFrame";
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
  let growth: { field: HTMLElement; to: number } | undefined;
  /// The rows' move with the field.
  let rise: Animation | undefined;
  /// The rise the reader's wheel holds, and its timer and listener.
  /// `over`: a rise held before its room was taken (`deferred`), whose room went under it since; played
  /// on, it goes on laid over by that much, so it lands on the room as an undeferred rise does.
  let held: { move: Animation; timer: ReturnType<typeof setTimeout> | undefined; over?: number } | undefined;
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
    if (home) {
      const effect = hold.move.effect;
      if (hold.over !== undefined && riseKeys && effect instanceof KeyframeEffect) {
        effect.setKeyframes(shiftTranslate(riseKeys, hold.over));
        effect.updateTiming({ fill: "none" });
      }
      return hold.move.play();
    }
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
    // A rise whose room waits for the field (`deferred`) is held as drawn: taking the room now would
    // redraw the rows' move in the wheel's frame. Its room goes under it once the field lands, the view
    // off the latest row (`takeRoom`). Else the room first: a held rise is one whose room is taken, so
    // what it drew can go into the offset.
    if (!(deferred && rise?.playState === "running")) takeRoom();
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
  let waited = 0;
  /// Growth events heard, so a wait for one knows whether it came.
  let growths = 0;
  /// A growth whose field still moves; a landed one (its room still deferred) claims no new edit.
  const growthMoving = () => !!growth && growth.field.isConnected && growth.field.getAnimations().length > 0;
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
    const rows = thread();
    const own = ownClockMoved();
    // The field's own frames while its room waits for it to land (`deferred`): the rows ride it, and
    // nothing renders. Anything else that moved, or a field that landed elsewhere, takes the room now.
    if (deferred && growth && !own && !asksFolding()) {
      if (growth.field.getAnimations().length > 0) return;
      // perf-hot: no render in the growth's last frame composer-field-growth. The field landed where its
      // growth went, and the rise (fill forwards) draws the rows where the room puts them: taking the
      // room here rendered the transcript twice in the field's last frame (6 of 6 keys under load,
      // composer-shift-enter-load.test.ts). It waits for the idle lane, as the rise's finish does
      // (chat-render-pipeline.md R11: work the frame does not show), or for whatever measures first.
      if (growth.field.isConnected && Math.abs(growth.field.getBoundingClientRect().height - growth.to) < 0.5) {
        const move = rise;
        pageLanes().idle(roomKey, () => {
          if (rise === move && deferred) takeRoom();
        });
        return;
      }
    }
    // The field changed height with no motion of its own while its room waited (an edit whose growth
    // played no motion): the rows move with it in the same frame, as the field did, not on a glide.
    const snapped =
      deferred && growth && !own && !growthMoving() && growth.field.isConnected
        ? Math.abs(growth.to - growth.field.getBoundingClientRect().height)
        : 0;
    takeRoom(snapped);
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
  let deferred: { detail: FieldGrowthDetail; from: number } | undefined;
  /// The rise's keyframes from `start` px to `end` px on the growth's curve.
  const riseFrames = (detail: FieldGrowthDetail, start: number, end: number): Keyframe[] =>
    (detail.progress ?? [0, 1]).map((value) => ({ translate: `0 ${start + (end - start) * value}px` }));
  /// The keyframes `rise` plays, so a room taken mid-growth replays them laid over (`takeRoom`).
  let riseKeys: Keyframe[] | undefined;
  const playRise = (rows: HTMLElement, detail: FieldGrowthDetail, frames: Keyframe[], fill: FillMode) => {
    const move = rows.animate(frames, {
      duration: detail.duration,
      easing: detail.progress ? "linear" : detail.easing,
      composite: "add",
      fill,
    });
    if (detail.animation.startTime !== null) move.startTime = detail.animation.startTime;
    rise = move;
    riseKeys = frames;
    move.addEventListener("finish", () => {
      if (rise !== move) return;
      if (!deferred) {
        rise = undefined;
        return;
      }
      // The landed rows draw where the room puts them, so taking it shows nothing new: it waits for the
      // idle lane (chat-render-pipeline.md R11, work the frame does not show), out of the field's last
      // frame. Anything that measures first (a key, a resize, the wheel) takes it then.
      pageLanes().idle(roomKey, () => {
        if (rise === move && deferred) takeRoom();
      });
    });
    return move;
  };
  /// The room takes the field's height now, in one render: the rows' rise is dropped in the same task, so
  /// the frame draws them where the rise left them. A growth still moving goes on on its own curve from
  /// where the rows are drawn (as an undeferred growth plays).
  /// `snapped`: px the field moved with no motion since its growth landed; a move of the rows by just
  /// that much is drawn at once, with the field.
  function takeRoom(snapped = 0) {
    const growing = deferred;
    if (!growing) return;
    deferred = undefined;
    const rows = thread();
    if (!rows) return measure(toGrow());
    if (held && rise === held.move) {
      // The reader holds the rise up in the chat: the room goes in under the rows, which stay where drawn.
      measure(toGrow());
      held.over = growing.detail.to - growing.from;
      return;
    }
    const top = drawnAt(rows);
    const before = top();
    const riding = rise;
    const keys = riseKeys;
    // The room is taken under the rise as drawn, so what the render moved is the room's alone.
    measure(toGrow());
    if (riding && rise === riding && keys && riding.playState === "running" && growth) {
      // Mid-growth (a wheel, a resize): the same rise on the same clock, laid over by the room, draws
      // the rows where they were in this frame and goes on with the field, so the wheel's hold pauses
      // rows that never jumped.
      const delta = before - top();
      riding.cancel();
      playRise(rows, growing.detail, shiftTranslate(keys, delta), "none");
      return;
    }
    if (rise === riding) {
      riding?.cancel();
      rise = undefined;
    }
    const delta = before - top();
    if (Math.abs(delta) < 0.5 || typeof rows.animate !== "function") return;
    if (growth && growth.field.getAnimations().length > 0) {
      playRise(rows, growing.detail, growthTranslate(growing.detail, delta), "none");
      return;
    }
    // Landed: the rise drew the rows where the room puts them, so this moves nothing; a stack that read
    // otherwise (a row that came meanwhile) glides the rest on the fold's clock.
    if (snapped >= 0.5 && Math.abs(Math.abs(delta) - snapped) < 1) return;
    playRoomGiven(rows, -delta);
  }
  const freeze = () => {
    takeRoom();
    const rows = thread();
    const move = rise;
    const before = rows ? drawnY(rows) : 0;
    release(false);
    if (!move || rise !== move) return;
    move.cancel();
    rise = undefined;
    if (rows) list?.moveBy(drawnY(rows) - before);
  };
  /// Whether the room this growth makes moves the rows up by exactly `rise` px, so the rows can ride
  /// that far on the compositor and the room wait for the field to land: the view follows its latest
  /// row, overflows already (taking the room scrolls it to the end by as much), and the stack stays
  /// inside the view. Else the room is taken at once (the rows' move read off the render).
  const riseFirst = (rise: number) => {
    if (!list?.follows() || Math.abs(rise) < 0.5) return false;
    // A sent turn's floor takes the stack's change, not the scroll: a rise would draw the rows down (or
    // up) and the room would bring them back as it lands, the follow reversing (chat-flow-shift-budget
    // `clear draft`). The render then reads the rows' real move, which is none.
    if ((list.floor?.() ?? 0) > 0) return false;
    if (view.scrollHeight - view.clientHeight - view.scrollTop > 1) return false;
    if (view.scrollHeight - view.clientHeight < Math.abs(rise) + 1) return false;
    const stack = dock.getBoundingClientRect();
    const box = view.getBoundingClientRect();
    return stack.height > 0 && stack.top - rise >= box.top && stack.top < box.bottom;
  };
  const growthFrames = deferFieldGrowth(({ target, detail }) => {
    const rows = thread();
    if (!rows || growth?.field !== target) return;
    // A rise the reader holds goes into the offset first, so the next one starts from rows at rest.
    release(false);
    const top = drawnAt(rows);
    const before = top();
    // perf-hot: no render in the key's frame composer-field-growth. The room under the rows takes the
    // field's end height once, as the field lands, not in the frame the key draws: the rows ride the
    // field's curve up to where that room puts them on the compositor meanwhile, so every frame of
    // the growth draws them where the room-first render did (chat-render-pipeline.md stage 7: a key
    // renders nothing in the transcript; R6: the move on `translate`, one clock). The render was
    // about 23 ms of the key's frame at a 4x throttle (composer-shift-enter-load.test.ts).
    const start = deferred?.from ?? detail.from;
    const whole = detail.to - start;
    // A retarget of a growth whose room is still to take rides on from where the rows are drawn.
    if (typeof rows.animate === "function" && (!rise || deferred) && riseFirst(whole)) {
      const drawn = rise ? before - (rise.cancel(), top()) : 0;
      rise = undefined;
      deferred = { detail, from: start };
      playRise(rows, detail, riseFrames(detail, drawn, -whole), "forwards");
      return;
    }
    // Else as it always played: the room takes the end height now and the rows go home from where
    // they are drawn.
    takeRoom();
    const from = top();
    const span = detail.to - start;
    const now = target.getBoundingClientRect().height;
    const done = Math.abs(span) < 0.5 ? 1 : Math.min(1, Math.max(0, (now - start) / span));
    rise?.cancel();
    rise = undefined;
    measure(toGrow());
    const delta = from - top();
    if (Math.abs(delta) < 0.5 || done >= 1 || typeof rows.animate !== "function") return;
    // The field's animation has already advanced while transcript work waited past paint. Scale the
    // remaining row move so it keeps the field's original clock instead of replaying from its start.
    playRise(rows, detail, growthTranslate(detail, delta / (1 - done)), "none");
  }, resized);
  const grew = (event: Event) => {
    const { detail, target } = event as FieldGrowthEvent;
    if (!(target instanceof HTMLElement)) return;
    // A send cleared the prompt: nothing here claims its shrink, so the field lands at once, and the
    // lines it gives back stay under the rows for the prompt's row (listStackRoom.ts `cleared`).
    if (detail.outside) return;
    growths++;
    growth = { field: target, to: detail.to };
    // After the edit's own task (the editor's update, the composer's render), before the frame.
    queueMicrotask(() => {
      const rows = thread();
      if (!rows || growth?.field !== target) return;
      // A rise the reader holds goes into the offset first, so the next one starts from rows at rest.
      release(false);
      const top = drawnAt(rows);
      const before = top();
      // perf-hot: no render in the key's frame composer-field-growth. The room under the rows takes the
      // field's end height once, as the field lands, not in the frame the key draws: the rows ride the
      // field's curve up to where that room puts them on the compositor meanwhile, so every frame of
      // the growth draws them where the room-first render did (chat-render-pipeline.md stage 7: a key
      // renders nothing in the transcript; R6: the move on `translate`, one clock). The render was
      // about 23 ms of the key's frame at a 4x throttle (composer-shift-enter-load.test.ts).
      const start = deferred?.from ?? target.getBoundingClientRect().height;
      const whole = detail.to - start;
      // A retarget of a growth whose room is still to take rides on from where the rows are drawn.
      if (typeof rows.animate === "function" && (!rise || deferred) && riseFirst(whole)) {
        const drawn = rise ? before - (rise.cancel(), top()) : 0;
        rise = undefined;
        deferred = { detail, from: start };
        playRise(rows, detail, riseFrames(detail, drawn, -whole), "forwards");
        return;
      }
      // Else as it always played: the room takes the end height now and the rows go home from where
      // they are drawn. Read as drawn first: a room still waiting goes in under the rows in the same
      // measure, with no rise replayed between (on the last growth's clock, under load it had ended and
      // drew nothing, so the rows started a line off: a 8.6 px bounce on a shrink).
      const from = top();
      if (held) takeRoom();
      else deferred = undefined;
      rise?.cancel();
      rise = undefined;
      measure(toGrow());
      const delta = from - top();
      if (Math.abs(delta) < 0.5 || typeof rows.animate !== "function") return;
      playRise(rows, detail, growthTranslate(detail, delta), "none");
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
