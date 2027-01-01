/// A new chat's start that another machine refused: what the pane says, and what it holds.
///
/// A fresh chat's page shows a chat on this Mac until the machine picked for it starts one there. When
/// that start is refused (a folder that is no checkout there, a machine that is not paired), the chat
/// shown is still this Mac's, so a Send would run here: on the one machine the person picked away from.
/// A refusal is therefore said in the machine's own words and stands until the person picks a place
/// again; while it stands, Send waits (`holdsSendOnRefusal`). Before, the refusal was dropped
/// (`.catch(() => undefined)`) and the prompt ran on this Mac with nothing said.
export type PeerStartRefusal = {
  /// The machine that refused the start.
  peer: string;
  /// Its words, or the pane's wording of a refusal it knows.
  text: string;
  /// The pick this answers: a later pick's start replaces it (`standingPeerRefusal`).
  pick: number;
};

/// The most of a machine's refusal a notice shows: its reason, never a dump.
const MAX_TEXT = 600;

/// The refusal of the start made for `pick` on `peer`. `said` is the machine's reason as the pane reads
/// it (transportErrors.ts `errorMessage`); an answer with no words reads as `fallback`, so a refused
/// start is never a silent one.
export function peerStartRefused(
  peer: string,
  pick: number,
  said: string | undefined,
  fallback: string,
): PeerStartRefusal {
  const words = said?.trim() || fallback;
  return { peer, pick, text: words.length > MAX_TEXT ? `${words.slice(0, MAX_TEXT - 1)}…` : words };
}

/// The refusal that still stands at pick `latest`: the last start asked for was refused and no place was
/// picked since. A refusal of an older pick is nothing: its answer came after the person moved on.
export function standingPeerRefusal(
  refusal: PeerStartRefusal | undefined,
  latest: number,
): PeerStartRefusal | undefined {
  return refusal && refusal.pick === latest ? refusal : undefined;
}

/// Whether Send waits: the machine picked refused the start, so the only chat to send to is this Mac's.
export function holdsSendOnRefusal(refusal: PeerStartRefusal | undefined, latest: number): boolean {
  return standingPeerRefusal(refusal, latest) !== undefined;
}
