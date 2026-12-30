// Keeps stage overlay jump controls (.acpmux-jump-latest: Jump to latest, Jump up, Needs you)
// locked above the composer hat on the exact same curve and clock as fieldGrowth.ts.
//
// Without this, a composer growth or shrink moves the jump button out of sync with the hat:
// - while scrolled up (immediate room update), `dockSpace` jumps to the end height on frame 0 so
//   a shrink drops the button directly behind the still-tall composer hat and a grow detaches it
//   upward ahead of the hat;
// - while following (`riseFirst` deferred room), `dockSpace` stays at the start height until the
//   idle lane, so the rising composer hat covers the button until idle runs.
//
// Animating CSS `translate` with `composite: "add"` composes independently of `.acpmux-jump-latest`'s
// horizontal centering `transform: translate3d(-50%, 0, 0)` AND preserves `jumpPlace.css`'s underlying
// `translate` clearance (e.g. `middle` hat pill placement), staying entirely on the compositor.
import { type FieldGrowthDetail, growthTranslate, shiftTranslate } from "../composer/fieldGrowthEvent";

const DEFAULT_PROGRESS: readonly number[] = [0, 1];

function riseFrames(detail: FieldGrowthDetail, start: number, end: number): Keyframe[] {
  const progress = detail.progress ?? DEFAULT_PROGRESS;
  const out: Keyframe[] = [];
  for (let i = 0; i < progress.length; i += 1) {
    out.push({ translate: `0 ${start + (end - start) * progress[i]!}px` });
  }
  return out;
}

type JumpMove = {
  move: Animation;
  keys: Keyframe[];
  fill: FillMode;
};

export type JumpDockRide = {
  rideDeferred: (detail: FieldGrowthDetail, whole: number) => void;
  capture: () => Map<HTMLElement, number>;
  followCaptured: (before: Map<HTMLElement, number>, detail: FieldGrowthDetail) => void;
  settleDeferred: (measure: () => void, detail: FieldGrowthDetail | undefined, stillGrowing: boolean) => void;
  cancel: () => void;
};

export function createJumpDockRide(getView: () => HTMLElement | null): JumpDockRide {
  const active = new Map<HTMLElement, JumpMove>();

  const buttons = (): HTMLElement[] => {
    const stage = getView()?.parentElement;
    if (!stage) return [];
    const found = stage.querySelectorAll<HTMLElement>(":scope > .acpmux-jump-latest");
    return found.length > 0 ? Array.from(found) : [];
  };

  const play = (button: HTMLElement, detail: FieldGrowthDetail, frames: Keyframe[], fill: FillMode) => {
    const move = button.animate(frames, {
      duration: detail.duration,
      easing: detail.progress ? "linear" : detail.easing,
      composite: "add",
      fill,
    });
    if (detail.animation.startTime !== null) move.startTime = detail.animation.startTime;
    const entry: JumpMove = { move, keys: frames, fill };
    active.set(button, entry);
    const clear = () => {
      if (active.get(button)?.move === move) active.delete(button);
    };
    if (fill === "none") move.addEventListener("finish", clear, { once: true });
    move.addEventListener("cancel", clear, { once: true });
    return move;
  };

  const cancel = () => {
    if (active.size === 0) return;
    const entries = Array.from(active.values());
    active.clear();
    for (const entry of entries) entry.move.cancel();
  };

  const rideDeferred = (detail: FieldGrowthDetail, whole: number) => {
    const list = buttons();
    if (list.length === 0) return;
    if (Math.abs(whole) < 0.5 && active.size === 0) return;
    for (const button of list) {
      if (typeof button.animate !== "function") continue;
      const prev = active.get(button);
      let drawn = 0;
      if (prev) {
        const beforeTop = button.getBoundingClientRect().top;
        prev.move.cancel();
        active.delete(button);
        drawn = beforeTop - button.getBoundingClientRect().top;
      }
      play(button, detail, riseFrames(detail, drawn, -whole), "forwards");
    }
  };

  const capture = () => {
    const before = new Map<HTMLElement, number>();
    for (const button of buttons()) {
      before.set(button, button.getBoundingClientRect().top);
    }
    cancel();
    return before;
  };

  const followCaptured = (before: Map<HTMLElement, number>, detail: FieldGrowthDetail) => {
    for (const [button, beforeTop] of before) {
      if (!button.isConnected || typeof button.animate !== "function") continue;
      const delta = beforeTop - button.getBoundingClientRect().top;
      if (Math.abs(delta) < 0.5) continue;
      play(button, detail, growthTranslate(detail, delta), "none");
    }
  };

  const settleDeferred = (measure: () => void, detail: FieldGrowthDetail | undefined, stillGrowing: boolean) => {
    if (active.size === 0) {
      measure();
      return;
    }
    const entries = Array.from(active.entries());
    const beforeTops = new Map<HTMLElement, number>();
    for (const [button] of entries) {
      if (button.isConnected) beforeTops.set(button, button.getBoundingClientRect().top);
    }
    measure();
    for (const [button, entry] of entries) {
      const current = active.get(button);
      if (current !== entry) continue;
      if (!button.isConnected) {
        entry.move.cancel();
        active.delete(button);
        continue;
      }
      if (stillGrowing && detail && entry.move.playState === "running" && typeof button.animate === "function") {
        const beforeTop = beforeTops.get(button);
        const shift = beforeTop !== undefined ? beforeTop - button.getBoundingClientRect().top : 0;
        entry.move.cancel();
        active.delete(button);
        play(button, detail, shiftTranslate(entry.keys, shift), "none");
        continue;
      }
      entry.move.cancel();
      active.delete(button);
    }
  };

  return { rideDeferred, capture, followCaptured, settleDeferred, cancel };
}
