// The prompts sent from this pane, by row id: the thinking row that came with one takes the send's
// clock (`data-send-thinking`, conversation.css SEND-ENTRANCE), also when finished work stands
// between the two. Kept as VirtualTranscript's TranscriptView keeps them (`sentPromptIds`).

import { useLayoutEffect, useState } from "react";
import { type AcpmuxRow, isLineRow } from "../model";
import { ARRIVAL_TAIL, SENT_PROMPT_ID_LIMIT, rememberSentPromptId } from "../transcript/arrivals";

/// The rows of the last commit, taken after each commit and read by the renders before the next.
class LastCommit {
  constructor(private rows: readonly AcpmuxRow[]) {}

  take(rows: readonly AcpmuxRow[]) {
    this.rows = rows;
  }

  /// The rows drawn before the commit of `rows` at `sends` sends. It names both, so a render with
  /// other rows or another count of sends reads it again.
  before(_rows: readonly AcpmuxRow[], _sends: number): readonly AcpmuxRow[] {
    return this.rows;
  }
}

/**
 * The ids of the prompts sent here. `sends` counts a send before the client has its prompt's row, so
 * a bounded number of sends wait for their row: a prompt that arrives at the end while one waits is that send's.
 * `switched`: another chat is drawn, whose rows are no sends of this pane.
 */
const LOCAL_PREFIX = "local-";

function promptAliasOf(row: AcpmuxRow): string | undefined {
  if (row.promptId) return row.promptId;
  if (row.delivery?.promptId) return row.delivery.promptId;
  if (row.id.startsWith(LOCAL_PREFIX) && row.id.length > LOCAL_PREFIX.length) {
    return row.id.slice(LOCAL_PREFIX.length);
  }
  return undefined;
}

function rememberSentPromptRow(ids: Set<string>, row: AcpmuxRow): void {
  rememberSentPromptId(ids, row.id);
  const alias = promptAliasOf(row);
  if (alias && alias !== row.id) rememberSentPromptId(ids, alias);
}

export function useSentPrompts(rows: readonly AcpmuxRow[], sends: number, switched: boolean): ReadonlySet<string> {
  const [sentPromptIds, setSentPromptIds] = useState(() => {
    const initial = new Set<string>();
    // A brand-new chat mounts with its first prompt already pending: mark it so its send header
    // and thinking line land on the send clock without a delayed fade.
    for (let index = Math.max(0, rows.length - ARRIVAL_TAIL); index < rows.length; index += 1) {
      const row = rows[index];
      if (row?.kind === "user" && !isLineRow(row) && row.pending === true && (sends > 0 || row.queued !== undefined)) {
        rememberSentPromptRow(initial, row);
      }
    }
    return initial;
  });
  const [pendingCount, setPendingCount] = useState(0);
  // The sends last taken in, set while rendering (React's state adjustment on a prop change).
  const [sendsAt, setSendsAt] = useState(sends);
  if (sends !== sendsAt) setSendsAt(sends);
  // The rows of the last commit. A prompt's row that lands in the commit that raises `sends`, or
  // later, is an arrival; one drawn a commit before is not (a new chat's first prompt enters by the mount).
  const [committed] = useState(() => new LastCommit(rows));
  useLayoutEffect(() => {
    committed.take(rows);
  });
  if (switched) {
    if (pendingCount !== 0) setPendingCount(0);
    if (sentPromptIds.size === 0) return sentPromptIds;
    const none = new Set<string>();
    setSentPromptIds(none);
    return none;
  }
  let pending = pendingCount;
  let promptIds = sentPromptIds;
  if (sends > sendsAt) pending = Math.min(SENT_PROMPT_ID_LIMIT, pending + sends - sendsAt);
  else if (sends < sendsAt) pending = 0;
  // Preserve sent-prompt recognition when an optimistic `local-<promptId>` row is replaced by its
  // canonical `user-<seq>` row carrying `promptId` (or `delivery.promptId`), before matching new
  // sends so an identity hand-off never drops `data-send-thinking` / `sendTopRoom` or consumes a
  // later send's pending count.
  if (promptIds.size > 0) {
    for (let index = Math.max(0, rows.length - ARRIVAL_TAIL); index < rows.length; index += 1) {
      const row = rows[index];
      if (row?.kind !== "user" || isLineRow(row) || promptIds.has(row.id)) continue;
      const alias = promptAliasOf(row);
      if (alias && (promptIds.has(alias) || promptIds.has(`${LOCAL_PREFIX}${alias}`))) {
        if (promptIds === sentPromptIds) promptIds = new Set(sentPromptIds);
        rememberSentPromptRow(promptIds, row);
      }
    }
  }
  // Only a send that waits for its prompt's row has anything to match.
  if (pending > 0) {
    const previous = committed.before(rows, sends);
    const first = Math.max(0, previous.length - ARRIVAL_TAIL);
    const last = Math.min(rows.length, previous.length + ARRIVAL_TAIL);
    const indexes = new Set<number>();
    for (let index = first; index < last; index += 1) indexes.add(index);
    for (let index = Math.max(0, rows.length - ARRIVAL_TAIL); index < rows.length; index += 1) indexes.add(index);
    for (const index of indexes) {
      const row = rows[index];
      // A prompt matched to an earlier send takes no later send's place.
      if (
        pending > 0 &&
        row?.kind === "user" &&
        !isLineRow(row) &&
        row.id !== previous[index]?.id &&
        !promptIds.has(row.id)
      ) {
        if (promptIds === sentPromptIds) promptIds = new Set(sentPromptIds);
        rememberSentPromptRow(promptIds, row);
        pending -= 1;
      }
    }
  }
  if (promptIds !== sentPromptIds) setSentPromptIds(promptIds);
  if (pending !== pendingCount) setPendingCount(pending);
  return promptIds;
}
