// The bare `#N` scopes a transcript draws with, for a reader of its rows that is not in it (metalRows/Source.tsx):
// the rows are read into the chat's evidence once, by the transcript (VirtualTranscript.tsx).
import type { TranscriptReferences } from "./references";

const drawn = new Map<string, TranscriptReferences>();

/** `references` are `chat`'s while its transcript is mounted; call what it returns as they change or it goes. */
export function keepReferences(chat: string | undefined, references: TranscriptReferences): () => void {
  if (chat === undefined) return () => {};
  drawn.set(chat, references);
  return () => {
    if (drawn.get(chat) === references) drawn.delete(chat);
  };
}

export const drawnReferences = (chat: string | undefined): TranscriptReferences | undefined =>
  chat === undefined ? undefined : drawn.get(chat);
