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
import { drawnThoughtCounts, drawnTurnRows } from "../drawnRows";
import { isQuietThought, isThought, mergeThoughts } from "./thoughts";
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

/// Takes out of `drawn` the running turn's activity rows the transcript's last draw (`last`,
/// drawnRows.ts `drawnTurnRows`) no longer drew. The walk stops at the turn's prompt.
export function forgetUndrawn(
  drawn: Set<string>,
  rows: readonly AcpmuxRow[],
  last: ReadonlySet<string> | undefined,
): void {
  if (!last) return;
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "user") break;
    if (row.kind === "activity" && !last.has(row.id)) drawn.delete(row.id);
  }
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
    if (row.kind === "user") break;
    if (drawn.has(row.id)) seen.add(row.id);
    else if (row.kind === "activity" && !live.has(row.id)) hidden.add(row.id);
  }
  return { hidden, seen };
}

/// The calls still running in the last turn when it ended (`in_progress`, never `pending`: a call
/// waiting on its permission draws its own row): a Stop, or an error, cut them. While the turn ran,
/// the live line named each call and no row drew it (turns.ts `codexRuns`, `lineCall`), so the end
/// draws them as it did (as no line) until they are off screen (`TurnEndKeep.cut`). The walk stops at
/// the turn's prompt.
export function cutCalls(rows: readonly AcpmuxRow[]): Set<string> {
  const ids = new Set<string>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "user") break;
    if (row.kind !== "activity") continue;
    for (const item of row.items ?? []) if (item.tool?.status === "in_progress") ids.add(item.tool.id);
  }
  return ids;
}

/// How many thoughts a row draws once done at a level that shows them (thoughts.ts `shapeRow`): its
/// consecutive thoughts merged, the quiet ones left out.
/// One count per row object, so a working pass reads only the rows its snapshot changed.
export function drawnThoughts(row: AcpmuxRow): number {
  if (row.kind !== "activity" || !row.items?.some(isThought)) return 0;
  const known = thoughtCounts.get(row);
  if (known !== undefined) return known;
  let count = 0;
  for (const item of mergeThoughts(row.items)) if (isThought(item) && !isQuietThought(item)) count += 1;
  thoughtCounts.set(row, count);
  return count;
}
const thoughtCounts = new WeakMap<AcpmuxRow, number>();

/// The running turn's activity rows with the thoughts each drew, back to its prompt: the end compares
/// them with the thoughts its rows draw (`TurnEndKeep.late`). `drawn`: what the transcript last drew
/// of each row (drawnRows.ts `drawnThoughtCounts`), never more than the row holds (`drawnThoughts`).
/// A row the transcript drew with fewer thoughts than it holds counts those: live, a thought the open
/// read found (turns.ts `withoutReadWork`) draws nothing while the turn runs, and the end drew it into
/// the call's row the reader saw (Thinking, 32 to 84 px on a DEV build).
export function liveThoughtCounts(
  rows: readonly AcpmuxRow[],
  drawn: ReadonlyMap<string, number> = drawnThoughtCounts(),
): Map<string, number> {
  const counts = new Map<string, number>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "user") break;
    if (row.kind !== "activity") continue;
    const holds = drawnThoughts(row);
    const drew = drawn.get(row.id);
    counts.set(row.id, drew === undefined ? holds : Math.min(holds, drew));
  }
  return counts;
}

/// The ended turn's rows the reader had on screen (`drawn`) that draw more thoughts than the live turn
/// drew in them (`live`, `liveThoughtCounts`): a thought, or its words past the quiet rule, that reached
/// the pane only with the end. Each with the count the live turn drew. The walk stops at the prompt.
export function lateThoughtRows(
  rows: readonly AcpmuxRow[],
  live: ReadonlyMap<string, number>,
  drawn: ReadonlySet<string>,
): Map<string, number> {
  const late = new Map<string, number>();
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "user") break;
    const had = live.get(row.id);
    if (had === undefined || !drawn.has(row.id)) continue;
    if (drawnThoughts(row) > had) late.set(row.id, had);
  }
  return late;
}

/// The version a row takes while the end leaves its cut calls out, past any acpmux gives it, so the
/// memoized row draws the shorter row, and draws the whole one again once the end lets go.
const CUT_VERSION = 1_000_000_000;

/// `row`'s items with only its first `keep` drawn thoughts (`drawnThoughts`): the thoughts the live
/// turn drew in it. Its quiet thoughts stay (they draw nothing), its calls stay.
function withFirstThoughts(items: NonNullable<AcpmuxRow["items"]>, keep: number): NonNullable<AcpmuxRow["items"]> {
  let seen = 0;
  return mergeThoughts(items).filter((item) => !isThought(item) || isQuietThought(item) || (seen += 1) <= keep);
}

