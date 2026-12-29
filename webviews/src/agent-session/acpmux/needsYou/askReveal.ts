// Ask about this for another chat's ask (Needs you's row, the Needs your input pill): the pane that
// shows that chat asks it, as its own row would.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// The `revealTurn` value the host hands the pane that shows a chat when Needs you in another pane
/// asked about one of its asks (`chat.asks.open {ask}`, AgentPaneAskOpen.swift `askReveal`):
/// `ask:{"sessionId":…,"turnId":…,"question":…}`. Leo 2026-10-20: "have an option to go to the
/// source, or like have an option to maybe even make a side chat to just ask like, okay, but what is
/// going on here?" The relay starts a side chat (`_acpmux/btw`) only for the chat a pane shows, so
/// the asking pane cannot; this one can. Only the host makes it: a link's turn is a bare token
/// (DeepLink `isToken`), and a `message=` link's value has its own prefix.
export const ASK_REVEAL = "ask:";

export type RevealedAsk = { sessionId: string; turnId?: string; question: string };

/// The ask a reveal names, or undefined for any other reveal (or a malformed one).
export function revealedAsk(value: string): RevealedAsk | undefined {
  if (!value.startsWith(ASK_REVEAL)) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(value.slice(ASK_REVEAL.length));
  } catch {
    return undefined;
  }
  if (!parsed || typeof parsed !== "object") return undefined;
  const { sessionId, turnId, question } = parsed as Record<string, unknown>;
  if (typeof sessionId !== "string" || !sessionId) return undefined;
  if (typeof question !== "string" || !question.trim()) return undefined;
  return typeof turnId === "string" && turnId ? { sessionId, question, turnId } : { sessionId, question };
}

/// How long a just-opened pane may take to connect and show the chat before the ask is dropped.
export const ASK_REVEAL_WAIT_MS = 15_000;
const ASK_REVEAL_STEP_MS = 100;

function sleepVisible(ms: number): Promise<void> {
  return new Promise((resolve) => {
    const nowAt = Date.now();
    const dueAt = nowAt + ms;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;

    const finish = () => {
      if (done) return;
      done = true;
      stopVisibility();
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      resolve();
    };

    const arm = (delay: number) => {
      if (done || timer !== undefined) return;
      // timeout: poll revealed-ask readiness while page is visible
      timer = setTimeout(() => {
        timer = undefined;
        if (done || isPageHidden()) return;
        const remaining = dueAt - Date.now();
        if (remaining > 0) {
          arm(remaining);
          return;
        }
        finish();
      }, delay);
    };

    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) {
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        return;
      }
      const remaining = dueAt - Date.now();
      if (remaining > 0) arm(remaining);
      else finish();
    });

    if (!isPageHidden()) arm(ms);
  });
}

/// Starts the side chat once this pane shows the ask's chat with its client connected (`ready`), at
/// most `waitMs` after the reveal: a tab the host just opened gets the reveal with its handshake,
/// before it connects. A pane that never shows that chat (the person moved it to another) asks
/// nothing. Resolves whether it asked; a refused ask rejects, for the caller to say so.
export async function runRevealedAsk(
  ask: RevealedAsk,
  {
    ready,
    sideSession,
    waitMs = ASK_REVEAL_WAIT_MS,
    stepMs = ASK_REVEAL_STEP_MS,
  }: {
    ready: (sessionId: string) => boolean;
    sideSession: (sessionId: string, question: string) => Promise<unknown>;
    waitMs?: number;
    stepMs?: number;
  },
): Promise<boolean> {
  const deadline = Date.now() + waitMs;
  while (!ready(ask.sessionId)) {
    if (Date.now() >= deadline) return false;
    await sleepVisible(stepMs);
  }
  await sideSession(ask.sessionId, ask.question);
  return true;
}
