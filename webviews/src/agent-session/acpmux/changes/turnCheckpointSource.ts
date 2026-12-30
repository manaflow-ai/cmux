// Where a turn's checkpoint pair comes from: acpmux records the checkpoint it took before the
// prompt and the one it took when the turn ended on the turn's `turn_result` (checkpointId,
// endCheckpointId), and the session host diffs the pair (`git.checkpoint.diff`). The answer has
// the shape `TurnCheckpointWire` names (turnCheckpoint.ts).
import { endsTurn } from "../diff";
import type { AcpmuxRow } from "../model";
import { opensTurn } from "../turnStart";
import type { TurnCheckpointWire } from "./turnCheckpoint";

/// A turn's checkpoints as acpmux recorded them: `from` is null when acpmux could not take the
/// starting checkpoint (the prompt went anyway), and `to` is absent when it took no end one.
export type SummaryCheckpoint = { from: string | null; to?: string; reason?: string };

const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0);

/// The checkpoints on a `turn_result` message, or undefined from an acpmux that records none.
export function readSummaryCheckpoint(message: unknown): SummaryCheckpoint | undefined {
  if (!message || typeof message !== "object" || !("checkpointId" in message)) return undefined;
  const raw = message as Record<string, unknown>;
  const from = text(raw.checkpointId) ?? null;
  const to = text(raw.endCheckpointId);
  const reason = text(raw.checkpointError);
  const checkpoint: SummaryCheckpoint = { from };
  if (to !== undefined) checkpoint.to = to;
  if (reason !== undefined) checkpoint.reason = reason;
  return checkpoint;
}

/// Diffs checkpoint `from` against `to` on the session host.
export type CheckpointDiff = (from: string, to: string) => Promise<unknown>;

/// One turn's checkpoint pair, for the turn that `rowId` starts. A turn a prompt sent now stopped
/// and went on under it has a summary for each part: the pair runs from the first part's start to
/// the end of the part that ended the turn. A turn that has not ended is
/// refused (the pane asks only once it ends). A summary without checkpoint fields comes from an
/// agent that records none: unsupported. An ended turn without both checkpoints has no pair
/// (null): the working tree now also holds later turns and the user's edits.
export async function readTurnFromRows(
  rows: readonly AcpmuxRow[],
  rowId: string,
  diff: CheckpointDiff,
): Promise<TurnCheckpointWire> {
  const ended = endedTurn(rows, rowId);
  // l10n-allow: a caller's bug (it asks before the turn ends), never shown
  if (!ended) throw new Error("The turn has not ended");
  if (ended === "unsupported") return { unsupported: true };
  const checkpoint = ended;
  if (!checkpoint.from || !checkpoint.to) return null;
  const value = await diff(checkpoint.from, checkpoint.to);
  const raw = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  return {
    checkpoint_id: `${checkpoint.from}..${checkpoint.to}`,
    // A checkpoint that left files out (too large, over its file limit), or a read that left
    // files out (max_files), leaves the pair incomplete, so the view keeps the tool calls' edits.
    complete: raw.complete === true && count(raw.files_omitted) === 0,
    diff: value,
  };
}

function endedTurnAt(rows: readonly AcpmuxRow[], index: number): SummaryCheckpoint | "unsupported" | undefined {
  let start = index;
  while (start > 0 && !opensTurn(rows[start]!)) start -= 1;
  let end = index + 1;
  const len = rows.length;
  while (end < len && !opensTurn(rows[end]!)) end += 1;
  let firstSummary: AcpmuxRow | undefined;
  let endingSummary: AcpmuxRow | undefined;
  for (let i = start; i < end; i += 1) {
    const row = rows[i]!;
    if (row.kind !== "turnSummary") continue;
    if (firstSummary === undefined) firstSummary = row;
    if (!row.continued) {
      endingSummary = row;
      break;
    }
  }
  if (!endingSummary) return undefined;
  const endCheckpoint = endingSummary.checkpoint;
  if (!endCheckpoint) return "unsupported";
  return { from: (firstSummary!.checkpoint ?? endCheckpoint).from, to: endCheckpoint.to };
}

/// The checkpoints of the ended turn holding `rowId`, as `readTurnFromRows` pairs them: undefined
/// before the turn ends, "unsupported" from an acpmux that records none.
function endedTurn(rows: readonly AcpmuxRow[], rowId: string): SummaryCheckpoint | "unsupported" | undefined {
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.id === rowId) return endedTurnAt(rows, i);
  }
  return undefined;
}

/// The checkpoint pair of the ended turn holding `rowId`, the one `readTurnFromRows` diffs;
/// undefined when the turn has not ended or has no pair. The diff tab shows it as Last turn.
export function turnCheckpointPair(
  rows: readonly AcpmuxRow[],
  rowId: string,
): { from: string; to: string } | undefined {
  const ended = endedTurn(rows, rowId);
  if (!ended || ended === "unsupported" || !ended.from || !ended.to) return undefined;
  return { from: ended.from, to: ended.to };
}

/// The pair of the chat's latest ended turn (the header's Changes offers it as Last turn).
export function latestTurnCheckpointPair(rows: readonly AcpmuxRow[]): { from: string; to: string } | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    if (endsTurn(rows[index]!)) {
      const ended = endedTurnAt(rows, index);
      if (!ended || ended === "unsupported" || !ended.from || !ended.to) return undefined;
      return { from: ended.from, to: ended.to };
    }
  }
  return undefined;
}
