import { readComposerStatus, statusWordsKey } from "../../chat/transcript/composerStatusModel";
import type { PeerLinkDetail } from "../../chat/transcript/linkState";

/// What the composer passes: the chat's snapshot pieces the dot reads (ComposerStatusDot.tsx).
export type StatusSnapshot = {
  summary?: { peer?: string; composerStatus?: unknown } | undefined;
  peerLinks?: Record<string, PeerLinkDetail> | undefined;
};

/// Whether the chat gets the dot: none does (Leo, 2026-11-30: "wtf and why have you not removed this
/// yellow dot green red dot thing yet"). Every chat draws what it drew without one: the queue's own
/// paused note with Resume (ComposerQueue), the held send's words (Composer), the host line
/// (HostError) and the machine link (MachineLinkStatus: nothing for a chat on this Mac).
export function statusDotMounts(_snapshot: StatusSnapshot): boolean {
  return false;
}

/// Whether the dot says the chat's queue is paused (acpmux's `queuePaused` item, with its Resume):
/// then the queue's own paused note stays out (ComposerQueue `pauseSaid`). An older acpmux sends no
/// item and a remote chat from one gets no dot: the note says it as before.
export function dotSaysQueuePaused(snapshot: StatusSnapshot): boolean {
  if (!statusDotMounts(snapshot)) return false;
  const items = readComposerStatus(snapshot.summary?.composerStatus)?.items ?? [];
  return items.some((item) => item.kind === "queuePaused" && statusWordsKey(item) !== undefined);
}
