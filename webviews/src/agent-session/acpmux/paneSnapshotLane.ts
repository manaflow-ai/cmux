// Draws a direct-client snapshot at once, or as a transition a key can go before (App.tsx snapshot callback).
//
// A non-chunk snapshot redraws the whole pane (transcript, composer chrome, Session Info). As a default-lane
// update it rendered in one piece and keys typed meanwhile waited for it (24% of renderer main-thread time keys
// waited while a reply streamed, bench/shared-renderer-typing.bench.ts --trace). As a transition React renders
// it in 5 ms slices with input between them.
//
// While a transition is pending nothing shows until React commits it whole: rows, follow/pin to bottom, fold set
// and scroll position stay the last committed snapshot's, and the list places, measures and scrolls once, on
// commit. The streaming row's draw (streamingRow.ts) is a transition too, so rows and live row commit in one
// render and the live row's `drawnText` matches the row under it. Updates keep order: a later snapshot always
// wins, including over a pending one an urgent draw overtook.
//
// Urgent (at once): the first snapshot, another chat's (chat switch), and one carrying what the person just did
// (sent prompt's row, queued or steered prompt, stop). The composer redraws at once too, so a sent message never
// leaves the composer a frame ahead of the transcript.
import { startTransition } from "react";
import type { AcpmuxRow, AcpmuxSnapshot } from "./model";
import { sameValue } from "./session-info/sameValue";
import { turnPhase } from "./turnPhase";
import { holdSettle, releaseSettle } from "./paneSettle";

/// The last row the person wrote, scanning back from the end (a sent prompt is appended there, so it reads a few rows).
function lastUserRow(rows: readonly AcpmuxRow[]): AcpmuxRow | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) if (rows[index]!.kind === "user") return rows[index];
  return undefined;
}

function sameIds(a: readonly { id: string }[] | undefined, b: readonly { id: string }[] | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let index = 0; index < a.length; index += 1) if (a[index]!.id !== b[index]!.id) return false;
  return true;
}

function sameList(a: readonly string[] | undefined, b: readonly string[] | undefined): boolean {
  if (a === b) return true;
  if ((a?.length ?? 0) !== (b?.length ?? 0)) return false;
  for (let index = 0; index < (a?.length ?? 0); index += 1) if (a![index] !== b![index]) return false;
  return true;
}

/// Whether `next` draws at once rather than as a transition; `drawn` is the snapshot last set (undefined before the first).
export function drawsAtOnce(drawn: AcpmuxSnapshot | undefined, next: AcpmuxSnapshot): boolean {
  if (!drawn) return true;
  // A chat switch, or a new chat's first frame.
  if (drawn.sessionId !== next.sessionId) return true;
  // A sent prompt: its row (pending, delivered, failed), queue place, steer.
  const before = lastUserRow(drawn.rows);
  const after = lastUserRow(next.rows);
  if (before?.id !== after?.id || before?.pending !== after?.pending || before?.failed !== after?.failed) return true;
  if (!sameIds(drawn.queue, next.queue)) return true;
  if (!sameList(drawn.waitingSteers, next.waitingSteers) || drawn.newestOwnSteer !== next.newestOwnSteer) return true;
  // A stop the person asked for.
  if (drawn.stopping !== next.stopping) return true;
  // Older history the reader scrolled up to: a page landed above the first row, or the counts the transcript sizes
  // the room above the rows from. Each scroll frame's urgent render restarted a pending transition, so a dragged
  // scroll drew none of the page until it stopped: 15 to 28 blank frames a drag where #45749 had 0
  // (bench/transcript-scroll-up.bench.ts MODE=drag; Leo, 2026-11-22: "scrolling.. bit of blank screening
  // when the content loads").
  if (olderHistoryMoved(drawn, next)) return true;
  // Turn starts/ends or link up/down: Send, Stop and the line above follow the turn's phase, and a deferred phase
  // lets the composer's state move its buttons a frame before the matching snapshot (agentStart.gallery.ts slow-start).
  if (turnPhase(drawn) !== turnPhase(next)) return true;
  // A pick the person made (harness, model, effort, config options, access mode) coming back from the daemon: the
  // chip shows the pick until the call settles, so a deferred echo would flash the old value (agent-pane-picks-hold.test.ts).
  if (!samePicks(drawn.summary, next.summary)) return true;
  return false;
}

/// Whether `next` changes the history above the rows: a new first row, more or less left to load, or the counts
/// the room above is sized from. O(1).
function olderHistoryMoved(drawn: AcpmuxSnapshot, next: AcpmuxSnapshot): boolean {
  return (
    drawn.rows[0]?.id !== next.rows[0]?.id ||
    drawn.canLoadOlder !== next.canLoadOlder ||
    drawn.noOlderTurns !== next.noOlderTurns ||
    drawn.turnWindowHistory !== next.turnWindowHistory ||
    drawn.historyFrom !== next.historyFrom ||
    drawn.promptCount !== next.promptCount ||
    (drawn.earlierPrompts?.length ?? 0) !== (next.earlierPrompts?.length ?? 0)
  );
}

type Summary = AcpmuxSnapshot["summary"];

function samePicks(a: Summary, b: Summary): boolean {
  if (a === b) return true;
  if (a?.harness !== b?.harness || a?.model !== b?.model) return false;
  if (a?.modes?.currentModeId !== b?.modes?.currentModeId) return false;
  const left = a?.configOptions;
  const right = b?.configOptions;
  if (left === right) return true;
  if ((left?.length ?? 0) !== (right?.length ?? 0)) return false;
  for (let index = 0; index < (left?.length ?? 0); index += 1) {
    if (left![index]!.id !== right![index]!.id || left![index]!.currentValue !== right![index]!.currentValue)
      return false;
  }
  return true;
}

