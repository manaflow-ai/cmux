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

const ORG_PLANS = ["enterprise", "business", "team", "edu"] as const;

type RankedEntry<T> = {
  input: AccountDedupeInput<T>;
  index: number;
  email: string | null;
  health: number;
  trimmedPlan: string;
  planRank: number;
  accountKind: string | null;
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
  const healthDiff = b.health - a.health;
  if (healthDiff !== 0) return healthDiff;

  const activeDiff = Number(b.input.active === true) - Number(a.input.active === true);
  if (activeDiff !== 0) return activeDiff;

  const richnessDiff = (b.input.richness ?? 0) - (a.input.richness ?? 0);
  if (richnessDiff !== 0) return richnessDiff;

  const builtinDiff = Number(b.input.builtin === true) - Number(a.input.builtin === true);
  if (builtinDiff !== 0) return builtinDiff;

  const planDiff = b.planRank - a.planRank;
  if (planDiff !== 0) return planDiff;

  return a.index - b.index;
}

/**
 * Which account of an email a plan names: "personal" for every personal plan (one email has one
 * personal account, and its plan can read differently in two sources), else the org plan itself.
 * Null when the entry names no plan.
 */
export function accountKindOfPlan(plan: string | null | undefined): string | null {
  const norm = plan?.trim().toLowerCase() ?? "";
  if (!norm) return null;
  for (let i = 0; i < ORG_PLANS.length; i += 1) {
    const kind = ORG_PLANS[i]!;
    if (norm.includes(kind)) return kind;
  }
  return "personal";
}

function buildGroup<T>(email: string, entries: RankedEntry<T>[]): MergedAccountGroup<T> {
  if (entries.length > 1) entries.sort(compareEntries);
  const ranked = entries;
  const members: T[] = [];
  let anyActive = false;
  let anySignedIn = false;
  let anyEnabled = false;
  let bestSignedPlan: string | null = null;
  let bestSignedScore = -1;
  let bestAnyPlan: string | null = null;
  let bestAnyScore = -1;
  for (let i = 0; i < ranked.length; i += 1) {
    const entry = ranked[i]!;
    const { input, trimmedPlan, planRank } = entry;
    members.push(input.item);
    if (input.active === true) anyActive = true;
    if (input.signedIn === true) anySignedIn = true;
    if (input.enabled !== false) anyEnabled = true;
    if (trimmedPlan) {
      if (input.signedIn === true && planRank > bestSignedScore) {
        bestSignedPlan = trimmedPlan;
        bestSignedScore = planRank;
      }
      if (planRank > bestAnyScore) {
        bestAnyPlan = trimmedPlan;
        bestAnyScore = planRank;
      }
    }
  }
  return {
    email,
    primary: ranked[0]!.input.item,
    members,
    anyActive,
    anySignedIn,
    anyEnabled,
    bestPlan: bestSignedPlan ?? bestAnyPlan,
  };
}

/**
 * Merges entries sharing the same `(scope, normalizedEmail)` and account kind into a single ranked
 * group, preserving first-appearance visual order across distinct accounts.
 */
export function dedupeAccountsByEmail<T>(entries: readonly AccountDedupeInput<T>[]): MergedAccountGroup<T>[] {
  if (entries.length === 0) return [];
  if (entries.length === 1) {
    const input = entries[0]!;
    const email = input.mergeable === false ? null : normalizeAccountEmail(input.email);
    const trimmedPlan = input.plan?.trim() ?? "";
    return [
      {
        email,
        primary: input.item,
        members: [input.item],
        anyActive: input.active === true,
        anySignedIn: input.signedIn === true,
        anyEnabled: input.enabled !== false,
        bestPlan: trimmedPlan || null,
      },
    ];
  }
  type Slot =
    | { kind: "singleton"; entry: RankedEntry<T> }
    | { kind: "group"; email: string; entries: RankedEntry<T>[] };

  const slots: Slot[] = [];
  const groupsByKey = new Map<string, Extract<Slot, { kind: "group" }>>();

  for (let index = 0; index < entries.length; index += 1) {
    const input = entries[index]!;
    const email = input.mergeable === false ? null : normalizeAccountEmail(input.email);
    const trimmedPlan = input.plan?.trim() ?? "";
    const entry: RankedEntry<T> = {
      input,
      index,
      email,
      health: email ? healthTier(input) : 0,
      trimmedPlan,
      planRank: email && trimmedPlan ? planTierRank(trimmedPlan) : 0,
      accountKind: email && trimmedPlan ? accountKindOfPlan(trimmedPlan) : null,
    };
    if (!email) {
      slots.push({ kind: "singleton", entry });
      continue;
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
  }

  const out: MergedAccountGroup<T>[] = [];
  for (let i = 0; i < slots.length; i += 1) {
    const slot = slots[i]!;
    if (slot.kind === "singleton") {
      const { input, trimmedPlan } = slot.entry;
      out.push({
        email: null,
        primary: input.item,
        members: [input.item],
        anyActive: input.active === true,
        anySignedIn: input.signedIn === true,
        anyEnabled: input.enabled !== false,
        bestPlan: trimmedPlan || null,
      });
      continue;
    }
    // One email can hold more than one account (a personal ChatGPT Plus and a Team workspace, a
    // Claude Pro and a Team org). Entries of one email whose known account kinds differ stay separate
    // rows; an entry with no plan joins the first one.
    let byKind: Map<string, RankedEntry<T>[]> | undefined;
    let firstKind: string | null = null;
    for (let j = 0; j < slot.entries.length; j += 1) {
      const kind = slot.entries[j]!.accountKind;
      if (kind === null) continue;
      if (firstKind === null) {
        firstKind = kind;
      } else if (kind !== firstKind && !byKind) {
        byKind = new Map([
          [firstKind, []],
          [kind, []],
        ]);
      } else if (byKind && !byKind.has(kind)) {
        byKind.set(kind, []);
      }
    }
    if (!byKind) {
      out.push(buildGroup(slot.email, slot.entries));
      continue;
    }
    const firstBucket = byKind.get(firstKind!)!;
    for (let j = 0; j < slot.entries.length; j += 1) {
      const entry = slot.entries[j]!;
      const bucket = entry.accountKind === null ? firstBucket : byKind.get(entry.accountKind)!;
      bucket.push(entry);
    }
    for (const bucket of byKind.values()) out.push(buildGroup(slot.email, bucket));
  }
  return out;
}
