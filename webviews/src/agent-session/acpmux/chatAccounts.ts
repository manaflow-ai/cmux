import { createContext, useContext } from "react";
import {
  dedupeAccountsByEmail,
  type AccountDedupeInput,
  type MergedAccountGroup,
} from "../../pages/shared/dedupeAccountsByEmail";
import type { AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";
import { isModelRouterKind } from "./routerKinds";

/// Metadata acpmux can report for a harness family's built-in CLI login.
export type BuiltinAccountInfo = {
  email?: string;
  signedIn?: boolean;
  enabled?: boolean;
  plan?: string;
  /// acpmux (`account_merge.rs`): rows of one family with the same key are one account; null
  /// never merges. The highest `mergeRank` represents it; `planRank` sizes its plan.
  mergeKey?: string | null;
  mergeRank?: number;
  planRank?: number;
};

/// One account a chat can run on: an acpmux route (`_acpmux/route/list`, routes.rs) that serves
/// the chat's harness family, such as a direct subscription, an API key, or a subrouter.
export type ChatAccount = {
  id: string;
  name: string;
  kind?: string;
  enabled?: boolean;
  signedIn?: boolean;
  email?: string;
  plan?: string;
  builtin?: boolean;
  /// acpmux (`account_merge.rs`): rows of one family with the same key are one account; null
  /// never merges. The highest `mergeRank` represents it; `planRank` sizes its plan.
  mergeKey?: string | null;
  mergeRank?: number;
  planRank?: number;
};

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
  /// Optional built-in CLI login metadata keyed by harness family.
  builtins?: Record<string, BuiltinAccountInfo>;
  /// The reply carried no route list (an error or a shape this pane does not know): no routes known,
  /// which is not the same as none.
  unread?: true;
};

/// The composer's Account menu reads and switches a chat's route through these. Only a pane on
/// this Mac's acpmux has them: acpmux refuses routes to Web and peer connections.
export type ChatAccounts = {
  list(sessionId: string): Promise<ChatAccountList>;
  /// Lists routes and the active family/global binding for `family` without an active chat session
  /// (used on New Tab and non-started chats).
  listFamily?(family: string): Promise<ChatAccountList>;
  /** A local native gesture adds a route; it never changes the chat or default bindings. */
  add?(account: NewChatAccount): Promise<void>;
  /// `routeId` null puts the chat back on its default (workspace, family or global binding, else
  /// the harness login). acpmux restarts the harness on it and resumes the same session.
  set(sessionId: string, routeId: string | null): Promise<void>;
  /// Makes `routeId` the account every new chat of `family` starts on (acpmux's family binding),
  /// or clears `family`'s default binding when `routeId` is null (returning to built-in CLI login).
  setDefault?(family: string, routeId: string | null): Promise<void>;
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

type RawRouteRow = {
  id?: unknown;
  name?: unknown;
  kind?: unknown;
  serves?: unknown;
  families?: unknown;
  enabled?: unknown;
  signedIn?: unknown;
  email?: unknown;
  plan?: unknown;
  builtin?: unknown;
  anthropicBaseUrl?: unknown;
  openaiBaseUrl?: unknown;
};

function isMaterializedBuiltin(route: RawRouteRow | null | undefined): boolean {
  if (!route) return false;
  return (
    route.id === "codex-login" ||
    route.id === "claude-login" ||
    route.id === "antigravity-login" ||
    route.kind === "codex-login" ||
    route.kind === "claude-login" ||
    route.kind === "antigravity-login" ||
    route.builtin === true
  );
}

function isBuiltinRouteId(routeId: string): boolean {
  return routeId === "codex-login" || routeId === "claude-login" || routeId === "antigravity-login";
}

function builtinFamilyOf(route: RawRouteRow, fallbackFamily?: string): string | undefined {
  if (route.id === "codex-login" || route.kind === "codex-login") return "codex";
  if (route.id === "claude-login" || route.kind === "claude-login") return "claude";
  if (route.id === "antigravity-login" || route.kind === "antigravity-login") return "antigravity";
  if (Array.isArray(route.families)) {
    const first = route.families.find((entry): entry is string => typeof entry === "string" && entry.length > 0);
    if (first) return first;
  }
  return fallbackFamily;
}

function readBuiltinInfo(raw: unknown): BuiltinAccountInfo | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const row = raw as Record<string, unknown>;
  const info: BuiltinAccountInfo = {
    ...(typeof row.email === "string" && row.email.trim() ? { email: row.email.trim() } : {}),
    ...(typeof row.signedIn === "boolean" ? { signedIn: row.signedIn } : {}),
    ...(typeof row.enabled === "boolean" ? { enabled: row.enabled } : {}),
    ...(typeof row.plan === "string" && row.plan.trim() ? { plan: row.plan.trim() } : {}),
    ...readMerge(row),
  };
  return Object.keys(info).length > 0 ? info : undefined;
}

