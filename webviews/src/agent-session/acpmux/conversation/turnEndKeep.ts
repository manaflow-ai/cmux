// A turn's end moves nothing on screen, for the reader following it too (Leo, 2026-12-09: "thinking..
// then you stream your text response. and it completes. then your thinking disappears. then your
// response's icons appear. ok. There's layout shift. we need to prevent layout shifts on all manner
// of completions.").
//
// The end took three things out from under a reader at the latest row, in the commit that ended the
// turn:
//   - the live turn's thought, which a level without thoughts (Normal) keeps only while the chat
//     works (thoughts.ts `keepLast`);
//   - the live line's slot, when the turn ended with nothing to copy (cancelled, interrupted before
//     it spoke, an empty answer): its footer is empty (turns.ts isEmptyFooter) and takes no height,
//     so the bottom lost the slot the live line held for the footer (transcriptGrid.ts
//     MARK_FOOTER_SLOT);
//   - the rows the end's folds close (turnEndFold.ts plays that fold as motion, but rows on screen
//     still left, and the reply under them moved);
//   - and the other way, the rows a stopped turn's fold opens (turns.ts `turnFoldOpensOpen`): the
//     live turn drew it closed, and the end opened it over the reply.
// A scrolled-up reader already kept the folds in place (turnEndHold.ts). Now every reader keeps all
// three: whatever the end would take off the screen stays drawn as the live turn drew it (rows marked
// `turnEndKept`, folds held open), and goes once it is off the screen, where a pinned bottom (or a
// scrolled-up reader's anchor) keeps everything in view still. The turn's "Worked for" still always
// closes (Lucas, 2026-11-11), never under the reader's eyes.
import type { AcpmuxRow } from "../model";
import { SUBAGENT_DONE } from "../subagents/subagentRows";
import { opensTurn } from "../turnStart";
import { messageRunRowId } from "./messageRuns";
import { isThought } from "./thoughts";
import { isRunning } from "./toolGroups";
import { CLOSED_TURN_FOLD, isStopped, WORKED } from "./turns";

/// Work rows a closed turn fold tucks away: tool calls/thoughts, completed/stopped subagent and
/// background-command ends, and subagent replies back to the parent.
const isFoldableWork = (row: AcpmuxRow): boolean =>
  row.kind === "activity" ||
  (row.kind === SUBAGENT_DONE && row.subagents?.[0]?.state !== "failed") ||
  (row.kind === "backgroundTask" &&
    (row.backgroundTask?.state === "completed" || row.backgroundTask?.state === "stopped")) ||
  (row.kind === "user" && row.incoming?.kind === "message" && row.incoming.message.lineOrigin === "subagent");

/// Rows of the running turn whose last thought the live view draws (thoughts.ts `keepLast`): the
/// last row, and any row the turns mark `live`. The walk stops at the turn's prompt, so it is bounded
/// by the running turn, never the chat.
export function liveThoughtRows(rows: readonly AcpmuxRow[]): Set<string> {
  const ids = new Set<string>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (opensTurn(row)) break;
    if ((index === rows.length - 1 || row.live === true) && row.items?.some(isThought)) ids.add(row.id);
  }
  return ids;
}

/// The running turn's call rows, each drawn on its own line while it runs (turns.ts `codexRuns`):
/// the end joins them into run lines (turns.ts `mergeShortNotes`, `foldRun`). The walk stops at the
/// turn's prompt.
export function liveCallRows(rows: readonly AcpmuxRow[]): Set<string> {
  const ids = new Set<string>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (opensTurn(row)) break;
    // A running call draws in the live line, not as a row of its own (`codexRuns`): it is not kept.
    if (
      row.kind === "activity" &&
      row.items?.some((item) => item.tool !== undefined) &&
      !row.items.some((item) => item.tool !== undefined && isRunning(item.tool))
    )
      ids.add(row.id);
  }
  return ids;
}

/// The last turn's footer (its `turnSummary`), if it came: the walk stops at the turn's prompt.
export function endedFooter(rows: readonly AcpmuxRow[]): string | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (opensTurn(row)) return undefined;
    if (row.kind === "turnSummary") return row.id;
  }
  return undefined;
}

