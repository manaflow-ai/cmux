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
  /** True when `add` only allows official `direct-subscription` isolated homes (peer/Cloud V3). */
  addSubscriptionOnly?: true;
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

function trimNonEmpty(value: string): string | undefined {
  const len = value.length;
  if (len === 0) return undefined;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return value;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function isAsciiWhitespace(code: number): boolean {
  return code === 32 || (code >= 9 && code <= 13);
}

function startsWithNoSignIn(text: string): boolean {
  if (text.length < 10) return false;
  return (
    (text.charCodeAt(0) | 32) === 110 && // n
    (text.charCodeAt(1) | 32) === 111 && // o
    text.charCodeAt(2) === 32 && // space
    (text.charCodeAt(3) | 32) === 115 && // s
    (text.charCodeAt(4) | 32) === 105 && // i
    (text.charCodeAt(5) | 32) === 103 && // g
    (text.charCodeAt(6) | 32) === 110 && // n
    text.charCodeAt(7) === 45 && // -
    (text.charCodeAt(8) | 32) === 105 && // i
    (text.charCodeAt(9) | 32) === 110 // n
  );
}

/// A sign-in a launcher harness brings with it (`launcher` in `session_status.rs`: `sr2 claude`, the
/// `claude-sr2` wrappers, `sr claude proxy`). The harness is the account there: it has no login of
/// its own to name, and its pool is the same for every chat on it, whoever started the chat.
function isLauncherSignIn(trimmed: string): boolean {
  return trimmed.endsWith("(sr2 claude)") || trimmed.endsWith("(sr claude proxy)");
}

const UNICODE_WS_RE = /\s/;

/// A chat's reported sign-in (`authSource`, `session_status.rs`) as an account's name: its kind,
/// without where it came from ("Claude subscription (keychain)" → "Claude subscription"). Undefined
/// for none, and for a launcher's: a chat on `claude-sr2` named "SR2 token" while a new chat on the
/// same harness, in the composer before its agent reported, named the harness ("Claude Code (sr2
/// internal)"), so a chat an agent or the CLI started read as another, Cloud-only account
/// (cmux#66547). The default account of a launcher harness is named as the composer names it.
export function signInName(source: string | undefined): string | undefined {
  if (source === undefined) return undefined;
  const text = trimNonEmpty(source);
  // acpmux found none it could read (a keychain on Linux, a launcher it does not know): no name, not
  // "No sign-in found" on a chat that works.
  if (!text || startsWithNoSignIn(text) || isLauncherSignIn(text)) return undefined;
  const len = text.length;
  if (text.charCodeAt(len - 1) !== 41) return text; // ")"
  let open = -1;
  for (let i = len - 2; i >= 0; i -= 1) {
    const code = text.charCodeAt(i);
    if (code === 40) open = i; // "("
    else if (code === 10 || code === 13 || code === 8232 || code === 8233) break;
  }
  if (open < 0) return text;
  let cut = open;
  while (cut > 0) {
    const code = text.charCodeAt(cut - 1);
    if (isAsciiWhitespace(code)) {
      cut -= 1;
    } else if (code >= 127 && UNICODE_WS_RE.test(text[cut - 1]!)) {
      cut -= 1;
    } else {
      break;
    }
  }
  return cut === 0 ? text : text.slice(0, cut);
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
    const families = route.families;
    for (let i = 0, len = families.length; i < len; i += 1) {
      const entry = families[i];
      if (typeof entry === "string" && entry.length > 0) return entry;
    }
  }
  return fallbackFamily;
}

function readBuiltinInfo(raw: unknown): BuiltinAccountInfo | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const row = raw as Record<string, unknown>;
  let info: BuiltinAccountInfo | undefined;
  if (typeof row.email === "string") {
    const email = trimNonEmpty(row.email);
    if (email !== undefined) (info ??= {}).email = email;
  }
  if (typeof row.signedIn === "boolean") (info ??= {}).signedIn = row.signedIn;
  if (typeof row.enabled === "boolean") (info ??= {}).enabled = row.enabled;
  if (typeof row.plan === "string") {
    const plan = trimNonEmpty(row.plan);
    if (plan !== undefined) (info ??= {}).plan = plan;
  }
  return info;
}

