// The chat's minimal motion under load (conversation/frameBudget.ts): the anchored list tells the
// budget when the chat works, as the shipped list does. Frames are read for a while after a commit
// that moves the rows and after the reader's input, and never while the chat rests.

import { useEffect, useRef } from "react";
import { type FrameBudget, rowsMoved, shareFrameBudget } from "../conversation/frameBudget";
import type { AcpmuxRow } from "../model";

/// The engine as this file reads it.
type ReaderWatch = { watchReader(listener: () => void): () => void };

export function useListFrameBudget(
  engine: ReaderWatch,
  scroller: React.RefObject<HTMLElement | null>,
  rows: readonly AcpmuxRow[],
) {
  const budget = useRef<FrameBudget>(undefined);
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    // The chat's own pane takes the mark, never the page: the rest of the app keeps its motion.
    const shared = shareFrameBudget(node.closest(".acpmux-shell") ?? node);
    budget.current = shared;
    shared.poke();
    const unwatch = engine.watchReader(() => shared.poke());
    return () => {
      unwatch();
      shared.dispose();
      if (budget.current === shared) budget.current = undefined;
    };
  }, [engine, scroller]);
  // Fresh row objects that change no row are no work (frameBudget.ts `rowsMoved`).
  const poked = useRef<readonly AcpmuxRow[]>([]);
  useEffect(() => {
    const before = poked.current;
    poked.current = rows;
    if (rowsMoved(before, rows)) budget.current?.poke();
  }, [rows]);
}
