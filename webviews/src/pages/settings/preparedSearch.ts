import { useEffect, useRef } from "react";
import { searchTextPreparation } from "./search";
import { rowsByKey } from "./schema";
import type { SettingsState } from "./store";
import { locale } from "./strings";

/** Rows prepared per slice: a few tenths of a millisecond, so a key never waits long behind one. */
const ROWS_PER_SLICE = 16;
/** An idle period is used down to this much time left (ms), so a key that arrives meets an idle thread. */
const IDLE_RESERVE_MS = 2;
/** An idle callback runs by this time (ms) even on a page that is never idle, one slice at a time. */
const IDLE_TIMEOUT_MS = 2000;
/**
 * - `restMs`: without idle callbacks (WebKit has none by default), the work starts once the state has
 *   rested this long: not in the startup burst, not between the writes of a burst.
 * - `holdBoundMs`: the longest the rehearsal (SearchRehearsal) stays when no frame comes (a window
 *   hidden meanwhile).
 * - `rehearse`: whether a finished preparation rehearses a search (SettingsApp).
 * Tests set them: a rest of 0 so they wait for the work, not the wall clock (searchPrepared.test),
 * and no rehearsal in a page that is not about it (testing.tsx).
 */
export const preparedSearchOptions = { restMs: 200, holdBoundMs: 250, rehearse: true };

/**
 * Prepares the search text for the page's rows in idle moments, after the page loads and after each
 * change, so the search keys only score it (searchPrepared.test). Before, the session's first search
 * built every row's text on its first letter, and the first key after a change formatted every
 * value again. `onPrepared` runs after each pass that ends. The work restarts only when what the text reads changes: the rows and their revision,
 * the DEV build flag and the page's language, not the host lists or the model retries.
 */
export function usePreparedSearch(state: SettingsState, onPrepared?: () => void): void {
  const { loaded, rows, revision } = state;
  // Read when a pass ends, so a new callback each render restarts nothing.
  const prepared = useRef(onPrepared);
  useEffect(() => {
    prepared.current = onPrepared;
  }, [onPrepared]);
  const devBuild = state.host?.dev_build === true;
  const activeLocale = locale();
  useEffect(() => {
    const view = globalThis.window;
    // Before the first read the rows are defaults; their text would be built again for the read's.
    if (!view || !loaded) return;
    const step = searchTextPreparation({
      // store.ts valueOf, from the rows alone.
      valueOf: (key) => {
        const row = rows.get(key);
        return row ? row.value : rowsByKey.get(key)?.default;
      },
      devBuild,
      scope: "user",
      revision,
    });
    let cancel: () => void = () => {};
    const idle = typeof view.requestIdleCallback === "function";
    const schedule = (delay: number) => {
      if (idle) {
        const id = view.requestIdleCallback(
          (deadline) => {
            // A timed-out callback still does one slice, so a page that is never idle gets there.
            let more = step(ROWS_PER_SLICE);
            while (more && !deadline.didTimeout && deadline.timeRemaining() > IDLE_RESERVE_MS)
              more = step(ROWS_PER_SLICE);
            if (more) schedule(0);
            else prepared.current?.();
          },
          { timeout: IDLE_TIMEOUT_MS },
        );
        cancel = () => view.cancelIdleCallback(id);
      } else {
        const id = view.setTimeout(() => {
          if (step(ROWS_PER_SLICE)) schedule(0);
          else prepared.current?.();
        }, delay);
        cancel = () => view.clearTimeout(id);
      }
    };
    schedule(preparedSearchOptions.restMs);
    return () => cancel();
  }, [loaded, rows, revision, devBuild, activeLocale]);
}
