// The app's New Tab omnibar row (AgentPaneTopBar, a browser tab's own BrowserChromeView) sits over this
// page while the page is a New Tab page. The app learned that the page became a chat only from its
// session (`chat.persistSession`), which comes after the start: a Cloud chat or a slow harness showed
// its sent prompt, "Working" and its header under the New Tab's address bar (cmux#74085). The page
// says what it shows instead (`newTab.shown`), the moment it changes, and the row follows it.
import { useLayoutEffect, useRef } from "react";
import { postNative } from "../native";

/// What the page reports for one render, or null for nothing. `reported` is what the app holds now:
/// shown, as every page document starts (``AgentPaneModel/newTabScreenShown``). `hadNewTab`: this
/// page was ever a New Tab page; a plain chat's page never had a row, so it sends nothing.
export function newTabShownReport(showNewTab: boolean, reported: boolean, hadNewTab: boolean): boolean | null {
  if (showNewTab === reported) return null;
  if (!showNewTab && !hadNewTab) return null;
  return showNewTab;
}

/// Reports each change of the New Tab screen's visibility to the app, before the browser paints the
/// render that changed it (a layout effect): the row leaves with the New Tab screen, comes back when a
/// failed start returns the page (`returnToNewTab`).
export function useNewTabShownReport(
  showNewTab: boolean,
  hasNewTab: boolean,
  post: (shown: boolean) => void = postNewTabShown,
): void {
  const reported = useRef(true);
  const hadNewTab = useRef(false);
  useLayoutEffect(() => {
    if (hasNewTab) hadNewTab.current = true;
  }, [hasNewTab]);
  useLayoutEffect(() => {
    const report = newTabShownReport(showNewTab, reported.current, hadNewTab.current);
    // A plain chat keeps "shown" unreported: its app model has no New Tab, so no row.
    if (report === null) return;
    reported.current = report;
    post(report);
  }, [showNewTab, post]);
}

/// The app's `newTab.shown {shown}`; an older app refuses it, and its row stays as before.
export function postNewTabShown(shown: boolean): void {
  void postNative("newTab.shown", { shown }).catch(() => undefined);
}
