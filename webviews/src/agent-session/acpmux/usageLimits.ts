import type { Translate } from "./i18n";
import type { AcpmuxUsageLimits } from "./model";
import { intl } from "../../ui/intl";

type LimitWindow = AcpmuxUsageLimits["windows"][number];

const MAX_JS_DATE_MS = 8.64e15;
const RESET_TIME_OPTS: Intl.DateTimeFormatOptions = {
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "2-digit",
  timeZoneName: "short",
};
const TIME_ONLY_OPTS: Intl.DateTimeFormatOptions = { hour: "numeric", minute: "2-digit" };
const WEEKDAY_OPTS: Intl.DateTimeFormatOptions = { weekday: "short" };
const MONTH_DAY_OPTS: Intl.DateTimeFormatOptions = { month: "short", day: "numeric" };
const PERCENT_FMT_OPTS: Intl.NumberFormatOptions = { maximumFractionDigits: 1 };
const CREDITS_FMT_OPTS: Intl.NumberFormatOptions = { maximumFractionDigits: 2 };
const PLAN_SEP_RE = /[_\s-]+/;

const finite = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value);
const nonEmpty = (value: unknown): value is string => typeof value === "string" && value.trim() !== "";

function creditsOf(value: unknown): AcpmuxUsageLimits["credits"] {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const { balance, unlimited } = value as Record<string, unknown>;
  if (unlimited === true) return { unlimited: true };
  return nonEmpty(balance) ? { balance: balance.trim() } : undefined;
}

/// acpmux's `usageLimits` (Claude's from claude_stdio/usage_limits.rs, Codex's from
/// codex_app_server/usage_limits.rs) when it is well formed: windows without an id or a finite
/// percent are dropped, a reset time is kept only when it is a real one, and nothing is left of a
/// value with neither a window nor credits.
export function usageLimitsOf(value: unknown): AcpmuxUsageLimits | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as { windows?: unknown; plan?: unknown; credits?: unknown };
  const windows = Array.isArray(raw.windows) ? raw.windows : [];
  const kept: LimitWindow[] = [];
  for (const entry of windows) {
    if (!entry || typeof entry !== "object") continue;
    const { id, usedPercent, resetsAt, windowMins } = entry as Record<string, unknown>;
    if (typeof id !== "string" || !id.trim() || !finite(usedPercent)) continue;
    const limit: LimitWindow = { id, usedPercent: Math.min(100, Math.max(0, usedPercent)) };
    // A time JavaScript's Date cannot hold would throw when formatted; drop it like a missing one.
    if (finite(resetsAt) && resetsAt > 0 && resetsAt * 1000 <= MAX_JS_DATE_MS) {
      limit.resetsAt = resetsAt;
    }
    if (finite(windowMins) && windowMins > 0) limit.windowMins = windowMins;
    kept.push(limit);
  }
  const credits = creditsOf(raw.credits);
  if (!kept.length && !credits) return undefined;
  const limits: AcpmuxUsageLimits = { windows: kept };
  if (nonEmpty(raw.plan)) limits.plan = raw.plan.trim();
  if (credits) limits.credits = credits;
  return limits;
}

function windowName(id: string, t: Translate): string {
  switch (id) {
    case "session":
      return t("status.usageLimit.session");
    case "weekly":
      return t("status.usageLimit.weekly");
    case "weekly_opus":
      return t("status.usageLimit.weeklyOpus");
    case "weekly_sonnet":
      return t("status.usageLimit.weeklySonnet");
    default:
      return id;
  }
}

/// The reset time with its date and time zone: a weekly window can reset days from now.
export function resetTime(seconds: number, locale?: string): string {
  try {
    return intl.DateTimeFormat(locale, RESET_TIME_OPTS).format(seconds * 1000);
  } catch {
    return intl.DateTimeFormat(undefined, RESET_TIME_OPTS).format(seconds * 1000);
  }
}

function percent(value: number, locale?: string): string {
  try {
    return intl.NumberFormat(locale, PERCENT_FMT_OPTS).format(value);
  } catch {
    return String(Math.round(value * 10) / 10);
  }
}

