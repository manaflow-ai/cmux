import { authBlocksSend, type ReadSessionAuth, type SessionAuth } from "./sessionAuth";
import { createContext, useContext } from "react";

const SR2_OR_ROUTER = /(?:^|[-_])sr2(?:$|[-_])|\bsr2\b|^cmux$/i;

/// Whether a local harness has a conclusive signed-out / expired state. Unknown is never a refusal:
/// macOS Keychain logins (Claude, Antigravity, Cursor, Copilot) report `Auth::Unknown` on health probes.
export function isHarnessUnsigned(
  harnessId: string | undefined,
  sessionAuth: SessionAuth | undefined,
  harnessAuth: Readonly<Record<string, HarnessAuthState>> | undefined,
  options?: {
    accountFamily?: string;
    hasSignIn?: boolean;
    hasActiveRoute?: boolean;
    pending?: boolean;
    local?: boolean;
  },
): boolean {
  const sessionMatches =
    !harnessId ||
    !sessionAuth?.harness ||
    sessionAuth.harness === harnessId ||
    (!!options?.accountFamily && sessionAuth.harness === options.accountFamily);
  if (sessionMatches && authBlocksSend(sessionAuth)) return true;
  if (options?.local === false || !harnessId || SR2_OR_ROUTER.test(harnessId)) return false;
  if (options?.pending || options?.hasSignIn || options?.hasActiveRoute) return false;
  if (sessionMatches && (sessionAuth?.state === "ready" || Boolean(sessionAuth?.routeId))) return false;
  const health =
    harnessAuth?.[harnessId] ?? (options?.accountFamily ? harnessAuth?.[options.accountFamily] : undefined);
  if (health === "signedOut" || health === "expired") return true;
  return false;
}

/// Families that currently have an enabled route bound as family or global default in `_acpmux/route/list`.
export function boundFamilyRoutes(reply: unknown): Set<string> {
  const out = new Set<string>();
  if (!reply || typeof reply !== "object") return out;
  const raw = reply as {
    routes?: unknown;
    bindings?: { families?: Record<string, unknown>; global?: unknown } | null;
  };
  const enabledById = new Map<string, string[]>();
  for (const entry of Array.isArray(raw.routes) ? raw.routes : []) {
    const row = entry as { id?: unknown; enabled?: unknown; families?: unknown } | null;
    if (typeof row?.id !== "string" || row.enabled === false) continue;
    const families = Array.isArray(row.families)
      ? row.families.filter((f): f is string => typeof f === "string" && f.length > 0)
      : [];
    enabledById.set(row.id, families);
  }
  const families = raw.bindings?.families;
  if (families && typeof families === "object") {
    for (const [family, routeId] of Object.entries(families)) {
      if (typeof routeId === "string" && enabledById.has(routeId)) out.add(family);
    }
  }
  const globalRoute = raw.bindings?.global;
  if (typeof globalRoute === "string") {
    for (const family of enabledById.get(globalRoute) ?? []) out.add(family);
  }
  return out;
}

/// Families with a signed-in account in `_acpmux/route/list`: an enabled added route that reports
/// `signedIn: true`, or a CLI's own login (`builtins`) that does. The picker's footer names these
/// accounts, so its body never asks to log in to one (cmux#85664: Antigravity read "Sign in to use
/// Antigravity models" under its signed-in account while its health check answered unknown).
export function signedInAccountFamilies(reply: unknown): Set<string> {
  const out = new Set<string>();
  if (!reply || typeof reply !== "object") return out;
  const raw = reply as { routes?: unknown; builtins?: unknown };
  for (const entry of Array.isArray(raw.routes) ? raw.routes : []) {
    const row = entry as { enabled?: unknown; signedIn?: unknown; families?: unknown } | null;
    if (row?.enabled === false || row?.signedIn !== true || !Array.isArray(row.families)) continue;
    for (const family of row.families) if (typeof family === "string" && family) out.add(family);
  }
  if (raw.builtins && typeof raw.builtins === "object") {
    for (const [family, info] of Object.entries(raw.builtins as Record<string, unknown>)) {
      const row = info as { enabled?: unknown; signedIn?: unknown } | null;
      if (row?.signedIn === true && row.enabled !== false) out.add(family);
    }
  }
  return out;
}

