// Metal only: hands the page's moves of the transcript to the app's (moveApp.ts), and the wheel over what the page draws in its own
// transcript's place (the prompt rail, its card, Jump to latest, the bottom stack's room: wheelPassThrough.ts). The page's own is
// `visibility: hidden` there, which Chromium does not scroll for the wheel.
import { useEffect } from "react";
import { railOwnsWheel } from "../threadMinimap/railWheel";
import { isWheelNotch } from "../wheelGlide";
import { wheelPixels } from "../wheelPassThrough";
import { type AppMove, takeMoves } from "./moveApp";
import { useMetalOnly } from "./overTranscript";

/** Heard before the transcript's own listeners, which leave a wheel that is taken alone; the rail's still hears it. */
function onWheel(event: WheelEvent, move: (move: AppMove) => void): void {
  const scroller = (event.target as Element | null)?.closest?.(".acpmux-scroll");
  if (!scroller || event.defaultPrevented || event.ctrlKey || railOwnsWheel(event)) return;
  if (Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
  event.preventDefault();
  move({ by: wheelPixels(event, scroller.clientHeight), ...(isWheelNotch(event) && { glide: true }) });
}

export function useAppMoves(source: { move(move: AppMove): void }): void {
  const metalOnly = useMetalOnly();
  useEffect(() => {
    if (!metalOnly) return;
    const move = (one: AppMove) => source.move(one);
    const wheel = (event: WheelEvent) => onWheel(event, move);
    const give = takeMoves(move);
    window.addEventListener("wheel", wheel, { capture: true, passive: false });
    return () => {
      give();
      window.removeEventListener("wheel", wheel, { capture: true });
    };
  }, [metalOnly, source]);
}
