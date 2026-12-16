// l10n-allow-file: pure account sub-view state helpers shared by the model picker and its millisecond regression matrix.
import { defaultAccountLabel } from "../../pages/shared/accountLabels";
import { isModelRouterKind } from "./routerKinds";

/** Families whose CLI supports multiple isolated account homes (each with its own credentials). */
export const MULTI_ACCOUNT_FAMILIES = ["claude", "codex", "antigravity"] as const;
export type MultiAccountFamily = (typeof MULTI_ACCOUNT_FAMILIES)[number];

export function supportsMultiAccount(family: string | undefined): family is MultiAccountFamily {
  return !!family && (MULTI_ACCOUNT_FAMILIES as readonly string[]).includes(family);
}

/** Whether `value` looks like an email address (e.g. `user@example.com`). */
export function isEmailLike(value: string | undefined): boolean {
  const trimmed = value?.trim();
  if (!trimmed || /\s/.test(trimmed)) return false;
  const at = trimmed.indexOf("@");
  return at > 0 && at < trimmed.length - 1 && trimmed.indexOf(".", at) > at + 1;
}

/**
 * Resolves the title and optional subtitle for the built-in CLI login row in the model picker.
 *
 * Guarantees zero "crossed streams":
 * - Never renders an email-shaped `signIn` string (such as Google OAuth `authSource`
 *   `"old@gmail.com (Google account)"` -> `"old@gmail.com"`) as the subtitle underneath another
 *   email (`"new@gmail.com"`) or duplicating the same email.
 * - Never allows a stale email-shaped `custom` label to override or stack above a different live
 *   `email` read from disk/daemon.
 */
export function resolveBuiltinAccountDisplay({
  custom,
  email,
  signIn,
  fallbackName,
}: {
  custom?: string;
  email?: string;
  signIn?: string;
  fallbackName: string;
}): { name: string; detail?: string; usedEmailOrCustom: boolean } {
  const cleanEmail = email?.trim() || undefined;
  const rawCustom = custom?.trim() || undefined;
  const cleanSignIn = signIn?.trim() || undefined;
  // Drop stale email-shaped custom labels that contradict the live email on disk so two different
  // accounts can never cross streams inside a single row.
  const effectiveCustom =
    rawCustom && cleanEmail && isEmailLike(rawCustom) && rawCustom.toLowerCase() !== cleanEmail.toLowerCase()
      ? undefined
      : rawCustom;

  const defaultName = cleanEmail || cleanSignIn || fallbackName;
  const name = effectiveCustom || defaultName;
  const nameLower = name.trim().toLowerCase();
  const emailDiffers = !!cleanEmail && nameLower !== cleanEmail.toLowerCase();

  // Only show `signIn` as a subtitle when it is a credential-type description (not an email
  // address) and does not repeat `name`.
  const safeSignInDetail =
    cleanSignIn && !isEmailLike(cleanSignIn) && cleanSignIn.toLowerCase() !== nameLower ? cleanSignIn : undefined;

  const detail =
    effectiveCustom && emailDiffers ? cleanEmail : effectiveCustom || cleanEmail ? safeSignInDetail : undefined;
  return {
    name,
    ...(detail ? { detail } : {}),
    usedEmailOrCustom: Boolean(effectiveCustom || cleanEmail),
  };
}

/**
 * Resolves the title and optional subtitle for a route-backed account row in the model picker,
 * preventing stale email-shaped custom labels from crossing streams with the route's live email.
 */
export function resolveRouteAccountDisplay({
  custom,
  routeId,
  routeName,
  email,
  kindLabel,
  kind,
}: {
  custom?: string;
  routeId: string;
  routeName: string;
  email?: string;
  kindLabel?: string;
  kind?: string;
}): { name: string; detail?: string; kind?: string; apiKey: boolean } {
  const cleanEmail = email?.trim() || undefined;
  const rawCustom = custom?.trim() || undefined;
  const effectiveCustom =
    rawCustom && cleanEmail && isEmailLike(rawCustom) && rawCustom.toLowerCase() !== cleanEmail.toLowerCase()
      ? undefined
      : rawCustom;
  const name = effectiveCustom || defaultAccountLabel(routeId, routeName, cleanEmail);
  const emailDiffers = !!cleanEmail && name.trim().toLowerCase() !== cleanEmail.toLowerCase();
  const displayKind =
    kind === "direct-api-key" || kind === "claude-token"
      ? kindLabel
      : kindLabel === "Subscription"
        ? undefined
        : kindLabel;
  return {
    name,
    ...(emailDiffers ? { detail: cleanEmail } : displayKind ? { detail: displayKind } : {}),
    ...(displayKind ? { kind: displayKind } : {}),
    apiKey: kind === "direct-api-key",
  };
}

export type AddAccountKind = "direct-subscription" | "direct-api-key";
export type AddAccountWay = "new" | "cli" | "login" | "token" | "key";

/**
 * Resolves the available add-account methods for `family`.
 * Multi-account families (`claude`, `codex`, `antigravity`) always offer `"new"` (an isolated
 * account home) plus `"cli"` and `"key"` (and `"token"` for Claude), so adding a second account
 * never clobbers the existing one.
 */
