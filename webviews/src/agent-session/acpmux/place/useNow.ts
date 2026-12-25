import { useEffect, useState } from "react";
import { startVisibleInterval } from "../../../ui/visibleInterval";

/// The page's own clock for a running move, one tick per 100 ms while visible; stopped once it ends or hides.
export function useNow(running: boolean, fixed: number | undefined): number {
  const [now, setNow] = useState(() => fixed ?? Date.now());
  useEffect(() => {
    if (!running || fixed !== undefined) return;
    return startVisibleInterval(() => setNow(Date.now()), 100, { immediate: true });
  }, [running, fixed]);
  return fixed ?? now;
}
