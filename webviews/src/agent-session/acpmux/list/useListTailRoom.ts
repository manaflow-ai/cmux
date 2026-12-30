// The motion for the room a running turn's rows gave back (listTailRoom.ts), when it goes from under
// a still view: the engine has placed the rows lower by then, and they ease down from where they were
// drawn, on the fold's clock, as the shipped list's do (VirtualTranscript `giveHeldRoomBack`). Only the
// thread's `translate` moves, on top of the final layout: no height the engine reads changes.

import { useEffect } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { foldMotion, foldMs } from "../conversation/fold";

/// The engine as this file reads it.
type RoomView = { watchRoom(listener: (dropped: number) => void): () => void };

/// Plays the thread from `dropped` px over its place to its place. Nothing with no fold motion on the
/// page (Reduce Motion, motion off, a hidden page, or a DOM with no Web Animations).
export function playRoomGiven(thread: HTMLElement | null, dropped: number): Animation | undefined {
  const doc = thread?.ownerDocument;
  if (!thread || isPageHidden(doc) || Math.abs(dropped) < 0.5 || typeof thread.animate !== "function") return undefined;
  const duration = foldMs(thread);
  if (!(duration > 0)) return undefined;
  const animation = thread.animate([{ translate: `0 ${-dropped}px` }, { translate: "0 0" }], {
    duration,
    easing: foldMotion.easing(thread),
    composite: "add",
  });
  if (typeof doc?.addEventListener === "function") {
    let stopVisibility: (() => void) | undefined;
    const clearVisibility = () => {
      stopVisibility?.();
      stopVisibility = undefined;
      animation.removeEventListener?.("finish", clearVisibility);
      animation.removeEventListener?.("cancel", clearVisibility);
    };
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      clearVisibility();
      animation.cancel();
    }, doc);
    animation.addEventListener?.("finish", clearVisibility);
    animation.addEventListener?.("cancel", clearVisibility);
    if (animation.finished && typeof animation.finished.then === "function") {
      void animation.finished.then(clearVisibility, clearVisibility);
    }
  }
  return animation;
}

export function useListTailRoom(engine: RoomView, thread: React.RefObject<HTMLElement | null>) {
  useEffect(() => {
    const active = new Set<Animation>();
    const unwatch = engine.watchRoom((dropped) => {
      const animation = playRoomGiven(thread.current, dropped);
      if (!animation) return;
      active.add(animation);
      const drop = () => {
        active.delete(animation);
        animation.removeEventListener?.("finish", drop);
        animation.removeEventListener?.("cancel", drop);
      };
      animation.addEventListener?.("finish", drop);
      animation.addEventListener?.("cancel", drop);
      if (animation.finished && typeof animation.finished.then === "function") {
        void animation.finished.then(drop, drop);
      }
    });
    return () => {
      unwatch();
      for (const animation of active) animation.cancel();
      active.clear();
    };
  }, [engine, thread]);
}
