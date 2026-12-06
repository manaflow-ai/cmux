import { useLayoutEffect, useState } from "react";

import { callNative } from "../callNative";

/// Reports to the host when the page stops drawing its New Tab view, or draws it again (`newTab.viewShown`). The host
/// knows a New Tab page as a chat only from the chat's session, and a start leaves the view before that session
/// exists (App.tsx `leaveNewTabForStart`): until it came, the host's bar over a New Tab page (the omnibar row) stayed
/// over the chat, for seconds on a cold start. A failed start brings the view back (`returnToNewTab`), and the bar
/// with it. `drawn` is the view at mount, which the host knows already: only a change is sent.
export function newTabViewReporter(drawn: boolean, post: (shown: boolean) => void): (shown: boolean) => void {
  let reported = drawn;
  return (shown) => {
    if (shown === reported) return;
    reported = shown;
    post(shown);
  };
}

const postNewTabViewShown = (shown: boolean) => void callNative("newTab.viewShown", { shown }).catch(() => undefined);

/// Before paint, so the bar leaves with the frame that draws the chat.
export function useNewTabViewShown(shown: boolean): void {
  const [report] = useState(() => newTabViewReporter(shown, postNewTabViewShown));
  useLayoutEffect(() => report(shown), [report, shown]);
}
