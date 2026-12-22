// The rows the pane's live transcript shows now, for a reader of them that is not in it (metalRows/Source.tsx).
// The pane keeps the rows it last drew while only one of them moves (pane/paneSnapshot.ts `drawRecord`): a
// reply's newer text reaches the transcript alone (useLiveRows.ts), and a running command's output, a thought,
// the running line and the open turn's rows each reach that row's component alone (RowFrame.tsx `RowContent`).
// Read off the pane, they stand still until something else draws it, often the turn's end. So the transcript
// says here what it drew, and `drawnNow` gives that with what moved since. Costs a page nobody reads one
// assignment a transcript commit.
import type { LiveLinePulse } from "../conversation/liveLinePulse";
import { PrefixFlatCache } from "../conversation/prefixFlatMap";
import { LIVE_THINKING } from "../conversation/turns";
import { lineCalledNow, liveCallLineHeard, liveOpenRows } from "../liveCallLine";
import { liveThoughtHeard, withLiveThought } from "../liveThought";
import { liveToolOutput, withLiveOutput } from "../liveToolOutput";
import type { AcpmuxRow } from "../model";
import { sameRowDraw } from "../virtualTranscriptModel";
import { sameList } from "./references";

type Drawn = {
  /// The pane's rows, and them as the transcript drew them (the streaming reply's newer text).
  readonly pane: readonly AcpmuxRow[];
  readonly rows: readonly AcpmuxRow[];
  /// What its running line hears each chunk by.
  readonly pulse: LiveLinePulse;
};

let drawn: Drawn | undefined;
const listeners = new Set<() => void>();
const tell = () => {
  for (const listener of listeners) listener();
};

/// The live transcript drew `next`; call what it returns once it no longer does.
export function keepDrawn(next: Drawn): () => void {
  drawn = next;
  tell();
  return () => {
    if (drawn === next) drawn = undefined;
  };
}

/// The live transcript's pulse, for a running line drawn outside it.
export const drawnPulse = (): LiveLinePulse | null => drawn?.pulse ?? null;

/// Runs `listener` when `drawnNow` may give other rows for the pane's same ones.
export function subscribeDrawnNow(listener: () => void): () => void {
  listeners.add(listener);
  const quiet = [
    liveToolOutput.subscribe(listener),
    liveThoughtHeard.subscribe(listener),
    liveCallLineHeard.subscribe(listener),
    liveOpenRows.subscribe(listener),
  ];
  return () => {
    listeners.delete(listener);
    for (const one of quiet) one();
  };
}

/// The rows whose component may draw a newer output or thought than the row has.
const running = new PrefixFlatCache<AcpmuxRow, AcpmuxRow>((row) =>
  row.items?.length && (row.streaming || row.items.some((item) => item.tool?.status === "in_progress")) ? [row] : [],
);
/// How far from the end the running line can sit (conversation/liveLinePulse.ts).
const LINE_TAIL = 8;
/// Each drawn row as it was last given, so one that did not move since is the same object.
const given = new WeakMap<AcpmuxRow, AcpmuxRow>();
let line: AcpmuxRow | undefined;

function rowNow(row: AcpmuxRow): AcpmuxRow {
  const now = withLiveThought(withLiveOutput(row));
  if (now === row) {
    given.delete(row);
    return row;
  }
  const last = given.get(row);
  if (last?.version === now.version) return last;
  given.set(row, now);
  return now;
}

/// The running line, the same object while it says the same: what only its clocks count from is the pulse's.
function lineNow(row: AcpmuxRow): AcpmuxRow {
  const now = lineCalledNow(row);
  if (!line || !sameRowDraw(line, now)) line = now;
  return line;
}

/// The pane's `rows` as its live transcript shows them now; `rows` themselves when it is not drawing them (a
/// subagent's view, a page with no chat).
export function drawnNow(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  if (!drawn || !sameList(drawn.pane, rows)) return rows;
  const shown = drawn.rows;
  const next = shown.slice();
  for (const [from, to] of liveOpenRows.moved()) {
    const at = shown.lastIndexOf(from);
    if (at >= 0) next[at] = rowNow(to);
  }
  for (const at of running.read(shown).from) if (next[at] === shown[at]) next[at] = rowNow(shown[at]!);
  for (let at = shown.length - 1; at >= Math.max(0, shown.length - LINE_TAIL); at -= 1)
    if (shown[at]!.id === LIVE_THINKING) next[at] = lineNow(shown[at]!);
  return next;
}
