import { useEffect } from "react";
import { searchTextPreparation } from "./search";
import type { SettingsState } from "./store";
import { valueOf } from "./store";
import { locale } from "./strings";

/** Rows prepared per slice when the page has no idle callback: well under a millisecond each. */
const ROWS_PER_SLICE = 64;
/** Rows prepared between two looks at an idle period's time left. */
const ROWS_PER_CHECK = 16;
/** An idle period is used down to this much time left (ms), so a key that arrives still meets an idle thread. */
const IDLE_RESERVE_MS = 2;

/**
 * Prepares the search text for `state` in idle moments, after the page draws and after each change,
 * so the search keys only score it (searchPrepared.test). Before, the session's first search built
 * every row's text on its first letter, and the first key after a change formatted every value again.
 */
export function usePreparedSearch(state: SettingsState): void {
  const activeLocale = locale();
  useEffect(() => {
    const view = globalThis.window;
    if (!view) return;
    const step = searchTextPreparation({
      valueOf: (key) => valueOf(state, key),
      devBuild: state.host?.dev_build === true,
      scope: "user",
      revision: state.revision,
    });
    let cancel: () => void = () => {};
    const schedule = () => {
      if (typeof view.requestIdleCallback === "function") {
        const id = view.requestIdleCallback((deadline) => {
          let more = true;
          while (more && deadline.timeRemaining() > IDLE_RESERVE_MS) more = step(ROWS_PER_CHECK);
          if (more) schedule();
        });
        cancel = () => view.cancelIdleCallback(id);
      } else {
        const id = view.setTimeout(() => {
          if (step(ROWS_PER_SLICE)) schedule();
        }, 0);
        cancel = () => view.clearTimeout(id);
      }
    };
    schedule();
    return () => cancel();
    // The text depends on the state's values and the page's language (staticSearchFields).
  }, [state, activeLocale]);
}
