// A host-op control's value as the person picked it, shown at once while the op runs. The schema
// rows get this from the store (SettingsStore.stage); a card whose value lives in the host's own
// state (an agent's config choice, a device switch) gets it here. The held value shows until the
// host's state says the same, or the op fails (the control goes back), or the host's state moves
// on after the pick (whatever it says then is the truth).
import { useCallback, useEffect, useRef, useState } from "react";

type Held<T> = { value: T; seq: number; base: T; failed: boolean };

/** Whether `held` still shows over `current`: not once the host says the same, not after a
 * failure, and not once the host's state moved from what it was at the pick. */
function holds<T>(held: Held<T> | null, current: T): held is Held<T> {
  return held !== null && !held.failed && !Object.is(held.value, current) && Object.is(held.base, current);
}

/** `[shown, hold]`: `hold(next, work)` shows `next` now and runs `work`, which resolves true when
 * the host took it. */
export function useHeldValue<T>(current: T): [T, (next: T, work: () => Promise<boolean>) => void] {
  const [held, setHeld] = useState<Held<T> | null>(null);
  const latest = useRef(current);
  const seq = useRef(0);
  useEffect(() => {
    latest.current = current;
    // A hold that no longer shows is dropped, so a later read equal to an old pick is not hidden.
    if (held !== null && !holds(held, current)) setHeld(null);
  }, [held, current]);
  const hold = useCallback((next: T, work: () => Promise<boolean>) => {
    const mine = ++seq.current;
    setHeld({ value: next, seq: mine, base: latest.current, failed: false });
    const end = (ok: boolean) => {
      if (!ok) setHeld((now) => (now && now.seq === mine ? { ...now, failed: true } : now));
    };
    work().then(end, () => end(false));
  }, []);
  return [holds(held, current) ? held.value : current, hold];
}
