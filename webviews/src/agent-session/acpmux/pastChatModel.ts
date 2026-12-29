// A chat that opened before it can resume here (cx-khns1): its folder is gone, or acpmux plans a
// terminal or a read-only transcript, so the pane holds a fresh chat. The handshake's `pastTurns`
// (acpmux's `_acpmux/chat_transcript`, read from the chat's own transcript) are drawn read-only
// where the new chat's hero would be, until the chat has a session.

export type PastTurn = { prompt: string; answer: string };

/// The handshake's `pastTurns`, malformed turns skipped; undefined when there are none.
export function readPastTurns(value: unknown): PastTurn[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const turns: PastTurn[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const turn = value[i] as { prompt?: unknown; answer?: unknown } | null | undefined;
    if (typeof turn?.prompt === "string") {
      turns.push({ prompt: turn.prompt, answer: typeof turn.answer === "string" ? turn.answer : "" });
    }
  }
  return turns.length > 0 ? turns : undefined;
}
