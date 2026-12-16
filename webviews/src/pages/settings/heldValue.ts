// A host-op control's value as the person picked it, shown at once while the op runs. The schema
// rows get this from the store (SettingsStore.stage); a card whose value lives in the host's own
// state (an agent's config choice, a device switch) gets it here. The held value shows until the
// host's state says the same, or the op fails (the control goes back), or, once the op succeeded,
// until the host's state next changes (it said something else: that is the truth).
import { useCallback, useRef, useState } from "react";

type Held<T> = { value: T; seq: number; settled: false } | { value: T; seq: number; settled: true; base: T };

/** `[shown, hold]`: `hold(next, work)` shows `next` now and runs `work`, which resolves true when
 * the host took it. */
export function useHeldValue<T>(current: T): [T, (next: T, work: () => Promise<boolean>) => void] {
  const [held, setHeld] = useState<Held<T> | null>(null);
  const latest = useRef(current);
  latest.current = current;
  const seq = useRef(0);
  let shown = current;
  if (held) {
    if (Object.is(held.value, current) || (held.settled && !Object.is(held.base, current))) setHeld(null);
    else shown = held.value;
  }
  const hold = useCallback((next: T, work: () => Promise<boolean>) => {
    const mine = ++seq.current;
    const before = latest.current;
    setHeld({ value: next, seq: mine, settled: false });
    const end = (ok: boolean) =>
      setHeld((now) => {
        if (!now || now.seq !== mine) return now;
        // The host's state moved while the op ran (its re-read landed): that read is the truth.
        if (!ok || !Object.is(latest.current, before)) return null;
        return { value: now.value, seq: mine, settled: true, base: latest.current };
      });
    work().then(end, () => end(false));
  }, []);
  return [shown, hold];
}
