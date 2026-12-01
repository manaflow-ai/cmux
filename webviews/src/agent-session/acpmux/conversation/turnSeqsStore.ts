import { createContext, useContext, useSyncExternalStore } from "react";
import { TurnActionsContext } from "./turnActions";

/// The per-turn numbers a prompt bubble or turn footer reads: the latest completed turn (`latestForkSeq`,
/// the only Fork target unless `forkAny`), each prompt's own turn (`promptTurns`) and each editable
/// prompt's edit turn (`editableTurns`). All three move on every turn end. Inside TurnActions they made
/// its context value new each time, so a turn end's one urgent commit re-rendered every mounted
/// UserBubble, TurnFooter and RewindButton (ask-e926132fbb). Kept here instead, each row selects its own
/// number and re-renders only when that number changes.
export type TurnSeqs = {
  forkSeq: number | undefined;
  promptTurns: ReadonlyMap<string, number> | undefined;
  editSeqs: ReadonlyMap<string, number> | undefined;
};

export class TurnSeqsStore {
  private seqs: TurnSeqs;
  private readonly listeners = new Set<() => void>();

  constructor(seqs: TurnSeqs) {
    this.seqs = seqs;
  }

  get = (): TurnSeqs => this.seqs;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };

  set(seqs: TurnSeqs): void {
    const now = this.seqs;
    if (now.forkSeq === seqs.forkSeq && now.promptTurns === seqs.promptTurns && now.editSeqs === seqs.editSeqs) return;
    this.seqs = seqs;
    for (const listener of [...this.listeners]) listener();
  }
}

/// Provided by the pane (App.tsx). Unset where rows draw alone (tests, galleries): TurnActions'
/// `forkSeq`, `promptTurns` and `edit.seqs` stand in.
export const TurnSeqsContext = createContext<TurnSeqsStore | undefined>(undefined);

const unsubscribed = () => () => undefined;

function useSelected<T>(select: (seqs: TurnSeqs) => T, fallback: T): T {
  const store = useContext(TurnSeqsContext);
  const snapshot = () => (store === undefined ? undefined : select(store.get()));
  const selected = useSyncExternalStore(store?.subscribe ?? unsubscribed, snapshot, snapshot);
  return store ? (selected as T) : fallback;
}

/// Whether turn `seq` is the latest completed turn.
export function useIsForkSeq(seq: number | undefined): boolean {
  const given = useContext(TurnActionsContext).forkSeq;
  return useSelected((seqs) => seq !== undefined && seqs.forkSeq === seq, seq !== undefined && given === seq);
}

/// Prompt `rowId`'s own turn, its bubble's Fork target.
export function usePromptTurn(rowId: string): number | undefined {
  const given = useContext(TurnActionsContext).promptTurns;
  return useSelected((seqs) => seqs.promptTurns?.get(rowId), given?.get(rowId));
}

/// The turn an edit of prompt `rowId` forks through; undefined when it is not editable.
export function useEditTurn(rowId: string): number | undefined {
  const given = useContext(TurnActionsContext).edit?.seqs;
  return useSelected((seqs) => seqs.editSeqs?.get(rowId), given?.get(rowId));
}