export function resolveAddAccountWays({
  family,
  kinds = ["direct-subscription", "direct-api-key"],
  hasLogIn,
}: {
  family: string;
  kinds?: readonly AddAccountKind[];
  hasLogIn: boolean;
}): AddAccountWay[] {
  const multi = supportsMultiAccount(family);
  return [
    ...(kinds.includes("direct-subscription")
      ? multi
        ? (["new", "cli"] as const)
        : hasLogIn
          ? (["login"] as const)
          : (["cli"] as const)
      : []),
    ...(kinds.includes("direct-subscription") && family === "claude" ? (["token"] as const) : []),
    ...(kinds.includes("direct-api-key") ? (["key"] as const) : []),
  ];
}

/**
 * Resolves the target family for adding an account on the active model-picker tab.
 * Falls back to `ownerId` for any installed non-starred, non-plan provider so no provider tab
 * silently hides its "Add account" action due to a missing `accountFamily` field.
 */
export function resolveAddAccountFamily({
  showAccountsForOwner,
  listFamily,
  ownerAccountFamily,
  ownerId,
  ownerStarred,
  ownerPlanAccount,
  ownerNotInstalled,
}: {
  showAccountsForOwner: boolean;
  listFamily?: string;
  ownerAccountFamily?: string;
  ownerId?: string;
  ownerStarred?: boolean;
  ownerPlanAccount?: string;
  ownerNotInstalled?: boolean;
}): string | undefined {
  const explicit = (showAccountsForOwner ? listFamily : undefined) ?? ownerAccountFamily;
  if (explicit) return explicit;
  if (!ownerId || ownerStarred || ownerPlanAccount || ownerNotInstalled) return undefined;
  return ownerId;
}

/** Short display brand name for account CTAs and empty states. */
export function shortAccountBrandFor(addFamily: string | undefined, ownerName: string): string {
  if (addFamily === "claude") return "Claude";
  if (addFamily === "codex") return "Codex";
  if (addFamily === "antigravity") return "Antigravity";
  return ownerName;
}

/** Pure decision model for the inline Accounts sub-view in `QuickModelColumns`. */
export function resolveAccountsPanelActions({
  hasAddAccount,
  addFamily,
  notConnected,
  signedOut,
  hasAccountLogIn,
  canSignIn,
  hasAuthLogin,
  hasOwnerAuthNote,
  accountsLoading,
  othersCount,
  harnessRowsCount,
  shortAccountBrand,
  harnessName,
  addAccountLabel,
  useApiKeyLabel,
  addAccountToLabel,
}: {
  hasAddAccount: boolean;
  addFamily?: string;
  notConnected: boolean;
  signedOut: boolean;
  hasAccountLogIn: boolean;
  canSignIn: boolean;
  hasAuthLogin: boolean;
  hasOwnerAuthNote: boolean;
  accountsLoading: boolean;
  othersCount: number;
  harnessRowsCount: number;
  shortAccountBrand: string;
  harnessName: string;
  addAccountLabel: string;
  useApiKeyLabel: string;
  addAccountToLabel: string;
}): {
  canAdd: boolean;
  offerSettingsSignIn: boolean;
  emptyAccountsSwap: boolean;
  showAddRow: boolean;
  addRowLabel: string;
  addMethodsHint: string;
  emptyAccountSub: string;
} {
  const canAdd = hasAddAccount && Boolean(addFamily);
  const offerSettingsSignIn = notConnected && !canSignIn && !hasAuthLogin && !hasOwnerAuthNote && canAdd;
  const emptyAccountsSwap =
    notConnected &&
    othersCount === 0 &&
    harnessRowsCount === 0 &&
    !accountsLoading &&
    !hasOwnerAuthNote &&
    (canSignIn || offerSettingsSignIn) &&
    !hasAuthLogin;
  const showAddRow = canAdd && !(offerSettingsSignIn && othersCount === 0 && harnessRowsCount === 0);
  const addRowLabel =
    signedOut && !hasAccountLogIn
      ? useApiKeyLabel
      : harnessRowsCount > 0
        ? addAccountToLabel
        : !notConnected && shortAccountBrand
          ? `Add another ${shortAccountBrand} account`
          : addAccountLabel;
  const emptyBrand = shortAccountBrand || harnessName || "account";
  const emptyAccountSub =
    addFamily === "claude"
      ? `Connect a subscription, setup token, or API key to start using ${emptyBrand} models.`
      : addFamily === "codex"
        ? `Connect a ChatGPT account, CLI login, or API key to start using ${emptyBrand} models.`
        : addFamily === "antigravity"
          ? `Connect a Google account or API key to start using ${emptyBrand} models.`
          : `Connect an account or API key to start using ${emptyBrand} models.`;
  return {
    canAdd,
    offerSettingsSignIn,
    emptyAccountsSwap,
    showAddRow,
    addRowLabel,
    addMethodsHint: "Browser, CLI, or API key",
    emptyAccountSub,
  };
}

export { isModelRouterKind };