export function shortUnsignedBrand(harnessId: string | undefined, displayName?: string): string | undefined {
  if (harnessId === "claude") return "Claude";
  if (harnessId === "codex") return "Codex";
  if (harnessId === "antigravity" || harnessId === "agy") return "Antigravity";
  if (harnessId === "opencode") return "OpenCode";
  if (harnessId === "copilot") return "Copilot";
  if (harnessId === "gemini") return "Gemini";
  if (harnessId === "grok") return "Grok";
  return displayName;
}

/// The harnesses this Mac's acpmux last found signed out (`_acpmux/harness/health`, cx-ae9eb),
/// by acpmux harness id, each with its login command ("" when acpmux names none). The model
/// picker's rail dims them and offers Log In in place of their models, so a pick never starts a
/// chat that fails on its first turn.
export type HarnessAuthState = "signedIn" | "signedOut" | "expired" | "unknown";

export type SignIn = {
  /** Selected chat/target only; from _acpmux/session/auth, never host-wide health. */
  sessionAuth?: SessionAuth;
  authPending?: boolean;
  recheckSession?(): void;
  recheckHealth?(): void;
  /// Rechecks both session auth (clearing stale cached verdicts) and harness health / routes.
  recheckAuth?(): void;
  loginSession?(auth?: SessionAuth): void;
  readSessionAuth?: ReadSessionAuth;
  authEpoch?: string | number;
  authRefresh?: number;
  authObservation?: number;
  signedOut: Readonly<Record<string, string>>;
  /// Auth status per acpmux harness id from `_acpmux/harness/health` (used to distinguish connected
  /// logins from unconnected harnesses in the model picker footer).
  harnessAuth?: Readonly<Record<string, HarnessAuthState>>;
  /// Harness families that currently have an enabled default route bound on this Mac.
  activeFamilyRoutes?: ReadonlySet<string>;
  /// Harness families with a signed-in account (an added route or the CLI's own login) on this Mac
  /// (`signedInAccountFamilies`): the picker never offers Log In for these.
  signedInFamilies?: ReadonlySet<string>;
  /// Runs `login` for `harness` in a terminal tab; the pane checks again when it is back.
  logIn(harness: string, login: string): void;
  /// ``logIn``, resolving whether the host opened the tab: it opens a login only on the person's
  /// own gesture (a model pick's setup offers Sign In when it refused, harnessSetup.ts).
  openLogIn?(harness: string, login: string): Promise<boolean>;
};

export const SignInContext = createContext<SignIn | undefined>(undefined);

export const useSignIn = () => useContext(SignInContext);

/// The signed-out (or expired) rows of a `_acpmux/harness/health` reply, as `SignIn.signedOut`.
export function signedOutHarnesses(rows: readonly unknown[]): Record<string, string> {
  const out: Record<string, string> = {};
  for (const row of rows) {
    const health = row as { id?: unknown; auth?: unknown; login?: unknown } | null;
    if (typeof health?.id !== "string" || (health.auth !== "signedOut" && health.auth !== "expired")) continue;
    out[health.id] = typeof health.login === "string" ? health.login : "";
  }
  return out;
}

/// Auth state per harness id from a `_acpmux/harness/health` reply.
export function harnessAuthStates(rows: readonly unknown[]): Record<string, HarnessAuthState> {
  const out: Record<string, HarnessAuthState> = {};
  for (const row of rows) {
    const health = row as { id?: unknown; auth?: unknown } | null;
    if (typeof health?.id !== "string") continue;
    if (
      health.auth === "signedIn" ||
      health.auth === "signedOut" ||
      health.auth === "expired" ||
      health.auth === "unknown"
    ) {
      out[health.id] = health.auth;
    }
  }
  return out;
}

/// The acpmux harnesses that list models, for re-reading the signed-out rows when one starts or stops
/// (a sign-in in any terminal re-probes it: `hub/probe_stamps.rs` `record_probe_sign_in`).
export function listedHarnessesKey(catalog: {
  harnesses: readonly { id: string; acpmuxHarness?: string | null; models: readonly unknown[] }[];
}): string {
  const listed = new Set<string>();
  for (const entry of catalog.harnesses) if (entry.models.length > 0) listed.add(entry.acpmuxHarness ?? entry.id);
  return [...listed].sort().join(" ");
}
