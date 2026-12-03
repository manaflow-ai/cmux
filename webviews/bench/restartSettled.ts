// l10n-allow-file: bench numbers, not shipped UI.
// Restart to settled, from one relaunch's painted frames (bench/first-load-after-restart.bench.ts): when the chat
// first showed content, when it settled (the live chat, read from the daemon, is on screen and nothing in view
// moves after), and how many shifts after the first content there were and how far they moved. Leo, 2026-11-22:
// "get that gui agent chat sped up to be nearly as fast as the terminal coming back ... essentially lickety split
// instantly rendered properly, in the right place". Pure, so test/restart-settled.test.ts checks it without a
// browser.
import { type FrameMetrics, type FrameRecord, MOVE_TOLERANCE_PX } from "../src/agent-session/acpmux/firstLoadFrames";

export type RestartSettled = {
  /// The first frame with a transcript row in view, ms from navigation.
  firstContentMs: number | null;
  /// The later of: the live page showing the newest answer, and the first frame of the final state (nothing in view
  /// moves, comes or goes after it). Null when the live chat never showed.
  settledMs: number | null;
  /// Frames after the first content in which something in view moved or was replaced.
  shifts: number;
  /// The furthest a row in both frames or the composer moved in one of those frames, in CSS px (a replaced row
  /// counts as a shift but not here).
  shiftPxMax: number;
  /// The sum of those moves over every shift frame, in CSS px.
  shiftPxSum: number;
  /// Rows that were in view in some frame and are not in view in the last one: drawn, then folded away,
  /// replaced or pushed out (Leo, 2026-11-22: "this rush and barrage of tool calls and message on a sort of
  /// renewed-load of chats. but they get folded/hidden anyways").
  goneRows: number;
  /// Frames that showed at least one of those rows.
  goneFrames: number;
  /// Rows that went into a fold the last frame still draws closed (a "Worked for" over them): there
  /// behind its chevron, so not gone (``goneRows``).
  foldedRows: number;
  /// Error rows (a notice, a failed turn's card) drawn and then not in the last frame, folded or not.
  /// Never more than 0: an error stays drawn where it is (Leo, 2026-11-30: "THERE WAS A FUCKIGN ERROR
  /// MESSAGE AND THEN IT FUCKING DISAPPEARED ... EITHER KEEP THE RENDER OR REMOVE THE SPACE").
  errorsGone: number;
  /// Shift frames from the frame the running turn ended in (``turnEndFrame``) on: with `turnEnds`, how
  /// much the turn's fold moved what the reader had in view.
  turnEndShifts: number;
};

/// The id prefix of a turn's "Worked for" row (turns.ts `WORKED`), the fold rows of its turn go into.
const WORKED_ROW = "worked-";

/// The rows in view in some frame and not in the last one, and the frames that showed any of them. A row
/// whose words a last-frame row shows is that row under another id (the copy's v1 rows before the row
/// store's), not a gone one. With `turnEnds` (an open turn the run ends) the running turn's own lines, its
/// header and thinking line (turns.ts `working-<prompt>`, `thinking-live`), are not counted: they end with the turn
/// for a watcher too, and what is measured is the work the reload drew that the turn's fold takes away.
///
/// A row drawn under a turn's "Worked for" row (the nearest one above it in its frame, with no prompt
/// between) that the last frame still draws is folded, not gone: it is behind that fold's chevron. An
/// error row (`error`) that is not in the last frame is counted in `errors` whether it folded or not.
export function goneRows(
  frames: FrameRecord[],
  turnEnds = false,
): { rows: number; frames: number; folded: number; errors: number } {
  const last = frames.at(-1);
  if (!last) return { rows: 0, frames: 0, folded: 0, errors: 0 };
  const final = new Set(last.rows.map((row) => row.id));
  const finalText = new Set(last.rows.map((row) => row.text).filter((text) => !!text));
  const gone = new Set<string>();
  const folded = new Set<string>();
  const errors = new Set<string>();
  let shown = 0;
  for (const frame of frames) {
    let any = false;
    let fold: string | undefined;
    for (const row of frame.rows) {
      if (row.id.startsWith(WORKED_ROW)) fold = row.id;
      else if (row.id.startsWith("user-")) fold = undefined;
      if (final.has(row.id) || (row.text && finalText.has(row.text)) || (turnEnds && liveTurnLine(row.id))) continue;
      if (row.error) errors.add(row.id);
      if (!row.error && fold !== undefined && final.has(fold)) {
        folded.add(row.id);
        continue;
      }
      gone.add(row.id);
      any = true;
    }
    if (any) shown += 1;
  }
  for (const id of gone) folded.delete(id);
  return { rows: gone.size, frames: shown, folded: folded.size, errors: errors.size };
}

