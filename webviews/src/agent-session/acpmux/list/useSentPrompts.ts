// The prompts sent from this pane, by row id: the thinking row that came with one takes the send's
// clock (`data-send-thinking`, conversation.css SEND-ENTRANCE), also when finished work stands
// between the two. Kept as VirtualTranscript's TranscriptView keeps them (`sentPromptIds`).

import { useLayoutEffect, useState } from "react";
import { type AcpmuxRow, isLineRow } from "../model";
import { ARRIVAL_TAIL, PROMPT_LANDED_TAIL, SENT_PROMPT_ID_LIMIT, rememberSentPromptId } from "../transcript/arrivals";

const LOCAL_PROMPT_PREFIX = "local-";

/// The canonical `promptId` linking an optimistic `local-<promptId>` row to its settled canonical
/// `user-<seq>` row across echo, reconnect, or replay.
export function canonicalPromptId(row: AcpmuxRow): string | undefined {
  if (typeof row.promptId === "string" && row.promptId.length > 0) return row.promptId;
  if (typeof row.delivery?.promptId === "string" && row.delivery.promptId.length > 0) return row.delivery.promptId;
  if (row.id.startsWith(LOCAL_PROMPT_PREFIX) && row.id.length > LOCAL_PROMPT_PREFIX.length) {
    return row.id.slice(LOCAL_PROMPT_PREFIX.length);
  }
  return undefined;
}

export type SentPromptsState = {
  ids: Set<string>;
  /// Canonical `promptId`s whose optimistic `local-<promptId>` row was sent here and has not yet
  /// been matched to a settled canonical `user-<seq>` row id.
  unsettledCanonical: Set<string>;
  pendingCount: number;
  sendsAt: number;
};

export function initialSentPromptsState(rows: readonly AcpmuxRow[], sends: number): SentPromptsState {
  const ids = new Set<string>();
  const unsettledCanonical = new Set<string>();
  // A brand-new chat mounts with its first prompt already pending: mark it so its send header
  // and thinking line land on the send clock without a delayed fade.
  for (let index = Math.max(0, rows.length - ARRIVAL_TAIL); index < rows.length; index += 1) {
    const row = rows[index];
    if (row?.kind === "user" && !isLineRow(row) && row.pending === true && (sends > 0 || row.queued !== undefined)) {
      rememberSentPromptId(ids, row.id);
      if (row.id.startsWith(LOCAL_PROMPT_PREFIX)) {
        const pid = canonicalPromptId(row);
        if (pid) rememberSentPromptId(unsettledCanonical, pid);
      }
    }
  }
  return { ids, unsettledCanonical, pendingCount: 0, sendsAt: sends };
}

