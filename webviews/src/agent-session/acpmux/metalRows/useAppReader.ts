// Metal only: the app draws the transcript and its reader scrolls that one, while the page's own stays hidden under it, at the
// chat's end. What the page does by where its reader is was then done for a reader at the end: it read no older history, so the
// chat began at the oldest row the page had opened with, and a running chat dropped the rows they were reading. The app says
// where its view is (AgentPaneMetalTopRow.swift), and the page's transcript goes there, or to the end; the prompt rail beside it
// then lights the prompts the app's view shows.
import { type RefObject, useEffect } from "react";
import { type AppView, onMetalView } from "./asked";
import { useMetalOnly } from "./overTranscript";

/// VirtualTranscript `placeNow`: false when it has no such row.
export type PlaceTranscript = RefObject<((rowId: string | null, within?: number) => boolean) | null>;

export function useAppReader(place: PlaceTranscript | undefined): void {
  const metalOnly = useMetalOnly();
  useEffect(() => {
    if (!metalOnly || !place) return;
    let next: AppView | null = null;
    let frame: number | undefined;
    const quiet = onMetalView((view) => {
      next = view;
      frame ??= requestAnimationFrame(() => {
        frame = undefined;
        place.current?.(next?.rowId ?? null, next?.within);
      });
    });
    return () => {
      quiet();
      if (frame !== undefined) cancelAnimationFrame(frame);
    };
  }, [metalOnly, place]);
}
