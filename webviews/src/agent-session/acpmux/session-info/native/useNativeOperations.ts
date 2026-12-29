import { useEffect, useRef, useState } from "react";

export type NativeOperations = Readonly<Record<string, "pending" | "failed">>;

/// Stop feedback lives in the page as it does in StopButton: successful stops stay pending until
/// the snapshot removes the running row, failed stops may be retried. A click cannot submit twice.
export function useNativeOperations(active: readonly string[]) {
  const [operations, setOperations] = useState<NativeOperations>({});
  const current = useRef<NativeOperations>({});
  const live = useRef(false);
  useEffect(() => {
    const prev = current.current;
    let hasAny = false;
    for (const key in prev) {
      if (Object.hasOwn(prev, key)) {
        hasAny = true;
        break;
      }
    }
    if (!hasAny) return;
    const keys = new Set<string>();
    for (let i = 0; i < active.length; i += 1) keys.add(active[i]!);
    let dropped = false;
    for (const key in prev) {
      if (Object.hasOwn(prev, key) && !keys.has(key)) {
        dropped = true;
        break;
      }
    }
    if (!dropped) return;
    const next: Record<string, "pending" | "failed"> = {};
    for (const key in prev) {
      if (Object.hasOwn(prev, key) && keys.has(key)) next[key] = prev[key]!;
    }
    current.current = next;
    setOperations(next);
  }, [active]);
  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);
  const run = (key: string, request: () => Promise<unknown>) => {
    if (current.current[key] === "pending") return;
    current.current = { ...current.current, [key]: "pending" };
    setOperations(current.current);
    return Promise.resolve()
      .then(request)
      .catch(() => {
        if (!live.current || !current.current[key]) return;
        current.current = { ...current.current, [key]: "failed" };
        setOperations(current.current);
      });
  };
  return { operations, run };
}
