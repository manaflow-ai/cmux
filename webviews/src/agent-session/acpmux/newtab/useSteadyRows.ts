// The New Tab field's rows held still while the text is the same (steadyRows.ts). Render reads only
// state: the clock and the time each row went missing are set in effects, and a timer wakes the list
// when a held row's second is up, so it goes even when no source updates again.
import { useEffect, useLayoutEffect, useState } from "react";
import { nextExpiry, type SteadyState, steadyRows } from "./steadyRows";

export function useSteadyRows<T>(
  rows: readonly T[],
  query: string,
  keyOf: (row: T) => string,
  highlight: string | ((shown: readonly T[]) => string | undefined) | undefined,
): readonly T[] {
  const [kept, setKept] = useState<SteadyState<T> | undefined>(undefined);
  // When the list last looked at the time: a held row whose second is up goes at the next look.
  const [clock, setClock] = useState(0);
  const made = steadyRows(kept, rows, query, clock, keyOf, highlight);
  useLayoutEffect(() => {
    if (made === kept) return;
    // A row that just went missing is stamped now, not at the last look.
    const at = Date.now();
    const missing = new Map(made.missing);
    for (const key of made.missing.keys()) if (!kept?.missing.has(key)) missing.set(key, at);
    setKept({ ...made, missing });
  }, [made, kept]);
  useEffect(() => {
    if (!kept) return;
    const wait = nextExpiry(kept, Date.now());
    if (wait === undefined) return;
    const timer = setTimeout(() => setClock(Date.now()), wait + 1);
    return () => clearTimeout(timer);
  }, [kept]);
  return made.rows;
}
