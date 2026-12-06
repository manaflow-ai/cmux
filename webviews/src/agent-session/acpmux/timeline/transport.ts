// Host-addressable ChatSessionTransport seam keyed by SessionRef = { hostId, sessionId }.
// PR #1 ships LocalAcpmuxTransport + MockChatTransport behind this contract; future remote
// daemon, peer-link, Cloud-replica, and WASM transports drop in with zero timeline edits.
import type { AcpmuxRow } from "../model";

export type HostId = "local" | (string & { readonly __brand?: "HostId" });
export type SessionId = string;
export type SessionRef = Readonly<{ hostId: HostId; sessionId: SessionId }>;
export type PageCursor = string;

export const LOCAL_HOST_ID: HostId = "local";

export function sessionKey(ref: SessionRef): string {
  return `${ref.hostId}\u0000${ref.sessionId}`;
}

export function localSessionRef(sessionId: string): SessionRef {
  return { hostId: LOCAL_HOST_ID, sessionId };
}

export type TransportCapabilities = Readonly<{
  hostKind: "local" | "mac" | "linux" | "cloud";
  canPrompt: boolean;
  canCancel: boolean;
  canSteer: boolean;
  canApprovePermissions: boolean;
  canFork: boolean;
  canChangeSettings: boolean;
}>;

export type ConnectionState =
  | Readonly<{ status: "live"; hostName?: string }>
  | Readonly<{ status: "reconnecting"; cached: boolean }>
  | Readonly<{ status: "offline"; cached: boolean; sinceMs?: number; canWake?: boolean; reason?: string }>;

export type RowPage = Readonly<{
  rows: readonly AcpmuxRow[];
  hasBefore: boolean;
  hasAfter: boolean;
  beforeCursor?: PageCursor;
  afterCursor?: PageCursor;
  cursorSeq: number;
  edition: number;
  isCachedSnapshot?: boolean;
}>;

export type LiveEvent =
  | Readonly<{ kind: "row_upsert"; seq: number; row: AcpmuxRow }>
  | Readonly<{ kind: "text_delta"; seq: number; rowId: string; delta: string }>
  | Readonly<{ kind: "turn_settled"; seq: number; rows: readonly AcpmuxRow[] }>
  | Readonly<{ kind: "connection"; state: ConnectionState; capabilities: TransportCapabilities }>
  | Readonly<{ kind: "gap"; resumeFromCursor: number }>
  | Readonly<{ kind: "host_moved"; to: SessionRef }>;

export type BlobRef =
  | Readonly<{ kind: "row_body"; rowId: string }>
  | Readonly<{ kind: "media"; path: string; mimeHint?: string }>;

export interface ChatSessionTransport {
  fetchPage(
    ref: SessionRef,
    query: {
      beforeCursor?: PageCursor;
      afterCursor?: PageCursor;
      limit?: number;
    },
    signal?: AbortSignal,
  ): Promise<RowPage>;

  subscribeLive(
    ref: SessionRef,
    options: { afterCursor?: number; visible: boolean },
    onEvent: (event: LiveEvent) => void,
  ): () => void;

  fetchBlob?(
    ref: SessionRef,
    blob: BlobRef,
    signal?: AbortSignal,
  ): Promise<{ data: Uint8Array | string; totalBytes: number; mimeType?: string }>;
}

export const LOCAL_CAPABILITIES: TransportCapabilities = Object.freeze({
  hostKind: "local",
  canPrompt: true,
  canCancel: true,
  canSteer: true,
  canApprovePermissions: true,
  canFork: true,
  canChangeSettings: true,
});

/** In-memory transport for tests, previews, and synthetic stress trajectories. */
export function createMockChatTransport(pages: readonly RowPage[]): ChatSessionTransport {
  const byBeforeCursor = new Map<string, number>();
  const byAfterCursor = new Map<string, number>();
  for (let i = 0; i < pages.length; i += 1) {
    const before = pages[i]!.beforeCursor;
    if (before !== undefined) byBeforeCursor.set(before, i);
    const after = pages[i]!.afterCursor;
    if (after !== undefined) byAfterCursor.set(after, i);
  }
  const subscribers = new Map<string, Set<(event: LiveEvent) => void>>();

  return {
    async fetchPage(_ref, query) {
      if (pages.length === 0) {
        return { rows: [], hasBefore: false, hasAfter: false, cursorSeq: 0, edition: 1 };
      }
      if (query.beforeCursor !== undefined) {
        const currentIdx = byBeforeCursor.get(query.beforeCursor);
        if (currentIdx !== undefined && currentIdx > 0) {
          return pages[currentIdx - 1]!;
        }
        return { rows: [], hasBefore: false, hasAfter: true, cursorSeq: 0, edition: 1 };
      }
      if (query.afterCursor !== undefined) {
        const currentIdx = byAfterCursor.get(query.afterCursor);
        if (currentIdx !== undefined && currentIdx + 1 < pages.length) {
          return pages[currentIdx + 1]!;
        }
        return { rows: [], hasBefore: true, hasAfter: false, cursorSeq: 0, edition: 1 };
      }
      return pages[pages.length - 1]!;
    },
    subscribeLive(ref, _opts, onEvent) {
      const key = sessionKey(ref);
      let set = subscribers.get(key);
      if (!set) {
        set = new Set();
        subscribers.set(key, set);
      }
      set.add(onEvent);
      return () => {
        set.delete(onEvent);
        if (set.size === 0) subscribers.delete(key);
      };
    },
  };
}
