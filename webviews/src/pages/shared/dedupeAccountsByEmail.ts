/**
 * Shared account grouping for Settings > Models and the model picker.
 *
 * Users do not care whether an account came from CLI login, browser OAuth, or device code:
 * multiple credentials for the same provider and email collapse into one visible account row
 * backed by the healthiest working credential, while preserving all underlying members for
 * toggle, rename, default, and disconnect actions.
 *
 * acpmux decides which rows are one account (`account_merge.rs`): every row it lists carries a
 * `mergeKey` (null: never merges), a `mergeRank` (the highest represents its group) and a
 * `planRank` (the group shows its biggest signed-in plan). This only groups by them.
 */

export type AccountDedupeInput<T> = {
  item: T;
  /** Provider/family scope. Entries in different scopes never merge. */
  scope?: string;
  /** acpmux's key: rows of one scope with the same key are one account; null or absent never merges. */
  mergeKey?: string | null;
  /** acpmux's rank: the highest member represents the group (ties keep list order). */
  mergeRank?: number | null;
  /** acpmux's plan size, for the group's plan. */
  planRank?: number | null;
  /** Whether the credential currently has an active sign-in. */
  signedIn?: boolean;
  /** Whether the credential is enabled (defaults to true). */
  enabled?: boolean;
  /** Whether this credential is currently active (picker) or default (Settings). */
  active?: boolean;
  /** Optional raw plan identifier (e.g. "ultra", "max_20x", "max", "pro", "plus"). */
  plan?: string | null;
};

export type MergedAccountGroup<T> = {
  /** Normalized lowercase email when merged as an email account, else null. */
  email: string | null;
  /** Highest-ranked working member representing this account. */
  primary: T;
  /** All members represented by this row (primary first, remaining in rank order). */
  members: T[];
  /** True if any member in the group is currently active/default. */
  anyActive: boolean;
  /** True if any member in the group is currently signed in. */
  anySignedIn: boolean;
  /** True if any member in the group is enabled. */
  anyEnabled: boolean;
  /** Richest plan value across signed-in members (falling back to all members). */
  bestPlan: string | null;
};

type Ranked<T> = { input: AccountDedupeInput<T>; index: number };

function pickBestPlan<T>(entries: readonly Ranked<T>[]): string | null {
  const withPlan = entries.filter((e) => e.input.plan?.trim());
  const signedIn = withPlan.filter((e) => e.input.signedIn === true);
  const pool = signedIn.length > 0 ? signedIn : withPlan;
  let best: Ranked<T> | null = null;
  for (const entry of pool) {
    if (!best || (entry.input.planRank ?? 0) > (best.input.planRank ?? 0)) best = entry;
  }
  return best?.input.plan?.trim() || null;
}

/**
 * Groups entries sharing `(scope, mergeKey)`, members by acpmux's rank, preserving first-appearance
 * order across distinct accounts.
 */
export function dedupeAccountsByEmail<T>(entries: readonly AccountDedupeInput<T>[]): MergedAccountGroup<T>[] {
  const groups: Array<{ key: string | null; entries: Ranked<T>[] }> = [];
  const byKey = new Map<string, Ranked<T>[]>();
  entries.forEach((input, index) => {
    const entry = { input, index };
    const mergeKey = input.mergeKey || null;
    if (!mergeKey) {
      groups.push({ key: null, entries: [entry] });
      return;
    }
    const key = `${input.scope ?? ""}\u0000${mergeKey}`;
    const existing = byKey.get(key);
    if (existing) {
      existing.push(entry);
      return;
    }
    const members = [entry];
    byKey.set(key, members);
    groups.push({ key: mergeKey, entries: members });
  });

  return groups.map(({ key, entries: members }) => {
    const ranked = [...members].sort(
      (a, b) => (b.input.mergeRank ?? 0) - (a.input.mergeRank ?? 0) || a.index - b.index,
    );
    return {
      email: key ? (key.split("\u0000")[0] ?? null) : null,
      primary: ranked[0]!.input.item,
      members: ranked.map((r) => r.input.item),
      anyActive: ranked.some((r) => r.input.active === true),
      anySignedIn: ranked.some((r) => r.input.signedIn === true),
      anyEnabled: ranked.some((r) => r.input.enabled !== false),
      bestPlan: key ? pickBestPlan(ranked) : ranked[0]!.input.plan?.trim() || null,
    };
  });
}