/// acpmux's merge of a row (`account_merge.rs`), as it wrote it.
function readMerge(row: Record<string, unknown>): Pick<ChatAccount, "mergeKey" | "mergeRank" | "planRank"> {
  return {
    ...(typeof row.mergeKey === "string" && row.mergeKey ? { mergeKey: row.mergeKey } : {}),
    ...(typeof row.mergeRank === "number" ? { mergeRank: row.mergeRank } : {}),
    ...(typeof row.planRank === "number" ? { planRank: row.planRank } : {}),
  };
}

function routeServesFamily(route: RawRouteRow, family: string): boolean {
  const kind = typeof route.kind === "string" ? route.kind : undefined;
  if (kind === "chatgpt-plan") return family === "codex" || family.startsWith("codex-");
  if (kind === "claude-token") return family === "claude";
  if (kind === "grok-plan") return family === "grok";
  if (kind === "copilot-plan") return family === "copilot" || family === "github-copilot";
  if (kind === "kimi-plan") return family === "kimi";
  if (Array.isArray(route.families) && route.families.length > 0) {
    return route.families.some((entry) => entry === family || entry === "*");
  }
  if (kind === "direct-subscription" || kind === "direct-api-key") return true;
  if (route.anthropicBaseUrl !== undefined || route.openaiBaseUrl !== undefined) {
    return family === "claude" ? Boolean(route.anthropicBaseUrl) : Boolean(route.openaiBaseUrl);
  }
  return true;
}

