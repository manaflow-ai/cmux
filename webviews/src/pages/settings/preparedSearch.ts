import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useStableCallback } from "../../agent-session/acpmux/stableCallback";
import { whenPageShown } from "../shared/paintGate";
import { searchTextPreparation } from "./search";
import { valueOfRows, type SettingsState, type SettingsStore } from "./store";
import { locale } from "./strings";

/** Rows prepared per slice: a few tenths of a millisecond, so a key never waits long behind one. */
const NOOP = () => {};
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
 * - `whenShown`: calls back once the page is shown (paintGate); the rehearsal waits for it, so its rows
 *   are styled and laid out in frames the page draws, not in a parked page that draws none.
 * Tests set them: a rest of 0 so they wait for the work, not the wall clock (searchPrepared.test),
 * no rehearsal in a page that is not about it (testing.tsx), and a page shown at once
 * (searchRehearsal.test: the test page reports no first frame).
 */
export const preparedSearchOptions: {
  restMs: number;
  holdBoundMs: number;
  rehearse: boolean;
  whenShown: (listener: () => void) => () => void;
} = { restMs: 200, holdBoundMs: 250, rehearse: true, whenShown: whenPageShown };

/** Passes started and not yet ended or cancelled, on every page of this module. */
let running = 0;
/** Whether a preparation is under way: the tests wait for its end, not for a count of quiet turns. */
export function searchPreparationRunning(): boolean {
  return running > 0;
}

/**
 * Prepares the search text for the page's rows in idle moments, after the page loads and after each
 * change, so the search keys only score it (searchPrepared.test). Before, the session's first search
 * built every row's text on its first letter, and the first key after a change formatted every
 * value again. `onPrepared` runs after each pass that ends. The work restarts only when what the text
 * reads changes: the rows and their revision, the DEV build flag and the page's language, not the host
 * lists or the model retries. Returns whether a pass has ended: from then on a key's results draw with
 * it (SettingsApp). A write ends in a new revision, whose pass formats every value again in idle time;
 * a key in the moment before that pass ends formats them itself, as every first key did before.
 */
export function usePreparedSearch(store: SettingsStore, devBuild: boolean, onPrepared?: () => void): boolean {
  const [ready, setReady] = useState(false);
  // One identity, so a new callback each render restarts nothing.
  const prepared = useStableCallback(() => {
    setReady(true);
    onPrepared?.();
  });
  const activeLocale = locale();
  useEffect(() => {
    const view = globalThis.window;
    if (!view) return;
    const doc = view.document;
    let cancel: () => void = NOOP;
    let resume: (() => void) | undefined;
    let paused = false;
    let open = false;
    let lastLoaded = false;
    let lastRows: SettingsState["rows"] | null = null;
    let lastRevision = -1;

    const end = () => {
      if (open) running -= 1;
      open = false;
      paused = false;
      resume = undefined;
    };

    const stopPass = () => {
      cancel();
      cancel = NOOP;
      end();
    };

    const startPass = (state: SettingsState) => {
      const { loaded, rows, revision } = state;
      if (loaded === lastLoaded && rows === lastRows && revision === lastRevision) return;
      lastLoaded = loaded;
      lastRows = rows;
      lastRevision = revision;
      stopPass();
      // Before the first read the rows are defaults; their text would be built again for the read's.
      if (!loaded) return;
      const step = searchTextPreparation({
        valueOf: (key) => valueOfRows(rows, key),
        devBuild,
        scope: "user",
        revision,
      });
      running += 1;
      open = true;
      const idle = typeof view.requestIdleCallback === "function";
      // After a callback that timed out (a page that is never idle), the slices go on in timer tasks: one
      // slice per idle timeout would take minutes, and a write would start it over.
      const schedule = (delay: number, timer = !idle) => {
        if (isPageHidden(doc)) {
          paused = true;
          cancel = NOOP;
          return;
        }
        paused = false;
        if (!timer) {
          const id = view.requestIdleCallback(
            (deadline) => {
              if (isPageHidden(doc)) {
                paused = true;
                return;
              }
              // A timed-out callback still does one slice.
              let more = step(ROWS_PER_SLICE);
              while (more && !deadline.didTimeout && deadline.timeRemaining() > IDLE_RESERVE_MS)
                more = step(ROWS_PER_SLICE);
              if (more) schedule(0, deadline.didTimeout);
              else {
                end();
                prepared();
              }
            },
            { timeout: IDLE_TIMEOUT_MS },
          );
          cancel = () => view.cancelIdleCallback(id);
        } else {
          const id = view.setTimeout(() => {
            if (isPageHidden(doc)) {
              paused = true;
              return;
            }
            if (step(ROWS_PER_SLICE)) schedule(0, true);
            else {
              end();
              prepared();
            }
          }, delay);
          cancel = () => view.clearTimeout(id);
        }
      };
      resume = () => schedule(0);
      schedule(preparedSearchOptions.restMs);
    };

    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!open) return;
      if (hidden) {
        cancel();
        cancel = NOOP;
        paused = true;
      } else if (paused) {
        paused = false;
        resume?.();
      }
    }, doc);

    startPass(store.getSnapshot());
    const unsubscribe = store.subscribe(() => startPass(store.getSnapshot()));
    return () => {
      unsubscribe();
      stopVisibility();
      stopPass();
    };
  }, [store, devBuild, activeLocale, prepared]);
  return ready;
}
