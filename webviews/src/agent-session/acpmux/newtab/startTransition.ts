import type { ComposerAttachment } from "../attachments";

export type NewTabReturnedDraft = { text: string; attachments: ComposerAttachment[] };

/** Waits for a New Tab's host start before leaving the page. */
export async function startNewTabTransition<T>(
  start: () => Promise<T>,
  leave: () => void,
  isCurrent: () => boolean = () => true,
): Promise<T | undefined> {
  try {
    const result = await start();
    if (!isCurrent()) return undefined;
    leave();
    return result;
  } catch (error) {
    if (!isCurrent()) return undefined;
    // A refused start still needs to hand the prompt back to the chat composer.
    leave();
    throw error;
  }
}

/**
 * Picks the draft to restore when New Tab remounts after a failed start.
 * An empty chat composer (`{ text: "", attachments: [] }`) must not shadow the
 * sent draft or a prompt held back for a not-yet-mounted composer.
 */
export function pickReturnedNewTabDraft(
  sent: NewTabReturnedDraft | undefined,
  typed: NewTabReturnedDraft | undefined,
  heldBack: NewTabReturnedDraft[] | undefined,
): { draft: NewTabReturnedDraft | undefined; remaining: NewTabReturnedDraft[] | undefined } {
  const hasTyped = Boolean(typed?.text || typed?.attachments.length);
  const queue = heldBack ? [...heldBack] : undefined;
  if (sent && !hasTyped) {
    const copy =
      queue?.findIndex((draft) => draft.text === sent.text && draft.attachments.length === sent.attachments.length) ??
      -1;
    if (copy >= 0) queue!.splice(copy, 1);
    return { draft: sent, remaining: queue?.length ? queue : undefined };
  }
  const waiting = hasTyped ? typed : queue?.pop();
  return { draft: waiting, remaining: queue?.length ? queue : undefined };
}
