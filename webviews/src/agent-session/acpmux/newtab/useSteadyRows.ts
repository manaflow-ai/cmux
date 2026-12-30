// The New Tab field's rows held still while the text is the same (steadyRows.ts). Render reads only
// committed state via a stable keeper (like FolderRecency / SessionsBy); commits happen in a layout
// effect with zero setState on query changes, and a timer wakes the list only when a held row's
// second is up, so keystrokes never trigger a synchronous second full-screen React render.
import { useLayoutEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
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
    let hasNewMissing = false;
    for (const key of made.missing.keys()) {
      if (!prev?.missing.has(key)) {
        hasNewMissing = true;
        break;
      }
    }
    const at = Date.now();
    if (!hasNewMissing) {
      this.committed = made;
      return nextExpiry(made, at);
    }
    // A row that just went missing is stamped now, not at the last look.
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
    const start = Date.now();
    const dueAt = start + wait + 1;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let active = true;
    let unsubscribe: (() => void) | undefined;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const detach = () => {
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const tick = () => {
      timer = undefined;
      if (!active) return;
      const now = Date.now();
      if (dueAt - now > 0) {
        arm(now);
        return;
      }
      active = false;
      detach();
      setClock(now);
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        tick();
        return;
      }
      // timeout: held New Tab row expiry timer; hibernates while hidden.
      timer = setTimeout(tick, left);
    };
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (!active) return;
      if (hidden) clear();
      else arm(Date.now());
    });
    if (!isPageHidden()) arm(start);
    return () => {
      active = false;
      clear();
      detach();
    };
  }, [keeper, made]);
  return made.rows;
}
