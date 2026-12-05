// The motion for the room a running turn's rows gave back (listTailRoom.ts), when it goes from under
// a still view: the engine has placed the rows lower by then, and they ease down from where they were
// drawn, on the fold's clock, as the shipped list's do (VirtualTranscript `giveHeldRoomBack`). Only the
// thread's `translate` moves, on top of the final layout: no height the engine reads changes.

import { useEffect } from "react";
import { foldMotion, foldMs } from "../conversation/fold";

/// The engine as this file reads it.
type RoomView = { watchRoom(listener: (dropped: number) => void): () => void };

/// Plays the thread from `dropped` px over its place to its place. Nothing with no fold motion on the
/// page (Reduce Motion, motion off, a DOM with no Web Animations).
export function playRoomGiven(thread: HTMLElement | null, dropped: number): Animation | undefined {
  if (!thread || Math.abs(dropped) < 0.5 || !(foldMs(thread) > 0) || typeof thread.animate !== "function")
    return undefined;
  return thread.animate([{ translate: `0 ${-dropped}px` }, { translate: "0 0" }], {
    duration: foldMs(thread),
    easing: foldMotion.easing(thread),
    composite: "add",
  });
}

export function useListTailRoom(engine: RoomView, thread: React.RefObject<HTMLElement | null>) {
  useEffect(() => engine.watchRoom((dropped) => void playRoomGiven(thread.current, dropped)), [engine, thread]);
}
