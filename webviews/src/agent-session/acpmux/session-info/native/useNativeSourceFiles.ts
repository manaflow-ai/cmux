import { useEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../../ui/visibleInterval";
import type { Translate } from "../../i18n";

type PendingClear = { deadline: number; timer?: ReturnType<typeof setTimeout> };

/// Sources keeps the web row's transient failure feedback, with one bounded timer per failed file.
export function useNativeSourceFiles(open: ((path: string) => unknown) | undefined, t: Translate) {
  const [failures, setFailures] = useState<Readonly<Record<string, string>>>({});
  const pending = useRef(new Map<string, PendingClear>());
  const stopVisibility = useRef<(() => void) | undefined>(undefined);
  const live = useRef(false);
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
      if (!live.current) return;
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
  useEffect(() => {
    live.current = true;
    const owned = pending.current;
    return () => {
      live.current = false;
      stopVisibility.current?.();
      stopVisibility.current = undefined;
      for (const entry of owned.values()) {
        if (entry.timer !== undefined) clearTimeout(entry.timer);
      }
      owned.clear();
    };
  }, []);
  return {
    failures,
    open:
      open &&
      ((path: string) => {
        clear(path);
        return Promise.resolve()
          .then(() => open(path))
          .catch((error: unknown) => {
            if (!live.current) return;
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