/// The Session status card's Usage limits value: a harness's own text as it is, or each window
/// acpmux reported with its share used and, only when it was reported, its reset time. Unset when
/// there is nothing to show (the card says No limit reported yet, or hides the row).
export function usageLimitsLabel(value: unknown, t: Translate, locale?: string): string | undefined {
  if (typeof value === "string") return value.trim() || undefined;
  const limits = usageLimitsOf(value);
  if (!limits?.windows.length) return undefined;
  let out = "";
  const windows = limits.windows;
  for (let i = 0; i < windows.length; i += 1) {
    const limit = windows[i]!;
    const name = windowName(limit.id, t);
    const pct = percent(limit.usedPercent, locale);
    const entry =
      limit.resetsAt === undefined
        ? t("status.usageLimit.used", { name, percent: pct })
        : t("status.usageLimit.usedResets", { name, percent: pct, time: resetTime(limit.resetsAt, locale) });
    out = i === 0 ? entry : `${out} · ${entry}`;
  }
  return out;
}

// The plan usage popover and Session Info's Plan limits rows (PlanUsageCard.tsx), after Claude
// desktop's "Plan usage limits" card and Codex's ring popover (Leo, 2026-11-04).

/// The share of the plan the ring draws: the window closest to its cap, since that one stops the
/// chat first. Unset with no window (credits alone fill no ring).
export function planUsedFraction(limits: AcpmuxUsageLimits | undefined): number | undefined {
  const windows = limits?.windows;
  if (!windows?.length) return undefined;
  let maxUsed = windows[0]!.usedPercent;
  for (let i = 1; i < windows.length; i += 1) {
    const used = windows[i]!.usedPercent;
    if (used > maxUsed) maxUsed = used;
  }
  return maxUsed / 100;
}

/// A window's name as the references write it: "5-hour limit", "Weekly limit", "Weekly · Opus"; a
/// Codex window of another length by its length, and one with none as "Limit".
export function planWindowName(limit: LimitWindow, t: Translate): string {
  switch (limit.id) {
    case "session":
      return t("planUsage.window.session");
    case "weekly":
      return t("planUsage.window.weekly");
    case "weekly_opus":
      return t("planUsage.window.weeklyOpus");
    case "weekly_sonnet":
      return t("planUsage.window.weeklySonnet");
  }
  const minutes = limit.windowMins;
  if (minutes === undefined) return t("planUsage.window.other");
  if (minutes < 60) return t("planUsage.window.minutes", { minutes });
  if (minutes < 1440) return t("planUsage.window.hours", { hours: Math.round(minutes / 60) });
  return t("planUsage.window.days", { days: Math.round(minutes / 1440) });
}

/// When the window resets, as Claude desktop says it: the time alone within the next day
/// ("Resets at 10:00 PM"), the weekday and time within the week ("Resets Mon 3:00 PM"), else the
/// date. Unset when the harness gave no reset time.
export function planResetLabel(
  limit: LimitWindow,
  t: Translate,
  now: number = Date.now(),
  locale?: string,
): string | undefined {
  if (limit.resetsAt === undefined) return undefined;
  const at = limit.resetsAt * 1000;
  const format = (options: Intl.DateTimeFormatOptions) => {
    try {
      return intl.DateTimeFormat(locale, options).format(at);
    } catch {
      return intl.DateTimeFormat(undefined, options).format(at);
    }
  };
  const time = format(TIME_ONLY_OPTS);
  const ahead = at - now;
  if (ahead < 24 * 3_600_000) return t("planUsage.resetsAt", { time });
  const day = format(ahead < 6 * 24 * 3_600_000 ? WEEKDAY_OPTS : MONTH_DAY_OPTS);
  return t("planUsage.resetsOn", { day, time });
}

/// A window's share as the popover writes it: whole percent, never "0%" for a sliver used.
export function planPercent(usedPercent: number): number {
  return usedPercent > 0 && usedPercent < 1 ? 1 : Math.round(usedPercent);
}

/// The plan's name as a title: Codex's `pro` reads "Pro".
export function planName(plan: string | undefined): string | undefined {
  if (!plan) return undefined;
  const parts = plan.split(PLAN_SEP_RE);
  let out = "";
  for (let i = 0; i < parts.length; i += 1) {
    const word = parts[i]!;
    if (!word) continue;
    const titled = word[0]!.toUpperCase() + word.slice(1);
    out = out ? `${out} ${titled}` : titled;
  }
  return out;
}