/// The key that keeps the last turn's fold closed when the turn stopped (cancelled or interrupted):
/// a stopped turn's fold opens by default (turns.ts `turnFoldOpensOpen`), the live turn drew it
/// closed. Undefined for any other end.
export function stoppedFoldClosed(rows: readonly AcpmuxRow[]): string | undefined {
  let stopped = false;
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (opensTurn(row)) return stopped ? `${CLOSED_TURN_FOLD}${WORKED}-${row.id}` : undefined;
    if (row.kind === "turnSummary" && !stopped) {
      if (!isStopped(row)) return undefined;
      stopped = true;
    }
  }
  return undefined;
}

/// The ended turn's work rows (activity rows, back to its prompt) the reader never had on screen
/// while it ran (`drawn`), save those the live turn drew in its own lines (`live`): the running
/// turn folds its work under a closed "Working for" (liveTurnWork.experiment.ts `folded`) and its
/// live line says what it does now, so a thought, or a call stopped mid-run, draws as no row of
/// its own; the end's "Worked for" opened them over the reply (Thinking opens it, and a stopped
/// turn's fold opens). `seen`: the turn's rows that were on screen, which the hold watches.
export function undrawnTurnRows(
  rows: readonly AcpmuxRow[],
  drawn: ReadonlySet<string>,
  live: ReadonlySet<string>,
): { hidden: Set<string>; seen: Set<string> } {
  const hidden = new Set<string>();
  const seen = new Set<string>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (opensTurn(row)) break;
    if (drawn.has(row.id) || drawn.has(messageRunRowId(row.id))) seen.add(row.id);
    else if (isFoldableWork(row) && !live.has(row.id)) hidden.add(row.id);
  }
  return { hidden, seen };
}

/// `rows` without the rows in `hidden`: an ended turn draws only the rows its live turn drew until
/// they are off screen (`TurnEndKeep.hidden`).
export function withoutTurnEndHidden(rows: AcpmuxRow[], hidden: ReadonlySet<string>): AcpmuxRow[] {
  if (hidden.size === 0) return rows;
  return rows.filter((row) => !hidden.has(row.id));
}

/// What one chat's turn end keeps on screen, until it is off it.
export class TurnEndKeep {
  private session: string | undefined;
  private working = false;
  /// The running turn's rows that draw their thought, read on each working pass.
  private live: ReadonlySet<string> = new Set();
  /// The turn ended before its footer came: the next passes look for it.
  private footerDue = false;
  /// Set by the pass that saw the turn end; taken once by the pane's shaping (`takeEnded`).
  private ended = false;
  /// Ended turns' rows drawn as the live turn drew them (`turnEndKept`: thoughts.ts
  /// `withTurnEndKept`): its thought rows, and its footer, which keeps the live line's slot.
  kept: ReadonlySet<string> = new Set();
  /// Folds the end would have closed over rows on screen, held open.
  folds: ReadonlySet<string> = new Set();
  /// The rows those folds keep on screen: the hold lets go once none is on screen.
  private watched: ReadonlySet<string> = new Set();
  /// Every row the running turn had on screen, read on each working pass (`onScreen`).
  private drawn: Set<string> = new Set();
  /// Ended turns' work rows the reader never saw while they ran (`undrawnTurnRows`), drawn as the
  /// live turn drew them (as no row) until what was on screen is off it.
  hidden: ReadonlySet<string> = new Set();

