/**
 * Pure display & lifecycle helpers for Model Picker account rows and multi-account state.
 *
 * Guarantees that two distinct account identities (emails) never cross streams inside a single
 * row (e.g. a live email as the title with a stale session's email as the subtitle, or a stale
 * email-shaped custom label overriding a newer email).
 */

const EMAIL_EXACT_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const EMAIL_ANYWHERE_RE = /[^\s@]+@[^\s@]+\.[^\s@]+/;

export function isEmailLike(value?: string | null): boolean {
  const trimmed = value?.trim();
  return Boolean(trimmed && EMAIL_EXACT_RE.test(trimmed));
}

export function containsEmail(value?: string | null): boolean {
  const trimmed = value?.trim();
  return Boolean(trimmed && EMAIL_ANYWHERE_RE.test(trimmed));
}

function sameIdentity(a?: string, b?: string): boolean {
  return Boolean(a && b && a.trim().toLowerCase() === b.trim().toLowerCase());
}

export interface BuiltinAccountDisplayInput {
  customLabel?: string;
  email?: string;
  signIn?: string;
  fallbackName: string;
}

export interface AccountDisplayResult {
  name: string;
  detail?: string;
  effectiveCustom?: string;
}

/**
 * Resolves the title (`name`) and optional subtitle (`detail`) for a built-in CLI account row.
 *
 * - Non-email nicknames (e.g. "Personal") keep the live email as the subtitle.
 * - Stale email-shaped custom labels never override or sit alongside a different live email.
 * - A live email never renders a stale `signIn` email underneath it (prevents crossed streams).
 */
export function resolveBuiltinAccountDisplay(input: BuiltinAccountDisplayInput): AccountDisplayResult {
  const rawCustom = input.customLabel?.trim() || undefined;
  const email = input.email?.trim() || undefined;
  const signIn = input.signIn?.trim() || undefined;
  const fallbackName = input.fallbackName.trim() || "CLI login";

  const liveIdentity = email ?? (containsEmail(signIn) ? signIn : undefined);
  const staleCustomEmail = Boolean(
    rawCustom && liveIdentity && isEmailLike(rawCustom) && !sameIdentity(rawCustom, liveIdentity),
  );
  const effectiveCustom = staleCustomEmail ? undefined : rawCustom;

  const defaultBuiltin = email || signIn || fallbackName;
  const name = effectiveCustom || defaultBuiltin;

  let detail: string | undefined;
  if (effectiveCustom && email && !sameIdentity(name, email) && !isEmailLike(name)) {
    detail = email;
  } else if (
    effectiveCustom &&
    !email &&
    signIn &&
    !sameIdentity(name, signIn) &&
    !(isEmailLike(name) && containsEmail(signIn))
  ) {
    detail = signIn;
  } else if (!effectiveCustom && email && signIn && !sameIdentity(name, signIn) && !containsEmail(signIn)) {
    detail = signIn;
  }

  return { name, detail, effectiveCustom };
}

export interface RouteAccountDisplayInput {
  defaultLabel: string;
  customLabel?: string;
  email?: string;
  kindLabel?: string;
}

/**
 * Resolves the title (`name`) and optional subtitle (`detail`) for an added route account row.
 *
 * Never renders two distinct emails as title + subtitle in one row.
 */
export function resolveRouteAccountDisplay(input: RouteAccountDisplayInput): AccountDisplayResult {
  const rawCustom = input.customLabel?.trim() || undefined;
  const email = input.email?.trim() || undefined;
  const defaultLabel = input.defaultLabel.trim();
  const kindLabel = input.kindLabel?.trim() || undefined;

  const staleCustomEmail = Boolean(rawCustom && email && isEmailLike(rawCustom) && !sameIdentity(rawCustom, email));
  const effectiveCustom = staleCustomEmail ? undefined : rawCustom;
  const name = effectiveCustom || defaultLabel;

  const emailDiffers = Boolean(email && !sameIdentity(name, email));
  const detail = emailDiffers && !isEmailLike(name) ? email : kindLabel;

  return { name, detail, effectiveCustom };
}

export interface PickerAccountEntry {
  id: string;
  provider: string;
  email?: string;
  customLabel?: string;
  kind: "builtin" | "direct-subscription" | "direct-api-key" | "claude-token";
  signedIn: boolean;
  expired?: boolean;
  offline?: boolean;
}

export interface MultiAccountStoreState {
  provider: string;
  accounts: PickerAccountEntry[];
  activeId?: string;
  supportsAddAccount: boolean;
}

export function canAddAnotherAccount(state: MultiAccountStoreState): boolean {
  return state.supportsAddAccount;
}

/**
 * Adds a new account to `state` without clobbering any existing account. Rejects duplicate emails
 * (case-insensitive) for the same provider so two accounts never merge or overwrite each other.
 */
export function addAccountEntry(
  state: MultiAccountStoreState,
  entry: PickerAccountEntry,
): { state: MultiAccountStoreState; added: boolean; reason?: "duplicate_email" | "unsupported" } {
  if (!state.supportsAddAccount) {
    return { state, added: false, reason: "unsupported" };
  }
  const normalizedEmail = entry.email?.trim().toLowerCase();
  if (
    normalizedEmail &&
    state.accounts.some(
      (existing) => existing.provider === entry.provider && existing.email?.trim().toLowerCase() === normalizedEmail,
    )
  ) {
    return { state, added: false, reason: "duplicate_email" };
  }
  const accounts = [...state.accounts, entry];
  return {
    state: {
      ...state,
      accounts,
      activeId: state.activeId ?? entry.id,
    },
    added: true,
  };
}

export function switchActiveAccount(state: MultiAccountStoreState, targetId: string): MultiAccountStoreState {
  if (!state.accounts.some((a) => a.id === targetId)) {
    return state;
  }
  return { ...state, activeId: targetId };
}

export function removeAccountEntry(state: MultiAccountStoreState, targetId: string): MultiAccountStoreState {
  const accounts = state.accounts.filter((a) => a.id !== targetId);
  const activeStillPresent = accounts.some((a) => a.id === state.activeId);
  const nextActive = activeStillPresent ? state.activeId : (accounts.find((a) => a.signedIn)?.id ?? accounts[0]?.id);
  return { ...state, accounts, activeId: nextActive };
}

export function signOutAccountEntry(state: MultiAccountStoreState, targetId: string): MultiAccountStoreState {
  const accounts = state.accounts.map((a) => (a.id === targetId ? { ...a, signedIn: false, email: undefined } : a));
  const active = accounts.find((a) => a.id === state.activeId);
  const nextActive = active && active.signedIn ? active.id : (accounts.find((a) => a.signedIn)?.id ?? state.activeId);
  return { ...state, accounts, activeId: nextActive };
}