function routeServesFamily(route: RawRouteRow, family: string): boolean {
  const kind = typeof route.kind === "string" ? route.kind : undefined;
  if (kind === "chatgpt-plan") return family === "codex" || family.startsWith("codex-");
  if (kind === "claude-token") return family === "claude";
  if (kind === "grok-plan") return family === "grok";
  if (kind === "copilot-plan") return family === "copilot" || family === "github-copilot";
  if (kind === "kimi-plan") return family === "kimi";
  if (Array.isArray(route.families) && route.families.length > 0) {
    const families = route.families;
    for (let i = 0, len = families.length; i < len; i += 1) {
      const entry = families[i];
      if (entry === family || entry === "*") return true;
    }
    return false;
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
  if (!reply || typeof reply !== "object") {
    const trimmedFamily = requestedFamily !== undefined ? trimNonEmpty(requestedFamily) : undefined;
    return trimmedFamily ? { accounts: [], family: trimmedFamily, unread: true } : { accounts: [], unread: true };
  }
  const raw = reply as {
    routes?: unknown;
    family?: unknown;
    active?: { routeId?: unknown; scope?: unknown } | null;
    bindings?: { families?: Record<string, unknown>; global?: unknown } | null;
    builtins?: Record<string, unknown> | null;
  };
  const replyFamily = typeof raw.family === "string" && raw.family.length > 0 ? raw.family : undefined;
  const family = replyFamily ?? (requestedFamily !== undefined ? trimNonEmpty(requestedFamily) : undefined);
  let builtins: Record<string, BuiltinAccountInfo> | undefined;
  const rawBuiltins = raw.builtins;
  if (rawBuiltins && typeof rawBuiltins === "object") {
    for (const key in rawBuiltins) {
      if (!Object.hasOwn(rawBuiltins, key)) continue;
      const info = readBuiltinInfo(rawBuiltins[key]);
      if (info) (builtins ??= {})[key] = info;
    }
  }

  const hasRoutes = Array.isArray(raw.routes);
  const rawRows = hasRoutes ? (raw.routes as unknown[]) : undefined;
  const rawLen = rawRows ? rawRows.length : 0;
  const ids: string[] = [];
  let builtinIds: Set<string> | undefined;
  const rawBindings =
    !replyFamily && requestedFamily && raw.bindings && typeof raw.bindings === "object" ? raw.bindings : undefined;
  const globalBindingId =
    rawBindings && typeof rawBindings.global === "string" && rawBindings.global.length > 0
      ? rawBindings.global
      : undefined;
  let globalRoute: RawRouteRow | undefined;
  const candidates: RawRouteRow[] = [];

  for (let i = 0; i < rawLen; i += 1) {
    const row = rawRows![i];
    if (!row || typeof row !== "object") continue;
    const route = row as RawRouteRow;
    const id = route.id;
    if (typeof id !== "string") continue;
    ids.push(id);
    if (globalBindingId !== undefined && id === globalBindingId) globalRoute = route;
    if (isMaterializedBuiltin(route)) {
      (builtinIds ??= new Set()).add(id);
      const builtinFamily = builtinFamilyOf(route, family);
      const info = readBuiltinInfo(route);
      if (builtinFamily && info) {
        const map = (builtins ??= {});
        const existing = map[builtinFamily];
        map[builtinFamily] = existing ? { ...existing, ...info } : info;
      }
      continue;
    }
    if (route.serves === false) continue;
    candidates.push(route);
  }

  let active: string | undefined;
  let scope: string | undefined;
  const activeRouteId = raw.active?.routeId;
  if (typeof activeRouteId === "string" && activeRouteId.length > 0) {
    if (!isBuiltinRouteId(activeRouteId) && !builtinIds?.has(activeRouteId)) {
      active = activeRouteId;
      scope = typeof raw.active?.scope === "string" ? raw.active.scope : undefined;
    }
  } else if (rawBindings && requestedFamily) {
    const famBound = rawBindings.families?.[requestedFamily];
    if (
      typeof famBound === "string" &&
      famBound.length > 0 &&
      !isBuiltinRouteId(famBound) &&
      !builtinIds?.has(famBound)
    ) {
      active = famBound;
      scope = "family";
    } else if (
      globalBindingId !== undefined &&
      !isBuiltinRouteId(globalBindingId) &&
      !builtinIds?.has(globalBindingId) &&
      (!globalRoute || routeServesFamily(globalRoute, requestedFamily))
    ) {
      active = globalBindingId;
      scope = "global";
    }
  }

  const accounts: ChatAccount[] = [];
  const filterByRequestedFamily = !replyFamily && Boolean(requestedFamily);
  for (let i = 0, len = candidates.length; i < len; i += 1) {
    const route = candidates[i]!;
    const id = route.id as string;
    if (
      route.serves === undefined &&
      filterByRequestedFamily &&
      id !== active &&
      !routeServesFamily(route, requestedFamily!)
    ) {
      continue;
    }
    if (route.enabled === false && id !== active) continue;
    const account: ChatAccount = {
      id,
      name: typeof route.name === "string" && route.name.length > 0 ? route.name : id,
    };
    if (typeof route.kind === "string") account.kind = route.kind;
    if (typeof route.enabled === "boolean") account.enabled = route.enabled;
    if (typeof route.signedIn === "boolean") account.signedIn = route.signedIn;
    if (typeof route.email === "string") {
      const email = trimNonEmpty(route.email);
      if (email !== undefined) account.email = email;
    }
    if (typeof route.plan === "string") {
      const plan = trimNonEmpty(route.plan);
      if (plan !== undefined) account.plan = plan;
    }
    if (typeof route.builtin === "boolean") account.builtin = route.builtin;
    accounts.push(account);
  }

  const out: ChatAccountList = { accounts };
  if (family) out.family = family;
  if (active) out.active = active;
  if (scope) out.scope = scope;
  if (ids.length > 0) out.ids = ids;
  if (builtins) out.builtins = builtins;
  if (!hasRoutes) out.unread = true;
  return out;
}

/// One candidate backing a visible account row in the model picker: either the harness's built-in
/// CLI login (`routeId: null`) or an acpmux route (`routeId: account.id`).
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
  const accounts = list?.accounts;
  if (!accounts || accounts.length === 0) return [];
  const active = list.active;
  const out: ChatAccount[] = [];
  for (let i = 0, len = accounts.length; i < len; i += 1) {
    const choice = accounts[i]!;
    const kind = choice.kind;
    if (
      kind === "direct-subscription" ||
      kind === "direct-api-key" ||
      kind === "claude-token" ||
      kind === "chatgpt-plan" ||
      kind === "grok-plan" ||
      kind === "copilot-plan" ||
      kind === "kimi-plan" ||
      choice.id === active ||
      isModelRouterKind(kind)
    ) {
      out.push(choice);
    }
  }
  return out;
}

