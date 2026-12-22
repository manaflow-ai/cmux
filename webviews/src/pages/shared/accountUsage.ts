/**
 * An account's plan usage as the Settings > Models account rows show it: how much room is left,
 * whether the account is running low or out, the tone of each window's bar, the time left until a
 * window resets, and which other account to switch to.
 *
 * Input is acpmux's `usageLimits` (`_acpmux/account/usage`): windows with `usedPercent` 0-100,
 * `resetsAt` in unix seconds and `windowMins`, and `readAt`, when the numbers were read (unix ms).
 * Every function takes the clock (`nowSeconds`, or `nowMs`), so callers and tests pass one clock.
 */
import type { AcpmuxUsageLimits } from "../../agent-session/acpmux/model";
import { intl } from "../../ui/intl";

export type UsageWindow = AcpmuxUsageLimits["windows"][number] & { group?: string };

/** At or under this share left, an account is running low. */
export const LOW_HEADROOM_PERCENT = 20;
/** A bar is amber from this share used, red from the next. */
export const WARN_USED_PERCENT = 80;
export const CRITICAL_USED_PERCENT = 90;

export type UsageTone = "ready" | "low" | "exhausted";
export type BarTone = "normal" | "warn" | "critical";

/** The share a window has left: a window whose reset time has passed is full again. */
function windowHeadroom(window: UsageWindow, nowSeconds: number): number {
  if (window.resetsAt !== undefined && window.resetsAt <= nowSeconds) return 100;
  return 100 - Math.min(100, Math.max(0, window.usedPercent));
}

/** The least room left across `windows` (0-100); undefined with no window. */
export function headroom(windows: readonly UsageWindow[] | undefined, nowSeconds: number): number | undefined {
  if (!windows?.length) return undefined;
  return Math.min(...windows.map((window) => windowHeadroom(window, nowSeconds)));
}

/** Ready, running low (at or under {@link LOW_HEADROOM_PERCENT} left) or exhausted (none left); undefined with no window. */
export function usageTone(windows: readonly UsageWindow[] | undefined, nowSeconds: number): UsageTone | undefined {
  const left = headroom(windows, nowSeconds);
  if (left === undefined) return undefined;
  if (left <= 0) return "exhausted";
  if (left <= LOW_HEADROOM_PERCENT) return "low";
  return "ready";
}

/** When an exhausted account is back: the latest reset among its full windows (unix seconds); undefined when one has no reset time. */
export function backAt(windows: readonly UsageWindow[] | undefined, nowSeconds: number): number | undefined {
  const full = (windows ?? []).filter((window) => windowHeadroom(window, nowSeconds) <= 0);
  if (!full.length || full.some((window) => window.resetsAt === undefined)) return undefined;
  return Math.max(...full.map((window) => window.resetsAt!));
}

/** A reading at least this old says its time under the bars, not only on hover. */
export const OLD_READING_MS = 5 * 60_000;

/** When `usage` was read (unix ms), if the reply said. */
export function readAt(usage: { readAt?: unknown } | null | undefined): number | undefined {
  const at = usage?.readAt;
  return typeof at === "number" && Number.isFinite(at) && at > 0 ? at : undefined;
}

/** A reading's time in `locale`: the time of day when it is today ("10:42"), else the day too. */
export function readingTime(at: number, nowMs: number, locale: string): string {
  const date = new Date(at);
  const today = new Date(nowMs).toDateString() === date.toDateString();
  const options: Intl.DateTimeFormatOptions = today
    ? { hour: "numeric", minute: "2-digit" }
    : { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" };
  return intl.DateTimeFormat(locale, options).format(date);
}

/** A bar's tone from its share used: amber from 80%, red from 90%. */
export function barTone(usedPercent: number): BarTone {
  if (usedPercent >= CRITICAL_USED_PERCENT) return "critical";
  if (usedPercent >= WARN_USED_PERCENT) return "warn";
  return "normal";
}

/** The time until `resetsAt`, short: "now", "47m", "3h 54m", "6d 7h". */
export function timeLeft(resetsAt: number, nowSeconds: number): string {
  const minutes = Math.max(0, Math.ceil((resetsAt - nowSeconds) / 60));
  if (minutes <= 0) return "now";
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return minutes % 60 ? `${hours}h ${minutes % 60}m` : `${hours}h`;
  const days = Math.floor(hours / 24);
  return hours % 24 ? `${days}d ${hours % 24}h` : `${days}d`;
}

/**
 * The windows a row draws, in order: the 5-hour window, then the week, then any other plan
 * window. A named group's windows (a model's own weekly limit, another model family's quota)
 * stay in the full usage card, so a row keeps to two meters.
 */
export function rowWindows(windows: readonly UsageWindow[] | undefined): UsageWindow[] {
  const plain = (windows ?? []).filter((window) => !window.group && !window.id.includes("_"));
  const rank = (id: string) => (id === "session" ? 0 : id === "weekly" ? 1 : 2);
  return [...plain].sort((a, b) => rank(a.id) - rank(b.id)).slice(0, 2);
}

/** One of a row's two usage numbers: a window's share used (0 once its reset passed), tone and reset. */
export type UsageCell = { id: "session" | "weekly"; used: number; tone: BarTone; resetsAt?: number; out: boolean };

/**
 * The two bars an account row shows, always both and in the same order, so every row reads the
 * same: the 5-hour window, then the week. A window the account does not report has no use in it
 * (Claude leaves out a 5-hour window nobody used), so it shows 0% with no reset time. With
 * neither window, no bars.
 */
export function usageCells(windows: readonly UsageWindow[] | undefined, nowSeconds: number): UsageCell[] {
  const reported = (["session", "weekly"] as const).some((id) => windows?.some((candidate) => candidate.id === id));
  if (!reported) return [];
  return (["session", "weekly"] as const).map((id): UsageCell => {
    const window = windows?.find((candidate) => candidate.id === id);
    if (!window) return { id, used: 0, tone: "normal", out: false };
    const passed = window.resetsAt !== undefined && window.resetsAt <= nowSeconds;
    const used = passed ? 0 : Math.round(Math.min(100, Math.max(0, window.usedPercent)));
    return {
      id,
      used,
      tone: barTone(used),
      ...(window.resetsAt !== undefined && !passed ? { resetsAt: window.resetsAt } : {}),
      out: used >= 100,
    };
  });
}

/**
 * The account to suggest when the current one runs low: among `others`, the one with the most
 * room left, if that is more than {@link LOW_HEADROOM_PERCENT}. The first one wins a tie; none
 * qualifies: undefined.
 */
export function switchTarget<T>(
  others: readonly { item: T; windows?: readonly UsageWindow[] }[],
  nowSeconds: number,
): T | undefined {
  let best: { item: T; left: number } | undefined;
  for (const other of others) {
    const left = headroom(other.windows, nowSeconds);
    if (left === undefined || left <= LOW_HEADROOM_PERCENT) continue;
    if (!best || left > best.left) best = { item: other.item, left };
  }
  return best?.item;
}

/**
 * Whether the account's plan is used up: its 5-hour or weekly window is full. A model's own limit
 * or another model family's quota (a group window) leaves the other models open, so it never marks
 * the whole account out.
 */
export function usageOut(usage: AcpmuxUsageLimits | null | undefined, nowMs: number): boolean {
  return usageTone(rowWindows(usage?.windows as UsageWindow[] | undefined), Math.floor(nowMs / 1000)) === "exhausted";
}
