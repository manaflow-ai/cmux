import { useLayoutEffect, useRef } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../../ui/visibleInterval";
import type { Translate } from "../../i18n";
import { useSessionScopedState } from "../../useSessionScopedState";

const NO_FAILURES: Readonly<Record<string, string>> = {};

type PendingClear = { deadline: number; timer?: ReturnType<typeof setTimeout> };

/// Sources keeps the web row's transient failure feedback, with one bounded timer per failed file.
export function useNativeSourceFiles(open: ((path: string) => unknown) | undefined, t: Translate) {
  // The parent is keyed by session. Within a chat, the local file action can disappear
  // on move and come back with the same paths. Ordinary renders recreate the callback.
  const available = Boolean(open);
  const [failures, setFailures] = useSessionScopedState(available ? "local" : undefined, NO_FAILURES);
  const pending = useRef(new Map<string, PendingClear>());
  const stopVisibility = useRef<(() => void) | undefined>(undefined);
  // Each local visit owns its pending paths. A late completion from the previous
  // visit can only release its own set, even when the same file is open again.
  const opening = useRef<Set<string> | undefined>(undefined);
  const detachIfEmpty = () => {
    if (pending.current.size === 0) {
      stopVisibility.current?.();
      stopVisibility.current = undefined;
    }
  };
  const clear = (path: string) => {
    const entry = pending.current.get(path);
    if (entry) {
      if (entry.timer !== undefined) clearTimeout(entry.timer);
      pending.current.delete(path);
      detachIfEmpty();
    }
    setFailures((current) => omitFailure(current, path));
  };
  const armEntry = (path: string, entry: PendingClear) => {
    if (entry.timer !== undefined) {
      clearTimeout(entry.timer);
      entry.timer = undefined;
    }
    if (isPageHidden()) return;
    const remaining = entry.deadline - Date.now();
    if (remaining <= 0) {
      clear(path);
      return;
    }
    entry.timer = setTimeout(() => clear(path), remaining);
  };
  const ensureVisibility = () => {
    if (stopVisibility.current !== undefined) return;
    stopVisibility.current = onPageVisibilityChange((hidden) => {
      if (!opening.current) return;
      if (hidden) {
        for (const entry of pending.current.values()) {
          if (entry.timer !== undefined) {
            clearTimeout(entry.timer);
            entry.timer = undefined;
          }
        }
        return;
      }
      for (const [path, entry] of pending.current) armEntry(path, entry);
    });
  };
  useLayoutEffect(() => {
    if (!available) return;
    opening.current = new Set();
    const owned = pending.current;
    return () => {
      opening.current = undefined;
      stopVisibility.current?.();
      stopVisibility.current = undefined;
      for (const entry of owned.values()) {
        if (entry.timer !== undefined) clearTimeout(entry.timer);
      }
      owned.clear();
    };
  }, [available]);
  return {
    failures,
    open:
      open &&
      ((path: string) => {
        const active = opening.current;
        if (!active || active.has(path)) return;
        active.add(path);
        clear(path);
        return Promise.resolve()
          .then(() => (active === opening.current ? open(path) : undefined))
          .catch((error: unknown) => {
            if (active !== opening.current) return;
            setFailures((current) => ({
              ...current,
              [path]: error instanceof Error ? error.message : t("changes.openFailed"),
            }));
            // timeout: clear transient open-file failure feedback after 4s of visible display
            const entry: PendingClear = { deadline: Date.now() + 4_000 };
            const prev = pending.current.get(path);
            if (prev?.timer !== undefined) clearTimeout(prev.timer);
            pending.current.set(path, entry);
            ensureVisibility();
            armEntry(path, entry);
          })
          .finally(() => {
            active.delete(path);
          });
      }),
  };
}

function omitFailure(record: Readonly<Record<string, string>>, key: string): Readonly<Record<string, string>> {
  if (!Object.prototype.hasOwnProperty.call(record, key)) return record;
  const next: Record<string, string> = {};
  for (const entryKey in record) {
    if (entryKey !== key && Object.prototype.hasOwnProperty.call(record, entryKey)) next[entryKey] = record[entryKey]!;
  }
  return next;
}