export function reconcileSentPrompts(
  state: SentPromptsState,
  rows: readonly AcpmuxRow[],
  previous: readonly AcpmuxRow[],
  sends: number,
  switched: boolean,
): SentPromptsState {
  if (switched) {
    if (
      state.ids.size === 0 &&
      state.unsettledCanonical.size === 0 &&
      state.pendingCount === 0 &&
      state.sendsAt === sends
    ) {
      return state;
    }
    return {
      ids: state.ids.size === 0 ? state.ids : new Set<string>(),
      unsettledCanonical: state.unsettledCanonical.size === 0 ? state.unsettledCanonical : new Set<string>(),
      pendingCount: 0,
      sendsAt: sends,
    };
  }
  let pending = state.pendingCount;
  let promptIds = state.ids;
  let unsettled = state.unsettledCanonical;
  if (sends > state.sendsAt) pending = Math.min(SENT_PROMPT_ID_LIMIT, pending + sends - state.sendsAt);
  else if (sends < state.sendsAt) pending = 0;

  // Carry optimistic `local-<promptId>` membership onto its canonical `user-<seq>` row id when the
  // row settles, even when `pending === 0`, so `data-send-thinking` and `sendTopRoom` survive settle.
  if (unsettled.size > 0) {
    const floor = Math.max(0, rows.length - PROMPT_LANDED_TAIL);
    for (let index = rows.length - 1; index >= floor; index -= 1) {
      const row = rows[index];
      if (!row || row.kind !== "user" || isLineRow(row)) continue;
      const pid = canonicalPromptId(row);
      if (!pid || !unsettled.has(pid)) continue;
      if (!promptIds.has(row.id)) {
        if (promptIds === state.ids) promptIds = new Set(state.ids);
        rememberSentPromptId(promptIds, row.id);
      }
      if (!row.id.startsWith(LOCAL_PROMPT_PREFIX)) {
        if (unsettled === state.unsettledCanonical) unsettled = new Set(state.unsettledCanonical);
        unsettled.delete(pid);
        if (unsettled.size === 0) break;
      }
    }
  }

  // Only a send that waits for its prompt's row has anything to match.
  if (pending > 0) {
    const first = Math.max(0, previous.length - ARRIVAL_TAIL);
    const last = Math.min(rows.length, previous.length + ARRIVAL_TAIL);
    const tailStart = Math.max(0, rows.length - ARRIVAL_TAIL);
    const matchIndex = (index: number) => {
      const row = rows[index];
      // A prompt matched to an earlier send takes no later send's place.
      if (
        pending > 0 &&
        row?.kind === "user" &&
        !isLineRow(row) &&
        row.id !== previous[index]?.id &&
        !promptIds.has(row.id)
      ) {
        if (promptIds === state.ids) promptIds = new Set(state.ids);
        rememberSentPromptId(promptIds, row.id);
        if (row.id.startsWith(LOCAL_PROMPT_PREFIX)) {
          const pid = canonicalPromptId(row);
          if (pid) {
            if (unsettled === state.unsettledCanonical) unsettled = new Set(state.unsettledCanonical);
            rememberSentPromptId(unsettled, pid);
          }
        }
        pending -= 1;
      }
    };
    for (let index = first; index < last && pending > 0; index += 1) matchIndex(index);
    for (let index = tailStart; index < rows.length && pending > 0; index += 1) {
      if (index >= first && index < last) continue;
      matchIndex(index);
    }
  }

  if (
    promptIds === state.ids &&
    unsettled === state.unsettledCanonical &&
    pending === state.pendingCount &&
    sends === state.sendsAt
  ) {
    return state;
  }
  return { ids: promptIds, unsettledCanonical: unsettled, pendingCount: pending, sendsAt: sends };
}

/// The rows and reconciled prompt state of the last commit, saved after each commit so the next
/// render computes `reconcileSentPrompts` on Pass 1 with zero render-phase `setState` retries.
class SentPromptsHolder {
  rows: readonly AcpmuxRow[];
  state: SentPromptsState;

  constructor(rows: readonly AcpmuxRow[], state: SentPromptsState) {
    this.rows = rows;
    this.state = state;
  }

  commit(rows: readonly AcpmuxRow[], state: SentPromptsState): void {
    this.rows = rows;
    this.state = state;
  }
}

/**
 * The ids of the prompts sent here. `sends` counts a send before the client has its prompt's row, so
 * a bounded number of sends wait for their row: a prompt that arrives at the end while one waits is that send's.
 * `switched`: another chat is drawn, whose rows are no sends of this pane.
 */
export function useSentPrompts(rows: readonly AcpmuxRow[], sends: number, switched: boolean): ReadonlySet<string> {
  // The rows and prompt state of the last commit. A prompt's row that lands in the commit that
  // raises `sends`, or later, is an arrival; one drawn a commit before is not (a new chat's first
  // prompt enters by the mount).
  const [holder] = useState(() => new SentPromptsHolder(rows, initialSentPromptsState(rows, sends)));
  const next = reconcileSentPrompts(holder.state, rows, holder.rows, sends, switched);
  useLayoutEffect(() => {
    holder.commit(rows, next);
  }, [holder, rows, next]);
  return next.ids;
}