/// A `_acpmux/route/list` reply as the chat's accounts. A route that says it does not serve the
/// chat's family is left out; an older acpmux names no `serves`, and then every route is listed.
/// Materialized built-in routes (`codex-login`, `claude-login`) are omitted from `accounts` (with
/// their metadata captured in `builtins`) and disabled routes are omitted unless currently active.
export function readChatAccounts(reply: unknown, requestedFamily?: string): ChatAccountList {
  const raw = (reply && typeof reply === "object" ? reply : {}) as {
    routes?: unknown;
    family?: unknown;
    active?: { routeId?: unknown; scope?: unknown } | null;
    bindings?: { families?: Record<string, unknown>; global?: unknown } | null;
    builtins?: Record<string, unknown> | null;
  };
  const replyFamily = typeof raw.family === "string" && raw.family ? raw.family : undefined;
  const family = replyFamily ?? (requestedFamily?.trim() || undefined);
  const builtins: Record<string, BuiltinAccountInfo> = {};
  if (raw.builtins && typeof raw.builtins === "object") {
    for (const [key, value] of Object.entries(raw.builtins)) {
      const info = readBuiltinInfo(value);
      if (info) builtins[key] = info;
    }
  }

  const rawRows = Array.isArray(raw.routes) ? raw.routes : [];
  const ids: string[] = [];
  const byId = new Map<string, RawRouteRow>();
  const builtinIds = new Set<string>();
  for (const row of rawRows) {
    const route = (row && typeof row === "object" ? row : null) as RawRouteRow | null;
    if (typeof route?.id !== "string") continue;
    ids.push(route.id);
    byId.set(route.id, route);
    if (isMaterializedBuiltin(route)) {
      builtinIds.add(route.id);
      const builtinFamily = builtinFamilyOf(route, family);
      const info = readBuiltinInfo(route);
      if (builtinFamily && info) {
        builtins[builtinFamily] = { ...builtins[builtinFamily], ...info };
      }
    }
  }

  let active: string | undefined;
  let scope: string | undefined;
  if (typeof raw.active?.routeId === "string" && raw.active.routeId) {
    if (!isBuiltinRouteId(raw.active.routeId) && !builtinIds.has(raw.active.routeId)) {
      active = raw.active.routeId;
      scope = typeof raw.active?.scope === "string" ? raw.active.scope : undefined;
    }
  } else if (!replyFamily && requestedFamily && raw.bindings && typeof raw.bindings === "object") {
    const famBound = raw.bindings.families?.[requestedFamily];
    if (typeof famBound === "string" && famBound && !isBuiltinRouteId(famBound) && !builtinIds.has(famBound)) {
      active = famBound;
      scope = "family";
    } else if (
      typeof raw.bindings.global === "string" &&
      raw.bindings.global &&
      !isBuiltinRouteId(raw.bindings.global) &&
      !builtinIds.has(raw.bindings.global)
    ) {
      const globalRoute = byId.get(raw.bindings.global);
      if (!globalRoute || routeServesFamily(globalRoute, requestedFamily)) {
        active = raw.bindings.global;
        scope = "global";
      }
    }
  }

  const accounts: ChatAccount[] = [];
  for (const row of rawRows) {
    const route = (row && typeof row === "object" ? row : null) as RawRouteRow | null;
    if (typeof route?.id !== "string") continue;
    if (isMaterializedBuiltin(route)) continue;
    if (route.serves === false) continue;
    if (
      route.serves === undefined &&
      !replyFamily &&
      requestedFamily &&
      route.id !== active &&
      !routeServesFamily(route, requestedFamily)
    ) {
      continue;
    }
    if (route.enabled === false && route.id !== active) continue;
    const email = typeof route.email === "string" && route.email.trim() ? route.email.trim() : undefined;
    const plan = typeof route.plan === "string" && route.plan.trim() ? route.plan.trim() : undefined;
    accounts.push({
      id: route.id,
      name: typeof route.name === "string" && route.name ? route.name : route.id,
      ...(typeof route.kind === "string" ? { kind: route.kind } : {}),
      ...(typeof route.enabled === "boolean" ? { enabled: route.enabled } : {}),
      ...(typeof route.signedIn === "boolean" ? { signedIn: route.signedIn } : {}),
      ...(email ? { email } : {}),
      ...(plan ? { plan } : {}),
      ...(typeof route.builtin === "boolean" ? { builtin: route.builtin } : {}),
      ...readMerge(route as Record<string, unknown>),
    });
  }

  return {
    accounts,
    ...(family ? { family } : {}),
    ...(active ? { active } : {}),
    ...(scope ? { scope } : {}),
    ...(ids.length ? { ids } : {}),
    ...(Object.keys(builtins).length ? { builtins } : {}),
    ...(Array.isArray(raw.routes) ? {} : { unread: true as const }),
  };
}

/// One candidate backing a visible account row in the model picker: either the harness's built-in
/// CLI login (`routeId: null`) or an acpmux route (`routeId: account.id`).
/**
 * The email Settings stored for an account, for a list that names none. A setup token never
 * takes it: its email is the daemon's answer each time (the login of the token's organization
 * on this Mac), so a stored one would still name a login that signed out or a token that was
 * replaced.
 */
export function storedAccountEmail(
  account: Pick<ChatAccount, "id" | "kind">,
  accountEmails: Readonly<Record<string, string>>,
): string | undefined {
  if (account.kind === "claude-token") return undefined;
  return accountEmails[account.id]?.trim() || undefined;
}

