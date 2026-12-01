// Whether the chat on screen is still reading its rows (VirtualTranscript `loading`): the transcript's
// spinner shows while it is and no row is drawn (transcriptShell.tsx, cmux#48605), and rows that land
// after a blank first paint fade in (shared/loadFade.ts).
//
// `chatRead` alone said no once a kept tail was drawn (direct.ts `drewKeptTail`), even a tail whose
// events drew no row: the chat then opened on an empty, see-through pane with only its composer
// and the tucked hat's tab over it, and no mark that anything was coming until acpmux's attach
// answered (ask-018206d8b6, Leo: "we just have insanely wack looking loading states."). With no row
// on screen, the read is over only once acpmux's attach answered (`chatAttached`): an empty chat is
// then really empty. A peer copy whose machine does not answer has no attach coming, so it never
// spins for one.
//
// A subagent's view (`child`) loads while the pane reads its own records with none of its rows on
// screen (subagents/subagentOwnLog.ts): the same mark in the view's middle, not a blank pane.
import type { AcpmuxSnapshot } from "../../../chat/transcript/model";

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
