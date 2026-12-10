// The pane's draw functions (drawPaneBody, drawPaneComposer) are plain functions the pane calls on
// every render, and the pane renders on every streamed token (App.tsx `setSnapshot`): each callback
// they build inline was a new function per token, so every memoized part of the chrome it went to
// drew again for nothing (bench/transcript-scroll-roundtrip.bench.ts STREAM=1 WHY=1: ThreadTitle
// `onRename`, DeleteChatDialog `onConfirm`, ShareNudge `onShare`, ...). `held(place, fn)` is one
// function per place for the chat that calls the newest `fn` handed for that place: the same
// identity across tokens, so plain `memo` skips the part, and a click runs this render's closure,
// never a stale token's (stableProps.ts `Stabilizer`). A new chat starts over: a function handed out
// for one chat keeps calling that chat's.
import { useMemo, useRef } from "react";
import { useKept } from "../session-info/keptValue";
import { Stabilizer } from "../stableProps";

// biome-ignore lint/suspicious/noExplicitAny: a callback of any shape keeps its own type.
export type Held = <F extends (...args: any[]) => any>(place: string, fn: F) => F;

export function usePaneHeld(owner: unknown): Held {
  const held = useRef<{ owner: unknown; stabilizer: Stabilizer } | undefined>(undefined);
  // Read and written through useKept (keptValue.ts): a ref read during render keeps this hook out of
  // the React Compiler. The same for `useMemo` over `useCallback`, which takes only an inline function.
  const { stabilizer } = useKept(held, (last) =>
    last && Object.is(last.owner, owner) ? last : { owner, stabilizer: new Stabilizer() },
  )!;
  return useMemo(() => ((place, fn) => stabilizer.stabilize(fn, [place])) as Held, [stabilizer]);
}
