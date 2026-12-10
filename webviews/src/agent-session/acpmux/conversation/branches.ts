// Fork edit lineage: Edit and resend forks the chat before the prompt and sends the edited text in
// the fork. When editing a fork's own first prompt (after its `forked` boundary), `forkAnchor`
// resolves the parent chat and turn so subsequent edits stay siblings of the original chat rather
// than nesting forks of forks.
import type { AcpmuxRow } from "../model";
import type { AcpmuxSessionEntry } from "../sessionList";
import { findSession } from "../sessionIndex";

const userSeq = (row: AcpmuxRow) => (row.kind === "user" ? Number(row.id.slice("user-".length)) : Number.NaN);

/// The chat's first prompt after `seq`.
const firstPromptAfter = (rows: readonly AcpmuxRow[], seq: number) =>
  rows.find((row) => userSeq(row) > seq && row.text && !row.failed && !row.pending && !row.queued);

/// The open fork's first own prompt (after its `forked` boundary), with the chat and turn it was
/// forked at: editing it again forks that chat there, so every edit stays a sibling.
export function forkAnchor(
  chat: string | undefined,
  rows: readonly AcpmuxRow[],
  sessions: readonly AcpmuxSessionEntry[],
  forkedAtSeq: number | undefined,
): { row: AcpmuxRow; parentId: string; forkSeq: number } | undefined {
  const self = findSession(sessions, chat);
  if (!self?.parentId || self.forkSeq === undefined || forkedAtSeq === undefined) return undefined;
  const row = firstPromptAfter(rows, forkedAtSeq);
  return row && { row, parentId: self.parentId, forkSeq: self.forkSeq };
}
