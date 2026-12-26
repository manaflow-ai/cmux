/// `cmux move` in a terminal takes a chat to Cloud while a tab still shows it here. That tab goes on in the chat's
/// Cloud chat, as after the button (cloudV2Moves.ts): only that tab, no new tab, no focus change, and nothing while the
/// person has text there or reads further up.

import type { EventRecord } from "./direct/records";
import type { ScrollAnchor } from "./transcript/scrollAnchors";

/// The chat that shows in Cloud what `event`'s chat was here: the daemon's record of a move that names it
/// (acpmux `hub/in_cloud.rs`). None for a chat that came home, and for a move that named no chat.
export function cloudChatOf(event: Pick<EventRecord, "dir" | "kind" | "msg">): string | undefined {
  if (event.dir !== "mux" || event.kind !== "in_cloud" || event.msg?.here) return undefined;
  const chat: unknown = event.msg?.shownIn;
  return typeof chat === "string" && chat ? chat : undefined;
}

/// Whether the tab may go on in another chat: the composer holds nothing of the person's, whose text and files stay
/// with the chat they wrote them in, and the transcript rests at its latest message (`place` null). The Cloud chat has
/// the same conversation in rows of its own, so a place further up would be lost.
export function mayFollow(
  draft: { text: string; attachments: readonly unknown[] } | undefined,
  place: ScrollAnchor | null | undefined,
): boolean {
  return !place && (!draft || (!draft.text.trim() && draft.attachments.length === 0));
}
