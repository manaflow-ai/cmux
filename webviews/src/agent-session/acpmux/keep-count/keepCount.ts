// The keep-running switch's count (cmuxterm-hq RFD 0135, Onboarding): "2 of 3 kept running", the
// awake hours behind them, and what flipping this chat's switch will do. The numbers and the
// choice of sentence are Rust's (cmux-cloud-start-core `keep_count`, op `cloud_hybrid_keep_count`);
// this file only names the wire shape and picks the strings.
import { useExperimentSwitch } from "../../../experiments/switches";
import type { StringKey, StringValues } from "../i18n";

/// The Settings > Advanced > Experiments switch (`experiments.keepRunningCount`, off by default) that
/// shows the count beside the keep-running switch.
export const KEEP_COUNT_SWITCH = "keepRunningCount";

/// Whether the keep-running switch's mount draws the count: off unless the person turned the
/// experiment on. The mount (the hybrid-chats Session Info row) reads this and keeps its own count
/// when it is off.
export function useKeepCountShown(): boolean {
  return useExperimentSwitch(KEEP_COUNT_SWITCH);
}

export type KeepPlan = "trial" | "intro" | "plus" | "pro" | "agents20" | "max";

export type KeepNext =
  | { do: "startsTrial"; slots: number; hours: number }
  | { do: "keeps"; after: number }
  | { do: "full" }
  | { do: "hoursUsedUp" }
  | { do: "frees"; after: number };

/// `cloud_hybrid_keep_count`'s answer (keep_count.rs `Count`).
export type KeepCount = {
  plan: KeepPlan | null;
  kept: number;
  slots: number;
  hoursUsed: number | null;
  hours: number | null;
  window: "week" | "month" | null;
  hoursLow: boolean;
  next: KeepNext;
};

export type KeepLine = { key: StringKey; values?: StringValues };

const KEEP_PLANS = new Set<KeepPlan>(["trial", "intro", "plus", "pro", "agents20", "max"]);
const STARTS_TRIAL_KEYS: ReadonlySet<string> = new Set(["do", "slots", "hours"]);
const AFTER_KEYS: ReadonlySet<string> = new Set(["do", "after"]);
const DO_ONLY_KEYS: ReadonlySet<string> = new Set(["do"]);
const KEEP_COUNT_KEYS: ReadonlySet<string> = new Set([
  "plan",
  "kept",
  "slots",
  "hoursUsed",
  "hours",
  "window",
  "hoursLow",
  "next",
]);

function objectOf(value: unknown, keys: ReadonlySet<string>): Record<string, unknown> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const object = value as Record<string, unknown>;
  let count = 0;
  for (const key in object) {
    if (!Object.hasOwn(object, key)) continue;
    if (!keys.has(key)) return undefined;
    count += 1;
  }
  return count === keys.size ? object : undefined;
}

function nonNegativeInteger(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function nullableNonNegativeInteger(value: unknown): value is number | null {
  return value === null || nonNegativeInteger(value);
}

function nextOf(value: unknown): KeepNext | undefined {
  const object =
    value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
  if (!object || typeof object.do !== "string") return undefined;
  switch (object.do) {
    case "startsTrial": {
      const next = objectOf(object, STARTS_TRIAL_KEYS);
      return next && nonNegativeInteger(next.slots) && nonNegativeInteger(next.hours)
        ? { do: "startsTrial", slots: next.slots, hours: next.hours }
        : undefined;
    }
    case "keeps": {
      const next = objectOf(object, AFTER_KEYS);
      return next && nonNegativeInteger(next.after) ? { do: "keeps", after: next.after } : undefined;
    }
    case "full":
      return objectOf(object, DO_ONLY_KEYS) ? { do: "full" } : undefined;
    case "hoursUsedUp":
      return objectOf(object, DO_ONLY_KEYS) ? { do: "hoursUsedUp" } : undefined;
    case "frees": {
      const next = objectOf(object, AFTER_KEYS);
      return next && nonNegativeInteger(next.after) ? { do: "frees", after: next.after } : undefined;
    }
    default:
      return undefined;
  }
}

/// Strictly accepts the JSON shape produced by `cloud_hybrid_keep_count`; invalid native replies
/// stay on the legacy slots row rather than making the switch claim a count it cannot trust.
export function keepCountOf(value: unknown): KeepCount | undefined {
  const object = objectOf(value, KEEP_COUNT_KEYS);
  if (!object) return undefined;
  const plan =
    object.plan === null || (typeof object.plan === "string" && KEEP_PLANS.has(object.plan as KeepPlan))
      ? (object.plan as KeepPlan | null)
      : undefined;
  const window =
    object.window === null || object.window === "week" || object.window === "month" ? object.window : undefined;
  const next = nextOf(object.next);
  if (
    plan === undefined ||
    !nonNegativeInteger(object.kept) ||
    !nonNegativeInteger(object.slots) ||
    !nullableNonNegativeInteger(object.hoursUsed) ||
    !nullableNonNegativeInteger(object.hours) ||
    window === undefined ||
    typeof object.hoursLow !== "boolean" ||
    !next
  )
    return undefined;
  return {
    plan,
    kept: object.kept,
    slots: object.slots,
    hoursUsed: object.hoursUsed,
    hours: object.hours,
    window,
    hoursLow: object.hoursLow,
    next,
  };
}

/// "2 of 3 kept running", or nothing with no plan (the next line says what turning it on starts).
export function countLine(count: KeepCount): KeepLine | undefined {
  if (count.plan === null) return undefined;
  return { key: "keepCount.ofSlots", values: { kept: count.kept, slots: count.slots } };
}

/// "41 of 100 hours used", when the hours were read.
export function hoursLine(count: KeepCount): KeepLine | undefined {
  if (count.hoursUsed === null || count.hours === null) return undefined;
  const key = count.window === "week" ? "keepCount.hoursWeek" : "keepCount.hours";
  return { key, values: { used: count.hoursUsed, hours: count.hours } };
}

/// What flipping the switch will do.
export function nextLine(count: KeepCount): KeepLine {
  const next = count.next;
  switch (next.do) {
    case "startsTrial":
      return { key: "keepCount.next.startsTrial", values: { slots: next.slots, hours: next.hours } };
    case "keeps":
      return { key: "keepCount.next.keeps", values: { after: next.after, slots: count.slots } };
    case "full":
      return { key: "keepCount.next.full", values: { slots: count.slots } };
    case "hoursUsedUp":
      return { key: "keepCount.next.hoursUsedUp" };
    case "frees":
      return { key: "keepCount.next.frees", values: { after: next.after, slots: count.slots } };
  }
}

/// The share of hours used, 0 to 1, for a meter; undefined when not read.
export function hoursShare(count: KeepCount): number | undefined {
  if (count.hoursUsed === null || !count.hours) return undefined;
  return Math.min(1, Math.max(0, count.hoursUsed / count.hours));
}

/// Pips draw one dot a slot up to this many; a bigger plan draws a bar instead.
export const MAX_PIPS = 10;
