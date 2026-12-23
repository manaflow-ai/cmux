// Switching a chat's account mid-session asks first. The switch keeps the conversation, model and
// effort (acpmux restarts the agent on the new account and resumes the same session), but it drops
// the prompt cache, stops the running turn and ends what runs below the chat, so the person confirms
// it (AccountSwitchDialog.tsx). A chat with no message yet has none of that to lose and never asks.
import { useCallback, useEffect, useRef, useState } from "react";
import type { AcpmuxSnapshot } from "./model";

/// The two accounts as the picker names them; `from` is absent when the chat's own is not known.
export type AccountSwitchNames = { from?: string; to: string };

/// The chat has a message (a deferred New Tab chat draws its start row before any prompt) or runs a turn.
export function chatStarted(snapshot: Pick<AcpmuxSnapshot, "rows" | "summary" | "isWorking">): boolean {
  return (
    snapshot.isWorking ||
    (snapshot.summary?.turnCount ?? 0) > 0 ||
    snapshot.rows.some((row) => row.kind !== "sessionStart")
  );
}

export type AccountSwitchAsk = AccountSwitchNames & { sessionId: string; answer(confirmed: boolean): void };

/// The one open ask, and `confirmSwitch` for the picker (chatAccounts.ts). Undefined: nothing to
/// confirm, switch now. A second ask, another chat shown or the pane closing answers no.
export function useAccountSwitchAsk(snapshot: Pick<AcpmuxSnapshot, "rows" | "summary" | "isWorking" | "sessionId">) {
  const [ask, setAsk] = useState<AccountSwitchAsk>();
  const latest = useRef(snapshot);
  latest.current = snapshot;
  const open = useRef<AccountSwitchAsk | undefined>(undefined);
  const confirmSwitch = useCallback((sessionId: string, names: AccountSwitchNames): Promise<boolean> | undefined => {
    if (!chatStarted(latest.current)) return undefined;
    open.current?.answer(false);
    return new Promise((resolve) => {
      const next: AccountSwitchAsk = {
        ...names,
        sessionId,
        answer(confirmed) {
          if (open.current === next) {
            open.current = undefined;
            setAsk(undefined);
          }
          resolve(confirmed);
        },
      };
      open.current = next;
      setAsk(next);
    });
  }, []);
  const shown = snapshot.sessionId;
  useEffect(() => () => open.current?.answer(false), [shown]);
  return { ask, confirmSwitch };
}
