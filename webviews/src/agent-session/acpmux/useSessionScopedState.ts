// Session-scoped UI state that resets to its initial value synchronously on the first render of a
// new chat/scope without forcing a render-phase setState retry or a post-paint useEffect flash.
import { type Dispatch, type SetStateAction, useCallback, useLayoutEffect, useRef, useState } from "react";

type ScopedEntry<T> = {
  readonly scope: string | undefined;
  readonly value: T;
};

/// State that belongs to `scope` (typically a chat `sessionId` or `${sessionId}\0${cwd}`):
/// - Switching scopes reads `initial` immediately on render 1 (no 1-frame stale overlay/banner
///   flash from post-paint `useEffect` resets).
/// - When state stayed at `initial` (the common case), switching scopes triggers zero render-phase
///   or layout-effect `setState` retries.
/// - When state was non-default in the previous scope, a commit-only `useLayoutEffect` clears the
///   stale entry so switching back to that scope later still starts at `initial`.
export function useSessionScopedState<T>(
  scope: string | undefined,
  initial: T,
): readonly [T, Dispatch<SetStateAction<T>>] {
  const [entry, setEntry] = useState<ScopedEntry<T> | undefined>(undefined);
  const scopeRef = useRef(scope);
  const initialRef = useRef(initial);

  useLayoutEffect(() => {
    scopeRef.current = scope;
    initialRef.current = initial;
    if (entry !== undefined && entry.scope !== scope) {
      setEntry((current) => (current !== undefined && current.scope !== scope ? undefined : current));
    }
  }, [entry, scope, initial]);

  const setValue: Dispatch<SetStateAction<T>> = useCallback((next) => {
    const activeScope = scopeRef.current;
    const base = initialRef.current;
    setEntry((current) => {
      const prev = current !== undefined && current.scope === activeScope ? current.value : base;
      const resolved = typeof next === "function" ? (next as (previous: T) => T)(prev) : next;
      if (Object.is(resolved, base)) return current === undefined ? current : undefined;
      if (current !== undefined && current.scope === activeScope && Object.is(current.value, resolved)) {
        return current;
      }
      return { scope: activeScope, value: resolved };
    });
  }, []);

  const value = entry !== undefined && entry.scope === scope ? entry.value : initial;
  return [value, setValue] as const;
}
