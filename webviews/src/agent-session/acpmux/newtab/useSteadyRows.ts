// The New Tab field's rows held still while the text is the same (steadyRows.ts). Render reads only
// committed state via a stable keeper (like FolderRecency / SessionsBy); commits happen in a layout
// effect with zero setState on query changes, and a timer wakes the list only when a held row's
// second is up, so keystrokes never trigger a synchronous second full-screen React render.
import { useLayoutEffect, useState } from "react";
import { nextExpiry, type SteadyState, steadyRows } from "./steadyRows";

class SteadyRowsKeeper<T> {
  committed: SteadyState<T> | undefined;

  compute(
    rows: readonly T[],
    query: string,
    clock: number,
    keyOf: (row: T) => string,
    highlight: string | ((shown: readonly T[]) => string | undefined) | undefined,
  ): SteadyState<T> {
    return steadyRows(this.committed, rows, query, clock, keyOf, highlight);
  }

  commit(made: SteadyState<T>): number | undefined {
    const prev = this.committed;
    if (made === prev) return prev ? nextExpiry(prev, Date.now()) : undefined;
    if (made.missing.size === 0) {
      this.committed = made;
      return undefined;
    }
    // A row that just went missing is stamped now, not at the last look.
    const at = Date.now();
    const missing = new Map(made.missing);
    for (const key of made.missing.keys()) if (!prev?.missing.has(key)) missing.set(key, at);
    const next: SteadyState<T> = { ...made, missing };
    this.committed = next;
    return nextExpiry(next, at);
  }
}

export function useSteadyRows<T>(
  rows: readonly T[],
  query: string,
  keyOf: (row: T) => string,
  highlight: string | ((shown: readonly T[]) => string | undefined) | undefined,
): readonly T[] {
  const [keeper] = useState(() => new SteadyRowsKeeper<T>());
  // When the list last looked at the time: a held row whose second is up goes at the next look.
  const [clock, setClock] = useState(0);
  const made = keeper.compute(rows, query, clock, keyOf, highlight);
  useLayoutEffect(() => {
    const wait = keeper.commit(made);
    if (wait === undefined) return;
    const timer = setTimeout(() => setClock(Date.now()), wait + 1);
    return () => clearTimeout(timer);
  }, [keeper, made]);
  return made.rows;
}
