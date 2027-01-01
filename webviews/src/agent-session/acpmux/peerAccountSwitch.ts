import { type ChatAccounts, type NewChatAccount, readChatAccounts } from "./chatAccounts";
import { isCloudV2Chat } from "./cloudV2";
import { localAccountSignIn, type LocalSignInClient } from "./localAccountSignIn";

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
/// Lists and switches accounts on the chat's remote machine, runs in-place OAuth sign-in on that
/// machine with in-app Chromium callback capture (`cmux-chat-machine`), and (when the daemon
/// advertises `peer-account-add-v1`) adds isolated `direct-subscription` account homes there.
/// Intentionally omits `listFamily`, `setDefault`, and `logIn` so remote chats never mutate this
/// Mac's routes or open a local Mac login terminal.
export function buildPeerChatAccounts(deps: {
  sessionId: () => string | undefined;
  routes: (sessionId: string) => Promise<unknown>;
  set: (sessionId: string, routeId: string | null) => Promise<void>;
  client?: () => LocalSignInClient | undefined;
  openOnMachine?: (url: string) => Promise<boolean>;
  openURL?: (url: string) => void;
  onSignedIn?: () => void;
  canAdd?: boolean;
  addOnPeer?: (account: NewChatAccount & { sessionId: string }) => Promise<void>;
}): ChatAccounts {
  const signIn =
    deps.client && deps.openURL
      ? localAccountSignIn({
          client: deps.client,
          sessionId: deps.sessionId,
          flow: deps.openOnMachine ? "browser" : undefined,
          openOnMachine: deps.openOnMachine,
          openURL: deps.openURL,
          onSignedIn: deps.onSignedIn,
        })
      : undefined;
  const add =
    deps.canAdd && deps.addOnPeer
      ? async (account: NewChatAccount) => {
          const sid = deps.sessionId();
          if (!sid || account.kind !== "direct-subscription" || account.secret) {
            throw new Error("peer.account_add_unsupported");
          }
          await deps.addOnPeer!({ ...account, sessionId: sid });
          deps.onSignedIn?.();
        }
      : undefined;
  return {
    list: async (sessionId) => readChatAccounts(await deps.routes(sessionId)),
    set: deps.set,
    ...(signIn ? { signIn } : {}),
    ...(add ? { add, addSubscriptionOnly: true as const } : {}),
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
