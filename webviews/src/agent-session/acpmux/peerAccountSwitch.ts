import { type ChatAccounts, readChatAccounts } from "./chatAccounts";
import { isCloudV2Chat } from "./cloudV2";

export type PeerAccountSwitchSummary = {
  sessionId?: string;
  peer?: string;
  host?: string;
  hostKind?: string;
  harness?: string;
};

export type PeerAccountSwitchContext = {
  connected: boolean;
  healthLocal: boolean;
  origin: string | undefined;
  sessionId: string | undefined;
  summary: PeerAccountSwitchSummary | undefined;
  peerConnected: Record<string, boolean> | undefined;
  daemonSupportsPeerAccountSwitch: boolean;
};

/// Whether the active chat is a started owner-connected peer / Cloud V3 home chat whose
/// account routes live on that remote machine and can be listed/switched via `peer-account-switch-v1`.
/// Strictly excludes Web guests, remote peer viewers, Cloud V2 chats, offline peers, and
/// daemons without `peer-account-switch-v1`.
export function canSwitchPeerChatAccounts(ctx: PeerAccountSwitchContext): boolean {
  if (!ctx.connected || ctx.healthLocal) return false;
  if (!ctx.daemonSupportsPeerAccountSwitch) return false;
  if (ctx.origin === "remote" || ctx.origin === "peer") return false;
  if (!ctx.sessionId) return false;
  if (isCloudV2Chat(ctx.summary)) return false;
  const peer = ctx.summary?.peer || ctx.summary?.host;
  if (!peer) return false;
  if (ctx.peerConnected?.[peer] === false) return false;
  return true;
}

/// Scoped `ChatAccounts` for an owner-connected peer / Cloud V3 chat.
/// Intentionally omits `listFamily`, `setDefault`, `add`, `signIn`, and `logIn` so remote chats
/// only list and switch accounts on their own machine and never mutate this Mac's routes.
export function buildPeerChatAccounts(deps: {
  routes: (sessionId: string) => Promise<unknown>;
  set: (sessionId: string, routeId: string | null) => Promise<void>;
}): ChatAccounts {
  return {
    list: async (sessionId) => readChatAccounts(await deps.routes(sessionId)),
    set: deps.set,
  };
}

/// Whether the composer's model menu should expose the Account row.
/// - Local chats (and fresh local chats before a session starts) keep full local routes.
/// - Owner-connected peer / Cloud V3 chats expose the peer's own accounts once a session exists.
/// - Cloud V2 chats, unsent Cloud chats, Web guests, and non-owner peers never expose it.
export function canShowQuickAccount(input: {
  menuAccountRow: boolean;
  chatAccounts: ChatAccounts | undefined;
  origin: string | undefined;
  onCloud: boolean;
  summary: PeerAccountSwitchSummary | undefined;
}): boolean {
  const { menuAccountRow, chatAccounts, origin, onCloud, summary } = input;
  if (!menuAccountRow || !chatAccounts) return false;
  if (origin === "remote" || origin === "peer") return false;
  if (isCloudV2Chat(summary)) return false;
  const localContext = !summary?.host && !summary?.peer && summary?.hostKind !== "cloud" && !onCloud;
  if (localContext) {
    return Boolean(summary?.sessionId) || Boolean(chatAccounts.listFamily || chatAccounts.add);
  }
  return Boolean(summary?.sessionId);
}
