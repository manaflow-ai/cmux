import { useLayoutEffect, useState } from "react";

import { callNative } from "../callNative";
import { applyNewTabSurfaceTheme } from "../surfaceTheme";

/// Reports to the host when the page stops drawing its New Tab view, or draws it again (`newTab.viewShown`). The host
/// knows a New Tab page as a chat only from the chat's session, and a start leaves the view before that session
/// exists (App.tsx `leaveNewTabForStart`; a Cloud or a Sandboxed send keeps the page and draws the chat view over
/// it): until it came, the host's bar over a New Tab page (the omnibar row) stayed over the chat, for seconds on a
/// cold start. A failed start brings the view back (`returnToNewTab`), and the bar with it. `drawn` is the view at
/// mount, which the host takes as drawn for a new document: only a change is sent.
export function newTabViewReporter(drawn: boolean, post: (shown: boolean) => void): (shown: boolean) => void {
  let reported = drawn;
  return (shown) => {
    if (shown === reported) return;
    reported = shown;
    post(shown);
  };
}

const postNewTabViewShown = (shown: boolean) => {
  applyNewTabSurfaceTheme(shown);
  void callNative("newTab.viewShown", { shown }).catch(() => undefined);
};

/// `shown`: the page draws its New Tab view (App.tsx `showNewTab`). Before paint, so the report leaves with the frame
/// that draws the chat.
export function useNewTabViewShown(shown: boolean): void {
  const [report] = useState(() => newTabViewReporter(shown, postNewTabViewShown));
  useLayoutEffect(() => report(shown), [report, shown]);
}