/// The index of the frame the running turn ended in: the first frame after the last one that drew the
/// turn's own header or thinking line (``liveTurnLine``), or undefined when no frame drew one or the
/// last frame still does (the turn never ended).
export function turnEndFrame(frames: readonly FrameRecord[]): number | undefined {
  let lastLive = -1;
  frames.forEach((frame, index) => {
    if (frame.rows.some((row) => liveTurnLine(row.id))) lastLive = index;
  });
  return lastLive < 0 || lastLive === frames.length - 1 ? undefined : lastLive + 1;
}

/// A shift that is only the running turn's live line giving way to what ended it (firstLoadFrames.ts
/// `bottom row X replaced by Y`): the turn's end itself, as a watcher sees it, not a move under the reader.
const liveLineEnded = (why: string) => {
  const replaced = /^bottom row (\S+) replaced by /.exec(why);
  return replaced !== null && liveTurnLine(replaced[1]!);
};

/// A shift that is only a row drawn under the bottom one while nothing in view moved
/// (firstLoadFrames.ts `bottom row X replaced by Y` with X still drawn where it was): the turn's footer
/// landing in the space the live line kept, rendered in place, not a move under the reader.
const drawnInPlace = (frames: readonly FrameRecord[], index: number, why: string) => {
  const replaced = /^bottom row (\S+) replaced by /.exec(why);
  const before = frames[index - 1];
  const after = frames[index];
  if (!replaced || !before || !after) return false;
  const held = before.rows.find((row) => row.id === replaced[1]);
  const still = after.rows.find((row) => row.id === replaced[1]);
  return !!held && !!still && Math.abs(held.top - still.top) <= MOVE_TOLERANCE_PX && movedPx(before, after) === 0;
};

/// The running turn's own header or thinking line (turns.ts WORKING, THINKING), not its work.
export const liveTurnLine = (id: string) => id.startsWith("working-") || id === "thinking-live";

/// How far anything in view moved from `before` to `after`: rows by id, the composer's top and height.
export function movedPx(before: FrameRecord, after: FrameRecord): number {
  let most = 0;
  const tops = new Map(before.rows.map((row) => [row.id, row.top]));
  for (const row of after.rows) {
    const top = tops.get(row.id);
    if (top !== undefined) most = Math.max(most, Math.abs(top - row.top));
  }
  if (before.composer && after.composer)
    most = Math.max(
      most,
      Math.abs(before.composer.top - after.composer.top),
      Math.abs(before.composer.height - after.composer.height),
    );
  return most > MOVE_TOLERANCE_PX ? most : 0;
}

export function restartSettled(
  frames: FrameRecord[],
  metrics: FrameMetrics,
  liveLatestMs: number | null,
  turnEnds = false,
): RestartSettled {
  let shiftPxMax = 0;
  let shiftPxSum = 0;
  for (const { index } of metrics.shiftAt) {
    const px = movedPx(frames[index - 1]!, frames[index]!);
    shiftPxMax = Math.max(shiftPxMax, px);
    shiftPxSum += px;
  }
  const gone = goneRows(frames, turnEnds);
  const ended = turnEnds ? turnEndFrame(frames) : undefined;
  const settledMs = liveLatestMs === null ? null : Math.max(liveLatestMs, metrics.finalFirstPaintMs ?? liveLatestMs);
  return {
    firstContentMs: metrics.firstContentMs,
    settledMs,
    shifts: metrics.shiftFrames,
    shiftPxMax: Math.round(shiftPxMax * 10) / 10,
    shiftPxSum: Math.round(shiftPxSum * 10) / 10,
    goneRows: gone.rows,
    goneFrames: gone.frames,
    foldedRows: gone.folded,
    errorsGone: gone.errors,
    turnEndShifts:
      ended === undefined
        ? 0
        : metrics.shiftAt.filter(
            ({ index, why }) => index >= ended && !liveLineEnded(why) && !drawnInPlace(frames, index, why),
          ).length,
  };
}