/// The credits value: "56,766 credits" for a whole balance, the balance as sent otherwise, or
/// "Unlimited". Unset with no credits reported.
export function planCreditsLabel(
  credits: AcpmuxUsageLimits["credits"],
  t: Translate,
  locale?: string,
): string | undefined {
  if (!credits) return undefined;
  if (credits.unlimited) return t("planUsage.creditsUnlimited");
  if (!credits.balance) return undefined;
  const value = Number(credits.balance);
  let count = credits.balance;
  if (Number.isFinite(value)) {
    try {
      count = intl.NumberFormat(locale, CREDITS_FMT_OPTS).format(value);
    } catch {
      count = String(value);
    }
  }
  return t("planUsage.creditsValue", { count });
}

/// The page where the harness's account shows its usage in full, by the chat's family: Claude's
/// usage settings and Codex's. Unset for any other harness, so no link is drawn that may be wrong.
export function planUsageUrl(family: string | undefined): string | undefined {
  const name = family?.toLowerCase() ?? "";
  if (name.startsWith("claude")) return "https://claude.ai/settings/usage";
  if (name.startsWith("codex")) return "https://chatgpt.com/codex/settings/usage";
  return undefined;
}

/// Session Info's Plan limits rows (Usage section, web and native): each window's name with its
/// share used and, when reported, its reset time, then the credits. Empty with none reported.
export function planLimitRows(
  limits: AcpmuxUsageLimits | undefined,
  t: Translate,
  now: number = Date.now(),
  locale?: string,
): { id: string; name: string; value: string }[] {
  if (!limits) return [];
  const rows: { id: string; name: string; value: string }[] = [];
  const windows = limits.windows;
  for (let i = 0; i < windows.length; i += 1) {
    const limit = windows[i]!;
    const pct = t("planUsage.percentUsed", { percent: planPercent(limit.usedPercent) });
    const reset = planResetLabel(limit, t, now, locale);
    rows.push({ id: limit.id, name: planWindowName(limit, t), value: reset ? `${pct} · ${reset}` : pct });
  }
  const credits = planCreditsLabel(limits.credits, t, locale);
  if (credits) rows.push({ id: "credits", name: t("planUsage.credits"), value: credits });
  return rows;
}

// The even-pace mark on each plan usage bar (Leo, 2026-11-23, usage per account: "Settings shows
// each signed-in account's limits with even-pace marks"): where the bar would stand if the window
// were spent evenly, so a share used ahead of the clock reads at a glance.

/// A window's length in seconds: what the harness reported, else Claude's own by its id (5 hours,
/// a week). Unset for a window of unknown length.
function planWindowSeconds(limit: LimitWindow): number | undefined {
  if (limit.windowMins !== undefined && limit.windowMins > 0) return limit.windowMins * 60;
  if (limit.id === "session") return 300 * 60;
  if (limit.id === "weekly" || limit.id.startsWith("weekly_")) return 10080 * 60;
  return undefined;
}

/// The share of the window already elapsed at `nowMs` (0..1): the even-pace position. Unset with no
/// reset time or no known length, so no mark is drawn that may be wrong.
export function planEvenPace(limit: LimitWindow, nowMs: number = Date.now()): number | undefined {
  if (limit.resetsAt === undefined) return undefined;
  const length = planWindowSeconds(limit);
  if (length === undefined || !Number.isFinite(nowMs)) return undefined;
  const elapsed = (length - (limit.resetsAt - nowMs / 1000)) / length;
  return Math.min(1, Math.max(0, elapsed));
}

/// How far past even pace (in percentage points) a window may run before its bar takes the warning
/// color: a few points of slack so a window right on pace does not flicker.
export const PLAN_PACE_MARGIN = 5;

/// Whether the window is used ahead of even pace (past the margin). False with no pace.
export function planAheadOfPace(limit: LimitWindow, pace: number | undefined): boolean {
  return pace !== undefined && limit.usedPercent > pace * 100 + PLAN_PACE_MARGIN;
}
