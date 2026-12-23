// Metal only: the page's own transcript stays mounted under the app's, for what reads it (a press on a row's button, Find in a
// closed group, the copy the next launch opens with), and nobody sees it. A streamed reply drew every chunk in both: half the
// page's work while a turn runs went to rows out of sight (bench/metal-rows-page.bench.ts `covered`). So this list takes the
// text a reply gains on a slow beat, and every other change with the render that brings it. The app's rows are not held back:
// they are read off what the transcript was given (transcript/drawnNow.ts).
import { useEffect, useState } from "react";
import { THINKING } from "../conversation/turns";
import type { AcpmuxRow } from "../model";
import { useMetalOnly } from "./overTranscript";

/// How often a covered list takes a streaming reply's newer text.
const BEAT_MS = 500;

/// Whether `next` is `last` but for the text of a reply that still streams, and the running line under it, which follows it.
function onlyStreams(last: readonly AcpmuxRow[], next: readonly AcpmuxRow[]): boolean {
  if (last.length !== next.length) return false;
  let moved = false;
  for (let at = next.length - 1; at >= 0; at -= 1) {
    const now = next[at]!;
    const was = last[at]!;
    if (now === was) continue;
    if (now.id !== was.id || now.kind !== was.kind) return false;
    if (now.kind === THINKING) continue;
    if (now.kind !== "assistant" || !now.streaming || !was.streaming) return false;
    moved = true;
  }
  return moved;
}

/** The rows the page's own list draws of `rows`: those same rows but while the app draws the transcript over it. */
export function useCoveredRows(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  const covered = useMetalOnly();
  const [taken, setTaken] = useState<readonly AcpmuxRow[]>();
  // The beat says only that the text is due. The render takes it: an effect event of a component in `memo`, which this
  // list is, still reads its first render's rows.
  const [due, setDue] = useState(false);
  const waits = covered && !due && taken !== undefined && onlyStreams(taken, rows);
  if (covered && !waits && taken !== rows) setTaken(rows);
  if (due) setDue(false);
  useEffect(() => {
    if (!waits) return;
    // wakeup-allow: one timer while a reply streams under the app's transcript, none otherwise.
    const beat = setTimeout(() => setDue(true), BEAT_MS);
    return () => clearTimeout(beat);
  }, [waits]);
  return waits ? taken : rows;
}
