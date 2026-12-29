// A Stop pressed while the pane cannot reach acpmux is kept, not dropped. acpmux restarts on a new
// version mid-turn and resumes what it interrupted, and while the pane reconnects its Stop went
// nowhere: the client refuses a cancel on a closed socket (`direct.ts` `cancel`), the page's actions
// are gone until the next client connects, and the composer let the refusal go unseen. The turn
// went on as if Stop had never been pressed (Leo, 2026-10-29: "i literally can't stop you i clicked
// the stop button and it didnt do anything"). Now the composer says it is stopping, and the Stop
// goes out once the pane is connected to that chat again and that same turn runs: the turn acpmux
// resumed, or its automatic continuation (`P~resume-n` runs for `P`, direct.ts `promptRoot`).
// `session/cancel` stops whatever the chat runs, so a kept Stop never goes to another turn (a
// queued prompt that started meanwhile) and never goes while nothing runs.
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// What the kept Stop reads of the pane: the chat it shows, its connection (the snapshot's
/// `connection`, which also carries what a snapshot was emitted for: an event's kind, `history`),
/// whether it works and the prompt of the turn that runs (snapshot `turnPrompt`).
export type StopView = { sessionId?: string; connection: string; isWorking: boolean; turnPrompt?: string };

/// A Stop acpmux did not get: the chat and the turn (by its prompt) it was for, and whether the
/// pane must lose its connection before sending it again (it was refused while the pane still read
/// connected: the socket was closing, and a send now would be refused the same way).
export type KeptStop = { sessionId: string; turnPrompt?: string; awaitsDisconnect: boolean };

/// The pane reaches acpmux: any snapshot but a lost, opening or retrying connection's (App.tsx
/// `connected`, model.ts `connectionStatus`).
const reachable = (connection: string) =>
  connection !== "disconnected" && connection !== "reconnecting" && !connection.startsWith("connecting");

/// What to do with `kept` now. `keep`: wait (with `awaitsDisconnect` cleared once the pane read a
/// lost connection); `send`: the pane is connected to that chat again and the stopped turn runs;
/// `drop`: another chat shows, another turn runs, or the stopped turn ended while the pane stayed
/// connected.
export function keptStopStep(kept: KeptStop, view: StopView): { step: "keep" | "send" | "drop"; kept: KeptStop } {
  if (view.sessionId !== kept.sessionId) return { step: "drop", kept };
  if (!reachable(view.connection))
    return { step: "keep", kept: kept.awaitsDisconnect ? { ...kept, awaitsDisconnect: false } : kept };
  // Another turn runs (a prompt that waited, or one sent since), or one this pane cannot name: only
  // the stopped turn itself, known by its prompt, takes the session-wide cancel.
  if (view.isWorking && (!kept.turnPrompt || view.turnPrompt !== kept.turnPrompt)) return { step: "drop", kept };
  if (kept.awaitsDisconnect) return { step: view.isWorking ? "keep" : "drop", kept };
  // Back with nothing running: the stopped turn's continuation may still start (acpmux resumes it
  // after a wait), and the Stop goes then; a different turn starting drops it (above).
  if (!view.isWorking) return { step: "keep", kept };
  return { step: "send", kept };
}

/// Max wait for a closing socket to report a lost connection after a connectivity refusal while
/// `view.connection` still read reachable. Past this window, `useStopThroughReconnect` retries
/// `cancel` once without re-entering `awaitsDisconnect`, so Stop/Esc cannot stay locked forever.
// timeout: bounded fallback wait for a closing socket's disconnect snapshot before retrying cancel once so Stop/Esc cannot lock forever
export const AWAITS_DISCONNECT_TIMEOUT_MS = 3_000;

