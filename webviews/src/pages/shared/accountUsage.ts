/**
 * An account's plan usage as the Settings > Models account rows show it: how much room is left,
 * whether the account is running low or out, the tone of each window's bar, the time left until a
 * window resets, and which other account to switch to.
 *
 * Input is acpmux's `usageLimits` (`_acpmux/account/usage`): windows with `usedPercent` 0-100,
 * `resetsAt` in unix seconds and `windowMins`. Every function takes `nowSeconds`, so callers and
 * tests pass one clock.
 */
import type { AcpmuxUsageLimits } from "../../agent-session/acpmux/model";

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
  let least = Infinity;
  for (let i = 0; i < windows.length; i += 1) {
    const room = windowHeadroom(windows[i]!, nowSeconds);
    if (room < least) least = room;
  }
  return least;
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
  if (!windows?.length) return undefined;
  let latest = -Infinity;
  let hasFull = false;
  for (let i = 0; i < windows.length; i += 1) {
    const window = windows[i]!;
    if (windowHeadroom(window, nowSeconds) > 0) continue;
    if (window.resetsAt === undefined) return undefined;
    hasFull = true;
    if (window.resetsAt > latest) latest = window.resetsAt;
  }
  return hasFull ? latest : undefined;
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
  if (!windows?.length) return [];
  let r0a: UsageWindow | undefined;
  let r0b: UsageWindow | undefined;
  let r1a: UsageWindow | undefined;
  let r1b: UsageWindow | undefined;
  let r2a: UsageWindow | undefined;
  let r2b: UsageWindow | undefined;
  for (let i = 0; i < windows.length; i += 1) {
    const window = windows[i]!;
    if (window.group || window.id.includes("_")) continue;
    if (window.id === "session") {
      if (!r0a) r0a = window;
      else if (!r0b) r0b = window;
    } else if (window.id === "weekly") {
      if (!r1a) r1a = window;
      else if (!r1b) r1b = window;
    } else if (!r2a) {
      r2a = window;
    } else if (!r2b) {
      r2b = window;
    }
  }
  const out: UsageWindow[] = [];
  if (r0a) out.push(r0a);
  if (r0b) out.push(r0b);
  if (out.length < 2 && r1a) out.push(r1a);
  if (out.length < 2 && r1b) out.push(r1b);
  if (out.length < 2 && r2a) out.push(r2a);
  if (out.length < 2 && r2b) out.push(r2b);
  return out;
}

/** One of a row's two usage numbers: a window's share used (0 once its reset passed), tone and reset. */
export type UsageCell = { id: "session" | "weekly"; used: number; tone: BarTone; resetsAt?: number; out: boolean };

function buildUsageCell(id: "session" | "weekly", window: UsageWindow | undefined, nowSeconds: number): UsageCell {
  if (!window) return { id, used: 0, tone: "normal", out: false };
  const passed = window.resetsAt !== undefined && window.resetsAt <= nowSeconds;
  const used = passed ? 0 : Math.round(Math.min(100, Math.max(0, window.usedPercent)));
  return window.resetsAt !== undefined && !passed
    ? { id, used, tone: barTone(used), resetsAt: window.resetsAt, out: used >= 100 }
    : { id, used, tone: barTone(used), out: used >= 100 };
}

/**
 * The two bars an account row shows, always both and in the same order, so every row reads the
 * same: the 5-hour window, then the week. A window the account does not report has no use in it
 * (Claude leaves out a 5-hour window nobody used), so it shows 0% with no reset time. With
 * neither window, no bars.
 */
export function usageCells(windows: readonly UsageWindow[] | undefined, nowSeconds: number): UsageCell[] {
  if (!windows?.length) return [];
  let sessionWin: UsageWindow | undefined;
  let weeklyWin: UsageWindow | undefined;
  for (let i = 0; i < windows.length; i += 1) {
    const candidate = windows[i]!;
    if (!sessionWin && candidate.id === "session") sessionWin = candidate;
    else if (!weeklyWin && candidate.id === "weekly") weeklyWin = candidate;
    if (sessionWin && weeklyWin) break;
  }
  if (!sessionWin && !weeklyWin) return [];
  return [buildUsageCell("session", sessionWin, nowSeconds), buildUsageCell("weekly", weeklyWin, nowSeconds)];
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
