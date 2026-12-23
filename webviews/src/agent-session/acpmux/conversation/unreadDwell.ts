// The unread line (SinceDivider.tsx, and in the app's transcript metalRows/useUnread.ts) goes once a reader at the pane has
// had it on screen for a while.
import { useEffect, useState } from "react";
import { pageAttention } from "../attention";
import { dissipateUnread } from "./unreadState";

/// How long the line stays on screen to a reader at the pane before it dissipates: long enough to
/// see where they left off, short enough that it is gone by the time they read on.
export const SINCE_DWELL_MS = 3000;

/// Whether a reader is at the pane: the page shows, its window has focus and their hand was on it
/// lately (attention.ts). Unfocused or away, the line holds.
function readerAtPane(): boolean {
  if (typeof document === "undefined") return false;
  return document.visibilityState !== "hidden" && document.hasFocus() && (pageAttention()?.present() ?? true);
}

/// Follows `readerAtPane` while `on`: the page's visibility, the window's focus and the reader's
/// attention. Nothing is listened to while the line is not on screen.
function useReaderAtPane(on: boolean): boolean {
  const [here, setHere] = useState(false);
  useEffect(() => {
    if (!on) return undefined;
    const check = () => setHere(readerAtPane());
    check();
    const attention = pageAttention()?.subscribe(check);
    window.addEventListener("focus", check);
    window.addEventListener("blur", check);
    document.addEventListener("visibilitychange", check);
    return () => {
      attention?.();
      window.removeEventListener("focus", check);
      window.removeEventListener("blur", check);
      document.removeEventListener("visibilitychange", check);
    };
  }, [on]);
  return on && here;
}

/// Dissipates the line once it has been on screen to a reader at the pane for SINCE_DWELL_MS. The
/// clock starts over when they look away, unfocus the window or scroll it off.
export function useDissipate(mark: string, onScreen: boolean, dwellMs: number): void {
  const here = useReaderAtPane(onScreen);
  useEffect(() => {
    if (!here) return undefined;
    const timer = setTimeout(() => dissipateUnread(mark), dwellMs);
    return () => clearTimeout(timer);
  }, [here, mark, dwellMs]);
}
