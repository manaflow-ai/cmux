/**
 * Shared email-based account merging for Settings > Models and the model picker.
 *
 * Users do not care whether an account came from CLI login, browser OAuth, or device code:
 * multiple credentials for the same provider and email collapse into one visible account row
 * backed by the healthiest working credential, while preserving all underlying members for
 * toggle, rename, default, and disconnect actions.
 */

export type AccountDedupeInput<T> = {
  item: T;
  /** Provider/family scope. Entries in different scopes never merge. */
  scope?: string;
  /** Account email address. Entries without a valid email never merge. */
  email?: string | null;
  /** Set false for non-account credentials (API keys, setup tokens, custom endpoints). */
  mergeable?: boolean;
  /** Whether the credential currently has an active sign-in. */
  signedIn?: boolean;
  /** Whether the credential is enabled (defaults to true). */
  enabled?: boolean;
  /** Whether the credential has no blocking error/expiry/keychain issue (defaults to true). */
  healthy?: boolean;
  /** Whether this credential is currently active (picker) or default (Settings). */
  active?: boolean;
  /** Whether this credential is a built-in CLI login. */
  builtin?: boolean;
  /** Tie-breaker favoring richer backing records (e.g. connection + harnessAccount). */
  richness?: number;
  /** Optional raw plan identifier (e.g. "ultra", "max_20x", "max", "pro", "plus"). */
  plan?: string | null;
  /**
   * Which account this is, as acpmux names it (`accountKey`: email and organization id, Rust's
   * `Login::account_key`). Entries of one email with two different keys are two accounts (one
   * email in a personal org and a Team org) and never merge; an entry with no key joins the first.
   */
  accountKey?: string | null;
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

export function normalizeAccountEmail(email: string | null | undefined): string | null {
  const trimmed = email?.trim();
  if (!trimmed || !trimmed.includes("@")) return null;
  return trimmed.toLowerCase();
}

export function planTierRank(plan: string | null | undefined): number {
  const norm = plan?.trim().toLowerCase() ?? "";
  if (!norm) return 0;
  if (norm.includes("ultra") || norm.includes("max_20x") || norm.includes("max20x") || norm.includes("20x")) {
    return 6;
  }
  if (norm.includes("max")) return 5;
  if (norm.includes("enterprise")) return 4;
  if (norm.includes("team")) return 3;
  if (norm.includes("pro") || norm.includes("plus")) return 2;
  if (norm === "free") return 1;
  return 2;
}

type RankedEntry<T> = {
  input: AccountDedupeInput<T>;
  index: number;
  email: string | null;
};

function healthTier<T>(entry: AccountDedupeInput<T>): number {
  const signedIn = entry.signedIn === true;
  const enabled = entry.enabled !== false;
  const healthy = entry.healthy !== false;
  if (signedIn && enabled && healthy) return 5;
  if (signedIn && healthy) return 4;
  if (signedIn && enabled) return 3;
  if (signedIn) return 2;
  if (enabled) return 1;
  return 0;
}

function compareEntries<T>(a: RankedEntry<T>, b: RankedEntry<T>): number {
  const healthDiff = healthTier(b.input) - healthTier(a.input);
  if (healthDiff !== 0) return healthDiff;

  const activeDiff = Number(b.input.active === true) - Number(a.input.active === true);
  if (activeDiff !== 0) return activeDiff;

  const richnessDiff = (b.input.richness ?? 0) - (a.input.richness ?? 0);
  if (richnessDiff !== 0) return richnessDiff;

  const builtinDiff = Number(b.input.builtin === true) - Number(a.input.builtin === true);
  if (builtinDiff !== 0) return builtinDiff;

  const planDiff = planTierRank(b.input.plan) - planTierRank(a.input.plan);
  if (planDiff !== 0) return planDiff;

  return a.index - b.index;
}

function pickBestPlan<T>(entries: readonly RankedEntry<T>[]): string | null {
  const signedInPool = entries.filter((e) => e.input.signedIn === true && e.input.plan?.trim());
  const pool = signedInPool.length > 0 ? signedInPool : entries.filter((e) => e.input.plan?.trim());
  if (pool.length === 0) return null;
  let best = pool[0]!.input.plan!.trim();
  let bestScore = planTierRank(best);
  for (let i = 1; i < pool.length; i += 1) {
    const candidate = pool[i]!.input.plan!.trim();
    const score = planTierRank(candidate);
    if (score > bestScore) {
      best = candidate;
      bestScore = score;
    }
  }
  return best;
}

/**
 * Which account of an email a plan names: "personal" for every personal plan (one email has one
 * personal account, and its plan can read differently in two sources), else the org plan itself.
 * Null when the entry names no plan.
 */
export function accountKindOfPlan(plan: string | null | undefined): string | null {
  const norm = plan?.trim().toLowerCase() ?? "";
  if (!norm) return null;
  const org = ["enterprise", "business", "team", "edu"].find((kind) => norm.includes(kind));
  return org ?? "personal";
}

/**
 * One email can hold more than one account (a personal ChatGPT Plus and a Team workspace, a
 * Claude Pro and a Team org). Entries of one email whose known account kinds differ stay separate
 * rows; an entry with no plan joins the first one.
 */
function splitByAccountKind<T, S extends { kind: "group"; email: string; entries: RankedEntry<T>[] }>(
  slot: S | { kind: "singleton"; entry: RankedEntry<T> },
): Array<S | { kind: "singleton"; entry: RankedEntry<T> }> {
  if (slot.kind === "singleton") return [slot];
  const kindOf = (e: RankedEntry<T>) => accountKindOfPlan(e.input.plan);
  const kinds = [...new Set(slot.entries.map(kindOf).filter((k): k is string => k !== null))];
  if (kinds.length <= 1) return [slot];
  return kinds.map((kind, i) => ({
    ...slot,
    entries: slot.entries.filter((e) => {
      const own = kindOf(e);
      return own === kind || (own === null && i === 0);
    }),
  }));
}

/**
 * Entries of one email that acpmux names as different accounts (`accountKey`) stay separate rows;
 * an entry with no key joins the first one.
 */
function splitByAccountKey<T, S extends { kind: "group"; email: string; entries: RankedEntry<T>[] }>(
  slot: S | { kind: "singleton"; entry: RankedEntry<T> },
): Array<S | { kind: "singleton"; entry: RankedEntry<T> }> {
  if (slot.kind === "singleton") return [slot];
  const keyOf = (e: RankedEntry<T>) => e.input.accountKey?.trim() || null;
  const keys = [...new Set(slot.entries.map(keyOf).filter((k): k is string => k !== null))];
  if (keys.length <= 1) return [slot];
  return keys.map((key, i) => ({
    ...slot,
    entries: slot.entries.filter((e) => {
      const own = keyOf(e);
      return own === key || (own === null && i === 0);
    }),
  }));
}

/**
 * Merges entries sharing the same `(scope, normalizedEmail)`, acpmux account key and account kind into a single ranked
 * group, preserving first-appearance visual order across distinct accounts.
 */
export function dedupeAccountsByEmail<T>(entries: readonly AccountDedupeInput<T>[]): MergedAccountGroup<T>[] {
  type Slot =
    | { kind: "singleton"; entry: RankedEntry<T> }
    | { kind: "group"; email: string; entries: RankedEntry<T>[] };

  const slots: Slot[] = [];
  const groupsByKey = new Map<string, Extract<Slot, { kind: "group" }>>();

  entries.forEach((input, index) => {
    const email = input.mergeable === false ? null : normalizeAccountEmail(input.email);
    const entry: RankedEntry<T> = { input, index, email };
    if (!email) {
      slots.push({ kind: "singleton", entry });
      return;
    }
    const key = `${input.scope ?? ""}\u0000${email}`;
    const existing = groupsByKey.get(key);
    if (existing) {
      existing.entries.push(entry);
    } else {
      const group: Extract<Slot, { kind: "group" }> = { kind: "group", email, entries: [entry] };
      groupsByKey.set(key, group);
      slots.push(group);
    }
  });

  return slots
    .flatMap(splitByAccountKey)
    .flatMap(splitByAccountKind)
    .map((slot) => {
      if (slot.kind === "singleton") {
        const { input } = slot.entry;
        return {
          email: null,
          primary: input.item,
          members: [input.item],
          anyActive: input.active === true,
          anySignedIn: input.signedIn === true,
          anyEnabled: input.enabled !== false,
          bestPlan: input.plan?.trim() || null,
        };
      }
      const ranked = [...slot.entries].sort(compareEntries);
      return {
        email: slot.email,
        primary: ranked[0]!.input.item,
        members: ranked.map((r) => r.input.item),
        anyActive: ranked.some((r) => r.input.active === true),
        anySignedIn: ranked.some((r) => r.input.signedIn === true),
        anyEnabled: ranked.some((r) => r.input.enabled !== false),
        bestPlan: pickBestPlan(ranked),
      };
    });
}