/// Merges a family's built-in CLI login and its eligible acpmux routes by normalized email address so
/// duplicate-email credentials (e.g. CLI login + browser subscription) appear as ONE row backed by
/// the healthiest working method. API keys, setup tokens, and model routers stay separate.
export function mergePickerAccounts({
  list,
  scope,
  accountEmails,
  builtinEmail,
  builtinSignedIn,
  includeBuiltin,
  choices = eligibleChatAccounts(list),
}: {
  list: ChatAccountList | undefined;
  scope?: string;
  accountEmails: Readonly<Record<string, string>>;
  builtinEmail?: string;
  builtinSignedIn: boolean;
  includeBuiltin: boolean;
  choices?: readonly ChatAccount[];
}): MergedPickerAccountGroup[] {
  const family = list?.family ?? scope;
  const builtinMeta = family ? list?.builtins?.[family] : undefined;
  const resolvedBuiltinEmail =
    (builtinMeta?.email !== undefined ? trimNonEmpty(builtinMeta.email) : undefined) ??
    (builtinEmail !== undefined ? trimNonEmpty(builtinEmail) : undefined);
  const resolvedBuiltinSignedIn = builtinMeta?.signedIn ?? builtinSignedIn;
  const resolvedBuiltinEnabled = builtinMeta?.enabled !== false;
  const activeId = list?.active;
  const entries: AccountDedupeInput<PickerAccountCandidate>[] = [];

  if (includeBuiltin) {
    const candidate: PickerAccountCandidate = {
      kind: "builtin",
      routeId: null,
      signedIn: resolvedBuiltinSignedIn,
      enabled: resolvedBuiltinEnabled,
    };
    if (resolvedBuiltinEmail) candidate.email = resolvedBuiltinEmail;
    if (builtinMeta?.plan) candidate.plan = builtinMeta.plan;
    entries.push({
      item: candidate,
      scope,
      email: resolvedBuiltinEmail,
      mergeable: true,
      signedIn: resolvedBuiltinSignedIn,
      enabled: resolvedBuiltinEnabled,
      active: !activeId,
      builtin: true,
      plan: builtinMeta?.plan,
    });
  }

  for (let i = 0, len = choices.length; i < len; i += 1) {
    const choice = choices[i]!;
    const rawEmail = choice.email;
    let email = rawEmail !== undefined ? trimNonEmpty(rawEmail) : undefined;
    if (email === undefined) {
      const mapped = accountEmails[choice.id];
      if (mapped !== undefined) email = trimNonEmpty(mapped);
    }
    const kind = choice.kind;
    const mergeable = kind !== "direct-api-key" && kind !== "claude-token" && !isModelRouterKind(kind);
    const signedIn = choice.signedIn !== false;
    const enabled = choice.enabled !== false;
    const candidate: PickerAccountCandidate = {
      kind: "route",
      routeId: choice.id,
      account: choice,
      signedIn,
      enabled,
    };
    if (email) candidate.email = email;
    if (choice.plan) candidate.plan = choice.plan;
    entries.push({
      item: candidate,
      scope,
      email,
      mergeable,
      signedIn,
      enabled,
      active: choice.id === activeId,
      builtin: false,
      plan: choice.plan,
    });
  }

  return dedupeAccountsByEmail(entries);
}
