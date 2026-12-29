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

/// Families that currently have a signed-in enabled route or an enabled route bound as family/global
/// default in `_acpmux/route/list`. Routes explicitly marked `signedIn: false` never count as active.
export function boundFamilyRoutes(reply: unknown): Set<string> {
  const out = new Set<string>();
  if (!reply || typeof reply !== "object") return out;
  const raw = reply as {
    routes?: unknown;
    bindings?: { families?: Record<string, unknown>; global?: unknown } | null;
  };
  const rawRoutes = Array.isArray(raw.routes) ? raw.routes : undefined;
  if (!rawRoutes || rawRoutes.length === 0) return out;
  const rawFamilies = raw.bindings?.families;
  const hasFamilyBindings = Boolean(rawFamilies && typeof rawFamilies === "object");
  const globalRoute = typeof raw.bindings?.global === "string" ? raw.bindings.global : undefined;
  const enabledIds = hasFamilyBindings ? new Set<string>() : undefined;
  let globalFamilies: unknown[] | undefined;

  for (let i = 0, len = rawRoutes.length; i < len; i += 1) {
    const row = rawRoutes[i] as { id?: unknown; enabled?: unknown; families?: unknown; signedIn?: unknown } | null;
    if (!row || typeof row.id !== "string" || row.enabled === false || row.signedIn === false) continue;
    if (enabledIds !== undefined) enabledIds.add(row.id);
    const families = Array.isArray(row.families) ? row.families : undefined;
    if (globalRoute !== undefined && row.id === globalRoute) globalFamilies = families;
    if (row.signedIn === true && families !== undefined) {
      for (let j = 0, fLen = families.length; j < fLen; j += 1) {
        const family = families[j];
        if (typeof family === "string" && family.length > 0) out.add(family);
      }
    }
  }
  if (hasFamilyBindings && enabledIds !== undefined && enabledIds.size > 0) {
    for (const family in rawFamilies) {
      if (!Object.hasOwn(rawFamilies, family)) continue;
      const routeId = rawFamilies![family];
      if (typeof routeId === "string" && enabledIds.has(routeId)) out.add(family);
    }
  }
  if (globalFamilies !== undefined) {
    for (let j = 0, fLen = globalFamilies.length; j < fLen; j += 1) {
      const family = globalFamilies[j];
      if (typeof family === "string" && family.length > 0) out.add(family);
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
  for (let i = 0, len = rows.length; i < len; i += 1) {
    const health = rows[i] as { id?: unknown; auth?: unknown; login?: unknown } | null;
    if (!health || typeof health.id !== "string" || (health.auth !== "signedOut" && health.auth !== "expired"))
      continue;
    out[health.id] = typeof health.login === "string" ? health.login : "";
  }
  return out;
}

/// Auth state per harness id from a `_acpmux/harness/health` reply.
export function harnessAuthStates(rows: readonly unknown[]): Record<string, HarnessAuthState> {
  const out: Record<string, HarnessAuthState> = {};
  for (let i = 0, len = rows.length; i < len; i += 1) {
    const health = rows[i] as { id?: unknown; auth?: unknown } | null;
    if (!health || typeof health.id !== "string") continue;
    const auth = health.auth;
    if (auth === "signedIn" || auth === "signedOut" || auth === "expired" || auth === "unknown") {
      out[health.id] = auth;
    }
  }
  return out;
}

/// The acpmux harnesses that list models, for re-reading the signed-out rows when one starts or stops
/// (a sign-in in any terminal re-probes it: `hub/probe_stamps.rs` `record_probe_sign_in`).
export function listedHarnessesKey(catalog: {
  harnesses: readonly { id: string; acpmuxHarness?: string | null; models: readonly unknown[] }[];
}): string {
  const harnesses = catalog.harnesses;
  const len = harnesses.length;
  if (len === 0) return "";
  const names: string[] = [];
  for (let i = 0; i < len; i += 1) {
    const entry = harnesses[i]!;
    if (entry.models.length > 0) names.push(entry.acpmuxHarness ?? entry.id);
  }
  const n = names.length;
  if (n === 0) return "";
  if (n === 1) return names[0]!;
  names.sort();
  let out = names[0]!;
  let prev = out;
  for (let i = 1; i < n; i += 1) {
    const name = names[i]!;
    if (name !== prev) {
      out += " " + name;
      prev = name;
    }
  }
  return out;
}
