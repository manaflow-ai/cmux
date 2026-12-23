// Whether a prompt's action row offers Edit and Fork, now or once its turn ends (UserBubble.tsx; the app's Metal transcript,
// metalRows/actions.ts).
import type { AcpmuxRow } from "../model";
import { resendsItself } from "./promptDeliveryModel";

/** What a prompt's actions are read from besides its row. */
export type ActionTurns = {
  /** Each editable prompt's turn before it, which its edit forks through (editPrompt.ts); undefined: the chat edits none. */
  edits: ReadonlyMap<string, number> | undefined;
  /** Each answered prompt's own turn, which its Fork goes through. */
  turns: ReadonlyMap<string, number> | undefined;
  /** The turn a fork may go through; undefined: the chat forks none. */
  forks: "any" | number | undefined;
};

export type PromptActions = {
  /** The turn an edit forks through; undefined: it cannot be edited now. */
  through: number | undefined;
  /** Edit comes when its turn ends. */
  keepsEdit: boolean;
  forkThrough: number | undefined;
  /** Its agent forks only from its latest reply. */
  forksLater: boolean;
  /** Fork comes when its turn ends. */
  keepsFork: boolean;
};

export function promptActions(row: AcpmuxRow, { edits, turns, forks }: ActionTurns): PromptActions {
  const through = edits?.get(row.id);
  const own = turns?.get(row.id);
  const forkThrough = own !== undefined && (forks === "any" || own === forks) ? own : undefined;
  // A prompt whose turn has not ended yet gets Edit and Fork when it ends (editPrompt.ts: both read
  // the turn summary after it). Until then they draw dimmed in their places and say why, so the row
  // never widens and Copy never jumps left as the turn ends (snappy-bench `compaction`: a `/compact`
  // turn ends within its watch), and the row's last glyph still ends on the bubble's edge. Their
  // places were invisible boxes before, which left the shown age and Copy two buttons short of the
  // bubble's edge under every prompt of a running turn (https://github.com/manaflow-ai/cmux/issues/74115).
  const awaitsTurn = own === undefined && !row.failed && !row.queued;
  return {
    through,
    keepsEdit:
      awaitsTurn && through === undefined && edits !== undefined && row.steer === undefined && Boolean(row.text),
    forkThrough,
    forksLater: forks !== undefined && own !== undefined && forkThrough === undefined,
    keepsFork: awaitsTurn && forks !== undefined,
  };
}

/** A failed prompt has no row, but one that goes again by itself. */
export const hasPromptActions = (row: AcpmuxRow): boolean => !row.failed || resendsItself(row.delivery);
