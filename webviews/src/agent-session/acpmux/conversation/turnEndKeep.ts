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
import { isThought } from "./thoughts";
import { isRunning } from "./toolGroups";
import { CLOSED_TURN_FOLD, isStopped, WORKED } from "./turns";

/// Rows of the running turn whose last thought the live view draws (thoughts.ts `keepLast`): the
/// last row, and any row the turns mark `live`. The walk stops at the turn's prompt, so it is bounded
/// by the running turn, never the chat.
export function liveThoughtRows(rows: readonly AcpmuxRow[]): Set<string> {
  const ids = new Set<string>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "user") break;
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
    if (row.kind === "user") break;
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
    if (row.kind === "user") return undefined;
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
    if (row.kind === "user") return stopped ? `${CLOSED_TURN_FOLD}${WORKED}-${row.id}` : undefined;
    if (row.kind === "turnSummary" && !stopped) {
      if (!isStopped(row)) return undefined;
      stopped = true;
    }
  }
  return undefined;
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

  /// The rows to draw as the live turn drew them in this pass, given whether the chat works. The
  /// pass that sees the turn end keeps the rows the live turn drew a thought in, and its footer.
  keptFor(session: string | undefined, working: boolean, rows: readonly AcpmuxRow[]): ReadonlySet<string> {
    if (session !== this.session) {
      this.session = session;
      this.working = working;
      this.live = new Set();
      this.ended = false;
      this.footerDue = false;
      this.clear();
    }
    if (working) {
      this.working = true;
      this.footerDue = false;
      this.live = new Set([...liveThoughtRows(rows), ...liveCallRows(rows)]);
      return this.kept;
    }
    if (this.working) {
      this.working = false;
      this.ended = true;
      this.footerDue = true;
      if (this.live.size > 0) this.kept = new Set([...this.kept, ...this.live]);
      this.live = new Set();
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
    return this.kept.size > 0 || this.folds.size > 0;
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
  }
}