/// Whether the pane has an uncommitted transition draw. While it has, a running command's output skips the pane
/// (liveToolOutput.ts): that store is read in sync renders, so an entry told from the pending rows would leave the
/// committed row without its newer output until commit. The output goes through the pane's draw, which React folds
/// into the pending one.
///
/// A record that would redraw the pane while one is pending waits (`owe`): on commit the newest record goes through
/// the pane's bypasses from what that draw drew, and redraws only if none takes it. Before, each set restarted the
/// pending transition and every record redrew the whole pane: 347 of 969 pane renders in a replay window under load
/// (bench replay-under-load RENDERS=1, `miss:…|pending`; goal renderer-main-busy).
export class PendingPaneDraw {
  private rows: readonly AcpmuxRow[] | undefined;
  private owed: (() => void) | undefined;
  get pending(): boolean {
    return this.rows !== undefined;
  }
  /// The pane set `next` (urgent: at once, overtaking any pending draw and what it owed).
  drew(next: AcpmuxSnapshot, urgent: boolean): void {
    this.rows = urgent ? undefined : next.rows;
    if (urgent) {
      this.owed = undefined;
      releaseSettle(this);
    } else holdSettle(this);
  }
  /// Runs once the pending draw commits; the newest replaces earlier ones.
  owe(then: () => void): void {
    this.owed = then;
  }
  /// The pane stopped: it owes nothing.
  forget(): void {
    this.owed = undefined;
    releaseSettle(this);
  }
  /// The pane committed `snapshot` (its layout effect).
  committed(snapshot: AcpmuxSnapshot): void {
    if (snapshot.rows !== this.rows) return;
    this.rows = undefined;
    // Live stores' news first (paneSettle.ts), then the owed record.
    releaseSettle(this);
    const owed = this.owed;
    this.owed = undefined;
    owed?.();
  }
}

/// Runs `draw` (the pane's `setSnapshot` of `next`) at once or as a transition, given the last-set `drawn`, and records it in `pending`.
export function drawPaneSnapshot(
  drawn: AcpmuxSnapshot | undefined,
  next: AcpmuxSnapshot,
  pending: PendingPaneDraw,
  draw: () => void,
): void {
  const urgent = drawsAtOnce(drawn, next);
  pending.drew(next, urgent);
  if (urgent) draw();
  else startTransition(draw);
}

/// `next` with each member holding the same data as `drawn`'s kept as `drawn`'s object, or `drawn` itself when all
/// do: a resent snapshot with nothing changed (same peers, repeated summary, a restored chat's several opens)
/// redraws nothing, and unchanged members keep identity so memos, Session Info and row layout are not rebuilt.
/// Stops at the first difference; free for members that are the same object.
///
/// Kept members go in `aliases` (`KeptMembers`) so the client's later snapshots, still holding its object, read as the drawn one.
export function keepDrawnMembers(drawn: AcpmuxSnapshot, next: AcpmuxSnapshot, aliases?: KeptMembers): AcpmuxSnapshot {
  if (drawn === next) return drawn;
  const before = drawn as unknown as Record<string, unknown>;
  const after = next as unknown as Record<string, unknown>;
  let kept: Record<string, unknown> | undefined;
  let changed = false;
  for (const key in after) {
    if (!Object.prototype.hasOwnProperty.call(after, key)) continue;
    const value = after[key];
    if (Object.is(before[key], value)) continue;
    if (sameValue(before[key], value)) {
      if (!kept) kept = { ...after };
      kept[key] = before[key];
      aliases?.keep(key, value, before[key]);
    } else changed = true;
  }
  if (!changed) {
    for (const key in before) {
      if (!Object.prototype.hasOwnProperty.call(before, key)) continue;
      if (!(key in after) && before[key] !== undefined) {
        changed = true;
        break;
      }
    }
  }
  if (!changed) return drawn;
  return (kept ?? after) as unknown as AcpmuxSnapshot;
}

/// Members `keepDrawnMembers` kept as the drawn object while the client holds another with the same data; the pane reads them so from then on (`adopt`).
///
/// Every one-row path (streamedOnly.ts, liveToolOutput.ts `sameButRows`) compares other members by identity with
/// what the pane drew. The client sometimes publishes a new equal object (permission state after a refresh, rebuilt
/// queue or subagent views); then every streamed chunk differed by that member, missed every one-row path and
/// redrew the whole pane. The composer typing bench's WebKit L1 window (1,500 rows) drew the pane 161 times; 86
/// differed only by equal `permissionGroups`, `queue` and `subagentViews`, each making a typed key wait.
export class KeptMembers {
  private readonly kept = new Map<string, { client: unknown; drawn: unknown }>();
  /// The pane drew `drawn` for `key` where the client sent `client`, holding the same data.
  keep(key: string, client: unknown, drawn: unknown): void {
    if (key === "rows") return;
    this.kept.set(key, { client, drawn });
  }
  /// `next` with each member still the client's object (one the pane kept another for) read as the kept one. A member the client changed drops its entry. O(kept members).
  adopt(next: AcpmuxSnapshot): AcpmuxSnapshot {
    if (this.kept.size === 0) return next;
    const after = next as unknown as Record<string, unknown>;
    let adopted: Record<string, unknown> | undefined;
    for (const [key, { client, drawn }] of this.kept) {
      const value = after[key];
      if (Object.is(value, client)) {
        if (!adopted) adopted = { ...after };
        adopted[key] = drawn;
      } else if (!Object.is(value, drawn)) this.kept.delete(key);
    }
    return (adopted ?? next) as unknown as AcpmuxSnapshot;
  }
  /// Another chat, or the pane stopped: nothing drawn stands for the client's objects.
  clear(): void {
    this.kept.clear();
  }
}