  /// The rows to draw as the live turn drew them in this pass, given whether the chat works. The
  /// pass that sees the turn end keeps the rows the live turn drew a thought in, and its footer.
  /// `onScreen`: the rows on screen now (VirtualTranscript `onScreenNow`), the live turn's drawn rows.
  keptFor(
    session: string | undefined,
    working: boolean,
    rows: readonly AcpmuxRow[],
    onScreen?: readonly string[] | null,
  ): ReadonlySet<string> {
    if (session !== this.session) {
      this.session = session;
      this.working = working;
      this.live = new Set();
      this.drawn = new Set();
      this.ended = false;
      this.footerDue = false;
      this.clear();
    }
    if (working) {
      if (!this.working) this.drawn = new Set();
      if (onScreen) for (const id of onScreen) this.drawn.add(id);
      this.working = true;
      this.footerDue = false;
      this.live = new Set([...liveThoughtRows(rows), ...liveCallRows(rows)]);
      return this.kept;
    }
    if (this.working) {
      this.working = false;
      this.ended = true;
      this.footerDue = true;
      if (onScreen) for (const id of onScreen) this.drawn.add(id);
      // When the live turn reported what was on screen (`this.drawn`), only rows that were actually
      // drawn on screen stay in `live`/`kept`. Under default `liveTurnWork: "folded"`, completed tool
      // calls (e.g. `send_message`) were never drawn on screen, so they must stay hidden at turn end
      // instead of popping into a held-open Worked for and causing a layout shift.
      const live =
        this.drawn.size > 0
          ? new Set([...this.live].filter((id) => this.drawn.has(id) || this.drawn.has(messageRunRowId(id))))
          : this.live;
      if (live.size > 0) this.kept = new Set([...this.kept, ...live]);
      // Only a pass that knows what was on screen hides anything: with no transcript to read, the
      // end draws as it shapes.
      const { hidden, seen } =
        this.drawn.size > 0
          ? undrawnTurnRows(rows, this.drawn, live)
          : { hidden: new Set<string>(), seen: new Set<string>() };
      if (hidden.size > 0) {
        this.hidden = new Set([...this.hidden, ...hidden]);
        this.watched = new Set([...this.watched, ...seen]);
      }
      this.live = new Set();
      this.drawn = new Set();
    }
    if (this.footerDue) {
      const footer = endedFooter(rows);
      if (footer !== undefined) {
        this.footerDue = false;
        this.kept = new Set([...this.kept, footer]);
        // A stopped turn's fold stays closed as the live turn drew it, while its footer is on screen.
        const closed = stoppedFoldClosed(rows);
        if (closed !== undefined) this.folds = new Set([...this.folds, closed]);
      }
    }
    return this.kept;
  }

  /// True once, in the pass after the turn ended.
  takeEnded(): boolean {
    const ended = this.ended;
    this.ended = false;
    return ended;
  }

  /// Holds `keys` open while any of `rows` stays on screen.
  hold(keys: readonly string[], rows: readonly string[]): void {
    if (keys.length === 0) return;
    this.folds = new Set([...this.folds, ...keys]);
    this.watched = new Set([...this.watched, ...rows]);
  }

  /// Whether anything is kept.
  get holding(): boolean {
    return this.kept.size > 0 || this.folds.size > 0 || this.hidden.size > 0;
  }

  /// The reader toggled a turn's "Worked for" fold: drops any turn-end hold on that fold and clears
  /// hidden undrawn work rows so closing a held-open fold collapses on the first click, and opening
  /// a closed fold reveals all tucked work rows immediately.
  releaseFold(id: string): "closed" | "released" | false {
    const closedKey = `${CLOSED_TURN_FOLD}${id}`;
    const wasHeldOpen = this.folds.has(id);
    const wasHeldClosed = this.folds.has(closedKey);
    if (!wasHeldOpen && !wasHeldClosed && this.hidden.size === 0) return false;
    if (wasHeldOpen || wasHeldClosed) {
      const next = new Set(this.folds);
      next.delete(id);
      next.delete(closedKey);
      this.folds = next;
    }
    if (this.hidden.size > 0) this.hidden = new Set();
    return wasHeldOpen ? "closed" : "released";
  }

  /// Lets go of what is kept once no kept or watched row is on screen (`onScreen`, the rows truly in
  /// view, read while the reader is at the latest row). True when it let go: the pane shapes again.
  release(onScreen: readonly string[] | null | undefined): boolean {
    if (!this.holding || !onScreen) return false;
    for (const id of onScreen) if (this.watched.has(id) || this.kept.has(id)) return false;
    this.clear();
    return true;
  }

  private clear(): void {
    this.kept = new Set();
    this.folds = new Set();
    this.watched = new Set();
    this.hidden = new Set();
  }
}