/// Whether a `cancel` rejection means the pane could not reach acpmux (so keeping Stop for the
/// reconnect makes sense), as opposed to a non-connectivity error like `browserDeviceError()` or
/// a non-transport refusal.
function isDisconnectRejection(error: unknown, pressed: StopView, now: StopView): boolean {
  const fields = error as { code?: unknown; reason?: unknown; details?: { reconnecting?: unknown } } | null;
  const reason = typeof fields?.reason === "string" ? fields.reason : undefined;
  if (reason?.startsWith("device.")) return false;
  const code = typeof fields?.code === "string" ? fields.code : undefined;
  if (code !== undefined) {
    if (
      code === "native.not_connected" ||
      code === "native.timed_out" ||
      code.startsWith("transport.") ||
      fields?.details?.reconnecting === true
    )
      return true;
    // When the page client is absent while disconnected, `callNative("chat.cancel")` may fall
    // through to the native host, which has no `chat.cancel` handler and replies `native.invalid_request`.
    return code === "native.invalid_request" && (!reachable(pressed.connection) || !reachable(now.connection));
  }
  return !reachable(pressed.connection) || !reachable(now.connection) || fields?.details?.reconnecting === true;
}

/// The composer's Stop: `cancel` now, and when it is refused for lost connectivity, the kept Stop
/// above. `stopping` says the composer shows the chat stopping meanwhile.
export function useStopThroughReconnect(
  view: StopView,
  cancel: () => Promise<unknown>,
): { stop: () => void; stopping: boolean } {
  const [kept, setKept] = useState<KeptStop>();
  const latest = useRef({ view, cancel });
  useLayoutEffect(() => {
    latest.current = { view, cancel };
  });
  const keepRefused = useCallback((pressed: StopView, error: unknown, allowAwaitDisconnect = true) => {
    const now = latest.current.view;
    if (!pressed.sessionId || now.sessionId !== pressed.sessionId) return;
    if (!isDisconnectRejection(error, pressed, now)) return;
    const awaitsDisconnect = reachable(now.connection);
    if (awaitsDisconnect && !allowAwaitDisconnect) return;
    setKept({
      sessionId: pressed.sessionId,
      turnPrompt: pressed.turnPrompt,
      awaitsDisconnect,
    });
  }, []);
  const stop = useCallback(() => {
    const pressed = latest.current.view;
    latest.current.cancel().then(
      () => setKept((current) => (current?.sessionId === pressed.sessionId ? undefined : current)),
      (error: unknown) => keepRefused(pressed, error),
    );
  }, [keepRefused]);
  const next = kept ? keptStopStep(kept, view) : undefined;
  const step = next?.step;
  const nextKept = next?.kept;
  useEffect(() => {
    if (!kept || !step) return;
    if (step === "keep") {
      if (nextKept && nextKept !== kept) {
        setKept(nextKept);
        return;
      }
      if (!kept.awaitsDisconnect) return;
      const nowAt = Date.now();
      const dueAt = nowAt + AWAITS_DISCONNECT_TIMEOUT_MS;
      let timer: ReturnType<typeof setTimeout> | undefined;
      let done = false;

      const clearPending = () => {
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
      };

      const fire = () => {
        if (done) return;
        done = true;
        stopVisibility();
        clearPending();
        setKept(undefined);
        const now = latest.current.view;
        if (
          now.sessionId !== kept.sessionId ||
          !now.isWorking ||
          !kept.turnPrompt ||
          now.turnPrompt !== kept.turnPrompt
        )
          return;
        latest.current.cancel().catch((error: unknown) => {
          keepRefused({ ...latest.current.view, sessionId: kept.sessionId, turnPrompt: kept.turnPrompt }, error, false);
        });
      };

      const arm = (delay: number) => {
        if (done || timer !== undefined) return;
        // timeout: bounded fallback wait for closing socket disconnect snapshot while page is visible
        timer = setTimeout(() => {
          timer = undefined;
          if (done || isPageHidden()) return;
          const remaining = dueAt - Date.now();
          if (remaining > 0) {
            arm(remaining);
            return;
          }
          fire();
        }, delay);
      };

      const stopVisibility = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) {
          clearPending();
          return;
        }
        const remaining = dueAt - Date.now();
        if (remaining > 0) arm(remaining);
        else fire();
      });

      if (!isPageHidden()) arm(AWAITS_DISCONNECT_TIMEOUT_MS);
      return () => {
        done = true;
        stopVisibility();
        clearPending();
      };
    }
    setKept(undefined);
    if (step === "send")
      latest.current.cancel().catch((error: unknown) => {
        keepRefused({ ...latest.current.view, sessionId: kept.sessionId, turnPrompt: kept.turnPrompt }, error);
      });
  }, [kept, step, nextKept, keepRefused]);
  return { stop, stopping: step === "keep" && view.isWorking };
}