/// `rows` with the rows in `hidden` held at zero height (`turnEndHidden`), without the calls in `cut`
/// (`cutCalls`), and the rows in `late` with only the thoughts the live turn drew in them
/// (`lateThoughtRows`): an ended turn draws only what its live turn drew until it is off screen
/// (`TurnEndKeep.hidden`, `TurnEndKeep.cut`, `TurnEndKeep.late`). A row that had only cut calls
/// keeps them: dropping it could leave its turn's fold empty, and the fold's header with it.
export function withoutTurnEndHidden(
  rows: AcpmuxRow[],
  hidden: ReadonlySet<string>,
  cut: ReadonlySet<string> = new Set(),
  late: ReadonlyMap<string, number> = new Map(),
): AcpmuxRow[] {
  if (hidden.size === 0 && cut.size === 0 && late.size === 0) return rows;
  const out: AcpmuxRow[] = [];
  for (const row of rows) {
    // Kept in its turn at zero height, not dropped: the turn's fold, and the header the live turn
    // drew over it, stay where they were.
    if (hidden.has(row.id)) {
      out.push({ ...row, turnEndHidden: true, version: row.version + CUT_VERSION });
      continue;
    }
    const items = (cut.size > 0 || late.size > 0) && row.kind === "activity" ? row.items : undefined;
    let kept = items?.filter((item) => item.tool === undefined || !cut.has(item.tool.id));
    if (kept && kept.length === 0) kept = items;
    const keep = late.get(row.id);
    if (kept && keep !== undefined) kept = withFirstThoughts(kept, keep);
    out.push(
      items && kept && kept.length > 0 && (kept.length < items.length || keep !== undefined)
        ? { ...row, items: kept, version: row.version + CUT_VERSION }
        : row,
    );
  }
  return out;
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
  /// Calls the turn's end cut (`cutCalls`): the live line named them and no row drew them, so the
  /// ended turn leaves them out until what was on screen is off it.
  cut: ReadonlySet<string> = new Set();
  /// The running turn's activity rows and the thoughts each drew, read on each working pass.
  private liveThoughts: ReadonlyMap<string, number> = new Map();
  /// Ended turns' rows on screen whose thought reached the pane only with the end
  /// (`lateThoughtRows`), each with the thoughts the live turn drew in it: they draw those until what
  /// was on screen is off it.
  late: ReadonlyMap<string, number> = new Map();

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
      this.liveThoughts = new Map();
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
      this.liveThoughts = liveThoughtCounts(rows);
      return this.kept;
    }
    if (this.working) {
      this.working = false;
      this.ended = true;
      this.footerDue = true;
      if (onScreen) for (const id of onScreen) this.drawn.add(id);
      // A row the turn drew once and no more is not one the reader sees: at Normal a thought drew as
      // its own row (32 px) before its call came out, the call took the row into the live line, and
      // the end drew it back under the reader (Leo, 2026-12-09: "we need to prevent layout shifts on
      // all manner of completions"). It is held as the live turn last drew it, as no row.
      forgetUndrawn(this.drawn, rows, drawnTurnRows());
      // A live row keeps its thought only where the reader saw it drawn: at Normal the live line
      // named the thought and no row drew it, so the end draws none either.
      const seenLive = this.drawn.size > 0 ? new Set([...this.live].filter((id) => this.drawn.has(id))) : this.live;
      if (seenLive.size > 0) this.kept = new Set([...this.kept, ...seenLive]);
      // Only a pass that knows what was on screen hides anything: with no transcript to read, the
      // end draws as it shapes.
      const { hidden, seen } =
        this.drawn.size > 0
          ? undrawnTurnRows(rows, this.drawn, seenLive)
          : { hidden: new Set<string>(), seen: new Set<string>() };
      if (hidden.size > 0) {
        this.hidden = new Set([...this.hidden, ...hidden]);
        this.watched = new Set([...this.watched, ...seen]);
      }
      // The call a Stop cut stays as the live turn drew it, in no line: drawing it now grew its row
      // under the reader (Thinking, the thought's row), or added one (Normal) (Leo, 2026-12-09: "we
      // need to prevent layout shifts on all manner of completions").
      const cut = cutCalls(rows);
      if (cut.size > 0) {
        this.cut = new Set([...this.cut, ...cut]);
        this.watched = new Set([...this.watched, ...seen]);
      }
      // A thought that reached the pane only with the end stays out of the row the reader saw drawn
      // without it: drawing it now opened the row under the reader (Thinking, 32 to 84 px on a DEV
      // build) (Leo, 2026-12-09: "we need to prevent layout shifts on all manner of completions").
      if (this.drawn.size > 0) {
        // The last working draw is what the reader saw: a turn's last working pass shapes before the
        // transcript draws it, so its counts are read again here (drawnRows.ts `drawnThoughtCounts`).
        const drew = drawnThoughtCounts();
        const counts = new Map(
          [...this.liveThoughts].map(([id, count]) => [id, Math.min(count, drew.get(id) ?? count)]),
        );
        const late = lateThoughtRows(rows, counts, this.drawn);
        if (late.size > 0) {
          this.late = new Map([...this.late, ...late]);
          this.watched = new Set([...this.watched, ...seen]);
        }
      }
      this.live = new Set();
      this.liveThoughts = new Map();
      this.drawn = new Set();
    }
    if (this.footerDue) {
      const footer = endedFooter(rows);
      if (footer !== undefined) {
        this.footerDue = false;
        this.kept = new Set([...this.kept, footer]);
        // A stopped turn's fold stays closed as the live turn drew it, while its footer is on screen.
        const closed = stoppedFoldClosed(rows);
        if (closed !== undefined) {
          this.folds = new Set([...this.folds, closed]);
        }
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
    return this.kept.size > 0 || this.folds.size > 0 || this.hidden.size > 0 || this.cut.size > 0 || this.late.size > 0;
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
    this.cut = new Set();
    this.late = new Map();
  }
}
