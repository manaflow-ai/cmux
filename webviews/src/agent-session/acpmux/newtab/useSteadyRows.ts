// The New Tab field's rows held still while the text is the same (steadyRows.ts), with a wake when a
// held row's time is up so it goes even when no source updates again.
import { useEffect, useReducer, useRef } from "react";
import { nextExpiry, type SteadyState, steadyRows } from "./steadyRows";

export function useSteadyRows<T>(
  rows: readonly T[],
  query: string,
  keyOf: (row: T) => string,
  highlight: string | undefined,
): readonly T[] {
  const state = useRef<SteadyState<T> | undefined>(undefined);
  const [tick, wake] = useReducer((count: number) => count + 1, 0);
  const made = steadyRows(state.current, rows, query, Date.now(), keyOf, highlight);
  state.current = made;
  const wait = nextExpiry(made, Date.now());
  useEffect(() => {
    if (wait === undefined) return;
    const timer = setTimeout(wake, wait + 1);
    return () => clearTimeout(timer);
  }, [wait, tick, made.rows]);
  return made.rows;
}
