import { createContext, useContext } from "react";
import type { AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";

/// One account a chat can run on: an acpmux route (`_acpmux/route/list`, routes.rs) that serves
/// the chat's harness family, such as a direct subscription, an API key, or a subrouter.
export type ChatAccount = { id: string; name: string; kind?: string };

export type AccountPreview =
  | ({ source: "route" } & ChatAccount)
  | { source: "profile" | "unavailable" };

export type AccountPreviews = ReadonlyMap<string, AccountPreview>;

/// A new local account, sent only through the native host.
export type NewChatAccount = {
  id: string;
  kind: string;
  family: string;
  name?: string;
  accountHome?: string;
  /// A Codex login in a shadow home: its own auth.json, the CLI's other files shared, so a chat
  /// moves between it and the CLI's own login in the same conversation.
  shadow?: boolean;
  secret?: string;
};

/// A chat's route choices and its active binding; no active route means the harness login.
export type ChatAccountList = {
  accounts: ChatAccount[];
  family?: string;
  active?: string;
  scope?: string;
  /// Every route's id, those of other families too: a new account's id must be none of them.
  ids?: string[];
  /// The reply carried no route list (an error or a shape this pane does not know): no routes known,
  /// which is not the same as none.
  unread?: true;
};

/// The composer's Account menu reads and switches a chat's route through these. Only a pane on
/// this Mac's acpmux has them: acpmux refuses routes to Web and peer connections.
export type ChatAccounts = {
  list(sessionId: string): Promise<ChatAccountList>;
  /// The accounts a new chat can start on, keyed by exact local harness profile.
  preview?(): Promise<AccountPreviews>;
  /** A local native gesture adds a route; it never changes the chat or default bindings. */
  add?(account: NewChatAccount): Promise<void>;
  /// `routeId` null puts the chat back on its default (workspace, family or global binding, else
  /// the harness login). acpmux restarts the harness on it and resumes the same session.
  set(sessionId: string, routeId: string | null): Promise<void>;
  /// Makes `routeId` the account every new chat of `family` starts on (acpmux's family binding),
  /// so a harness comes back on the account picked last on it (cmux#74125).
  setDefault?(family: string, routeId: string): Promise<void>;
  /// The daemon's in-place sign-in (`_acpmux/account/sign_in`) on this Mac: a new Claude or ChatGPT
  /// account is added only once it signed in (cmux#68911: Add account wrote a route nobody had
  /// signed in to, and nothing happened).
  signIn?: AccountSignInTransport;
  /// Runs `family`'s own login in a terminal tab (the command acpmux names in its harness health),
  /// for a CLI that keeps one login (Antigravity, Gemini CLI, Copilot, OpenCode, …): "opened", the
  /// host refused the tab ("refused"), or acpmux names no login for it ("none").
  logIn?(family: string): Promise<LoginOpened>;
};

/// What a terminal sign-in did: never nothing without saying so (cmux#68911).
export type LoginOpened = "opened" | "refused" | "none";

export const ChatAccountsContext = createContext<ChatAccounts | undefined>(undefined);

export const useChatAccounts = () => useContext(ChatAccountsContext);

/// A sign-in a launcher harness brings with it (`launcher` in `session_status.rs`: `sr2 claude`, the
/// `claude-sr2` wrappers, `sr claude proxy`). The harness is the account there: it has no login of
/// its own to name, and its pool is the same for every chat on it, whoever started the chat.
const LAUNCHER_SIGN_IN = /\((?:sr2 claude|sr claude proxy)\)\s*$/;

/// A chat's reported sign-in (`authSource`, `session_status.rs`) as an account's name: its kind,
/// without where it came from ("Claude subscription (keychain)" → "Claude subscription"). Undefined
/// for none, and for a launcher's: a chat on `claude-sr2` named "SR2 token" while a new chat on the
/// same harness, in the composer before its agent reported, named the harness ("Claude Code (sr2
/// internal)"), so a chat an agent or the CLI started read as another, Cloud-only account
/// (cmux#66547). The default account of a launcher harness is named as the composer names it.
export function signInName(source: string | undefined): string | undefined {
  const text = source?.trim();
  // acpmux found none it could read (a keychain on Linux, a launcher it does not know): no name, not
  // "No sign-in found" on a chat that works.
  if (!text || /^no sign-in/i.test(text) || LAUNCHER_SIGN_IN.test(text)) return undefined;
  return text.replace(/\s*\(.*\)\s*$/, "") || text;
}

/// An older daemon can answer the preview request with a regular route list.
export function readAccountPreviews(reply: unknown): AccountPreviews {
  const raw = (reply as { accountPreviews?: unknown } | null)?.accountPreviews;
  const previews = new Map<string, AccountPreview>();
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return previews;
  for (const [harness, value] of Object.entries(raw)) {
    const entry = value as { source?: unknown; id?: unknown; name?: unknown; kind?: unknown } | null;
    if (entry?.source === "profile" || entry?.source === "unavailable") {
      previews.set(harness, { source: entry.source });
    } else if (entry?.source === "route" && typeof entry.id === "string" && typeof entry.name === "string") {
      previews.set(harness, {
        source: "route",
        id: entry.id,
        name: entry.name,
        ...(typeof entry.kind === "string" ? { kind: entry.kind } : {}),
      });
    }
  }
  return previews;
}

/// A `_acpmux/route/list` reply as the chat's accounts. A route that says it does not serve the
/// chat's family is left out; an older acpmux names no `serves`, and then every route is listed.
export function readChatAccounts(reply: unknown): ChatAccountList {
  const raw = (reply && typeof reply === "object" ? reply : {}) as {
    routes?: unknown;
    family?: unknown;
    active?: { routeId?: unknown; scope?: unknown } | null;
  };
  const accounts: ChatAccount[] = [];
  const ids: string[] = [];
  for (const row of Array.isArray(raw.routes) ? raw.routes : []) {
    const route = row as { id?: unknown; name?: unknown; kind?: unknown; serves?: unknown } | null;
    if (typeof route?.id === "string") ids.push(route.id);
    if (typeof route?.id !== "string" || route.serves === false) continue;
    accounts.push({
      id: route.id,
      name: typeof route.name === "string" && route.name ? route.name : route.id,
      ...(typeof route.kind === "string" ? { kind: route.kind } : {}),
    });
  }
  const active = typeof raw.active?.routeId === "string" ? raw.active.routeId : undefined;
  const scope = typeof raw.active?.scope === "string" ? raw.active.scope : undefined;
  return {
    accounts,
    ...(typeof raw.family === "string" && raw.family ? { family: raw.family } : {}),
    ...(active ? { active } : {}),
    ...(scope ? { scope } : {}),
    ...(ids.length ? { ids } : {}),
    ...(Array.isArray(raw.routes) ? {} : { unread: true as const }),
  };
}
