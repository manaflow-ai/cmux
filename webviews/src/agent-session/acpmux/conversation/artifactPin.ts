// A preview normally belongs to the active chat. Pin keeps its document visible when the
// reader switches chats, without treating another chat's replies as this document's versions.
// These are UI-only snapshots: app restart and cross-device retention belong to Artifacts.
import type { Artifact } from "./artifactPreview";

export type OpenedArtifact = Artifact & {
  sessionId?: string;
  /** Human-readable origin for a pinned view; the session id remains the authoritative identity. */
  sourceTitle?: string;
  opened: number;
  pinned?: boolean;
  /** The source chat's known versions at the moment of Pin. Never read a different chat's rows. */
  pinVersions?: readonly Artifact[];
};

/** An unpinned document closes when the active session changes. */
export function visibleArtifact(
  opened: OpenedArtifact | undefined,
  sessionId: string | undefined,
): OpenedArtifact | undefined {
  return opened && (opened.sessionId === sessionId || opened.pinned) ? opened : undefined;
}

/** Pin preserves source versions; Unpin from another chat closes instead of reattributing the pane. */
export function changeArtifactPin(
  opened: OpenedArtifact | undefined,
  pinned: boolean,
  activeSession: string | undefined,
  versions?: readonly Artifact[],
): OpenedArtifact | undefined {
  if (!opened) return undefined;
  if (!pinned && opened.sessionId !== activeSession) return undefined;
  // Without an owning chat, the user cannot pin a document with reliable provenance.
  if (pinned && (!opened.sessionId || opened.sessionId !== activeSession)) return opened;
  return {
    ...opened,
    pinned,
    pinVersions: pinned ? (versions?.length ? versions.slice() : [opened]) : undefined,
  };
}

/** Only the owning chat can supply live revisions; elsewhere use the last accepted snapshot. */
export function artifactVersionsForSession(
  opened: OpenedArtifact | undefined,
  activeSession: string | undefined,
  liveVersions?: readonly Artifact[],
): readonly Artifact[] | undefined {
  if (!opened) return undefined;
  const snapshot = opened.pinned ? (opened.pinVersions ?? [opened]) : undefined;
  if (opened.sessionId !== activeSession) return snapshot;
  // Paged or reconnecting transcripts may temporarily contain only some of the original
  // revisions. Keep the pinned snapshot until every captured revision has reappeared.
  if (snapshot && snapshot.length > 0) {
    if (!liveVersions || liveVersions.length === 0) return snapshot;
    const snapLen = snapshot.length;
    const liveLen = liveVersions.length;
    if (snapLen * liveLen <= 64) {
      for (let index = 0; index < snapLen; index += 1) {
        const code = snapshot[index]!.code;
        let found = false;
        for (let liveIndex = 0; liveIndex < liveLen; liveIndex += 1) {
          if (liveVersions[liveIndex]!.code === code) {
            found = true;
            break;
          }
        }
        if (!found) return snapshot;
      }
    } else {
      const liveCodes = new Set<string>();
      for (let liveIndex = 0; liveIndex < liveLen; liveIndex += 1) {
        liveCodes.add(liveVersions[liveIndex]!.code);
      }
      for (let index = 0; index < snapLen; index += 1) {
        if (!liveCodes.has(snapshot[index]!.code)) return snapshot;
      }
    }
  }
  return liveVersions ?? snapshot;
}
