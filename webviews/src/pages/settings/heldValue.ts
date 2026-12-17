// A host-op control's value as the person picked it, shown at once while the op runs. The schema
// rows get this from the store (SettingsStore.stage); a card whose value lives in the host's own
// state (an agent's config choice, a device switch) gets it here. The pick shows until its op ends:
// each caller's op resolves after the host's state was read again, so from then on the host's
// state is shown, whatever it says (taken, refused, or normalized by the host).
import { useCallback, useState } from "react";

/** `[shown, hold]`: `hold(next, work)` shows `next` now and runs `work`, which resolves (or
 * rejects) once the host's state after it has been read. */
export function useHeldValue<T>(current: T): [T, (next: T, work: () => Promise<unknown>) => void] {
  const [held, setHeld] = useState<{ value: T } | null>(null);
  const hold = useCallback((next: T, work: () => Promise<unknown>) => {
    const mine = { value: next };
    setHeld(mine);
    // A later pick replaces this one: only the newest pick's end lets go.
    const end = () => setHeld((now) => (now === mine ? null : now));
    work().then(end, end);
  }, []);
  return [held ? held.value : current, hold];
}
