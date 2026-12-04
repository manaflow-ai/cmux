// The pane's draw functions (drawPaneBody, drawPaneComposer) are plain functions the pane calls on
// every render, and the pane renders on every streamed token (App.tsx `setSnapshot`): each callback
// they build inline was a new function per token, so every memoized part of the chrome it went to
// drew again for nothing (bench/transcript-scroll-roundtrip.bench.ts STREAM=1 WHY=1: ThreadTitle
// `onRename`, DeleteChatDialog `onConfirm`, ShareNudge `onShare`, ...). `held(place, fn)` is one
// function per place for the chat that calls the newest `fn` handed for that place: the same
// identity across tokens, so plain `memo` skips the part, and a click runs this render's closure,
// never a stale token's (stableProps.ts `Stabilizer`). A new chat starts over: a function handed out
// for one chat keeps calling that chat's.
import { useCallback, useRef } from "react";
import { Stabilizer } from "../stableProps";

// biome-ignore lint/suspicious/noExplicitAny: a callback of any shape keeps its own type.
export type Held = <F extends (...args: any[]) => any>(place: string, fn: F) => F;

export function usePaneHeld(owner: unknown): Held {
  const held = useRef<{ owner: unknown; stabilizer: Stabilizer } | undefined>(undefined);
  if (!held.current || !Object.is(held.current.owner, owner)) held.current = { owner, stabilizer: new Stabilizer() };
  const stabilizer = held.current.stabilizer;
  return useCallback(((place, fn) => stabilizer.stabilize(fn, [place])) as Held, [stabilizer]);
}
