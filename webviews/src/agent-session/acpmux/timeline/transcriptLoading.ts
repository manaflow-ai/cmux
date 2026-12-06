// Whether the chat on screen is still reading its rows with none drawn yet, plus top spinner band height.
import type { AcpmuxSnapshot } from "../model";

export const OLDER_SPINNER_BOX = 32;

export function transcriptLoading(
  snapshot: Pick<AcpmuxSnapshot, "sessionId" | "chatRead" | "chatAttached" | "peerCopy">,
  rowCount: number,
  child: { reading: boolean } | undefined,
): boolean {
  if (child) return child.reading && rowCount === 0;
  if (snapshot.sessionId === undefined) return false;
  if (snapshot.chatRead !== true) return true;
  return rowCount === 0 && snapshot.chatAttached !== true && snapshot.peerCopy?.offline !== true;
}