export type PickerAccountCandidate =
  | {
      kind: "builtin";
      routeId: null;
      email?: string;
      signedIn: boolean;
      enabled: boolean;
      plan?: string;
    }
  | {
      kind: "route";
      routeId: string;
      account: ChatAccount;
      email?: string;
      signedIn: boolean;
      enabled: boolean;
      plan?: string;
    };

export type MergedPickerAccountGroup = MergedAccountGroup<PickerAccountCandidate>;

/// Eligible route choices shown as accounts in the model picker.
export function eligibleChatAccounts(list: ChatAccountList | undefined): ChatAccount[] {
  return (list?.accounts ?? []).filter(
    (choice) =>
      choice.kind === "direct-subscription" ||
      choice.kind === "direct-api-key" ||
      choice.kind === "claude-token" ||
      choice.kind === "chatgpt-plan" ||
      choice.kind === "grok-plan" ||
      choice.kind === "copilot-plan" ||
      choice.kind === "kimi-plan" ||
      isModelRouterKind(choice.kind) ||
      choice.id === list?.active,
  );
}

/// A family's built-in CLI login and its eligible acpmux routes as account rows: rows acpmux keys as
/// one account (`account_merge.rs`: same email, e.g. CLI login + browser subscription) are ONE row
/// backed by the member it ranks highest. API keys, setup tokens, and model routers stay separate.
export function mergePickerAccounts({
  list,
  scope,
  builtinEmail,
  builtinSignedIn,
  includeBuiltin,
  choices = eligibleChatAccounts(list),
}: {
  list: ChatAccountList | undefined;
  scope?: string;
  builtinEmail?: string;
  builtinSignedIn: boolean;
  includeBuiltin: boolean;
  choices?: readonly ChatAccount[];
}): MergedPickerAccountGroup[] {
  const family = list?.family ?? scope;
  const builtinMeta = family ? list?.builtins?.[family] : undefined;
  const resolvedBuiltinEmail = builtinMeta?.email?.trim() || builtinEmail?.trim() || undefined;
  const resolvedBuiltinSignedIn = builtinMeta?.signedIn ?? builtinSignedIn;
  const resolvedBuiltinEnabled = builtinMeta?.enabled !== false;
  const entries: AccountDedupeInput<PickerAccountCandidate>[] = [];

  if (includeBuiltin) {
    const candidate: PickerAccountCandidate = {
      kind: "builtin",
      routeId: null,
      ...(resolvedBuiltinEmail ? { email: resolvedBuiltinEmail } : {}),
      signedIn: resolvedBuiltinSignedIn,
      enabled: resolvedBuiltinEnabled,
      ...(builtinMeta?.plan ? { plan: builtinMeta.plan } : {}),
    };
    entries.push({
      item: candidate,
      scope,
      mergeKey: builtinMeta?.mergeKey,
      mergeRank: builtinMeta?.mergeRank,
      planRank: builtinMeta?.planRank,
      signedIn: resolvedBuiltinSignedIn,
      enabled: resolvedBuiltinEnabled,
      active: !list?.active,
      plan: builtinMeta?.plan,
    });
  }

  for (const choice of choices) {
    const email = choice.email?.trim() || undefined;
    const signedIn = choice.signedIn !== false;
    const enabled = choice.enabled !== false;
    const candidate: PickerAccountCandidate = {
      kind: "route",
      routeId: choice.id,
      account: choice,
      ...(email ? { email } : {}),
      signedIn,
      enabled,
      ...(choice.plan ? { plan: choice.plan } : {}),
    };
    entries.push({
      item: candidate,
      scope,
      mergeKey: choice.mergeKey,
      mergeRank: choice.mergeRank,
      planRank: choice.planRank,
      signedIn,
      enabled,
      active: choice.id === list?.active,
      plan: choice.plan,
    });
  }

  return dedupeAccountsByEmail(entries);
}
