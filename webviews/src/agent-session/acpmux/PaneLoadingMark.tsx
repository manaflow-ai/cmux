// A page still connecting, once the host's loading state gave up on it (App.tsx): the same spinner as
// the host's, after the same beat (AgentPaneLoadingView.markDelay), so a page that is about to draw
// shows no mark that pops up and goes (cmux#48605). The wait is one timer, never a CSS animation delay
// (the host's animations-off setting forces every delay to 0): it fires once, or is cleared when the
// page draws and this leaves. The status is announced all along; only the spinner waits.
//
// No spinner while the chat's saved copy is on screen (chatSnapshot/boot.ts): the pane already shows what
// should be there, and a spinner under it showed the moment the copy went before the page drew (Leo,
// 2026-12-01: "the whole loading spinner or whatever just seems to pop up way too much ... Just show what
// should be there"). It may show once the copy is gone and the page still has nothing.
import { useEffect, useState } from "react";
import { PaneMark } from "./PaneMark";
import { SNAPSHOT_HOST_TAG } from "./chatSnapshot/shared";

/// The host's beat before its loading spinner shows (AgentPaneLoadingView.markDelay).
const LATE_MS = 600;

/// Whether the pane shows something cached over or in place of this mark: the chat's saved copy.
function paneShowsCached(): boolean {
  return document.querySelector(SNAPSHOT_HOST_TAG) !== null;
}

export function PaneLoadingMark({ label }: { label: string }) {
  const [late, setLate] = useState(false);
  useEffect(() => {
    let observer: MutationObserver | undefined;
    // timeout: a page that draws within the host's beat shows no spinner; cleared when it leaves.
    const timer = setTimeout(() => {
      if (!paneShowsCached()) return setLate(true);
      // The copy shows: the spinner waits until it goes (one observer on the body's children, where the
      // copy is), not on a timer.
      observer = new MutationObserver(() => {
        if (paneShowsCached()) return;
        observer?.disconnect();
        setLate(true);
      });
      observer.observe(document.body, { childList: true });
    }, LATE_MS);
    return () => {
      clearTimeout(timer);
      observer?.disconnect();
    };
  }, []);
  // The host's mark, at its size and in its place (PaneMark.tsx): the handoff never shrinks or moves it.
  return (
    <div className="acpmux-pane-loading">
      <PaneMark label={label} shown={late} />
    </div>
  );
}
