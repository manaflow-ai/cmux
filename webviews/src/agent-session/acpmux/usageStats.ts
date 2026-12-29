// What a session spends, as acpmux reads it from the harness's transcript (`usageStats` on every
// session summary, `ls --json` row and peer row). Leo, 2026-10-30: "that visibility into
// huge-blue guys was (and is?) pretty bad i feel like we can make more improvements to
// acpmux/cmux-next". Four deputies ran for hours with no autocompact cap at 290-330k of context
// and 67-90 subagents each, and nothing in the app showed it. Session Info, the session hover
// card and the Sessions by usage list read these numbers; acpmux recomputes them on each list
// read and at turn end, so the pane adds no timer and no per-token work for them.

import type { Translate } from "./i18n";
import type { AcpmuxSnapshot } from "./model";
import { intl } from "../../ui/intl";

/** acpmux's `usageStats` (ao-vis-data's contract). Absent while the harness has no readable
 *  transcript; a number acpmux could not read is absent here too. */
export type SessionUsageStats = {
  /** The harness executable as launched (`claude-sr2`, `claude`, `codex-acp`). */
  launcher?: string;
  /** Whether the session compacts on its own (acpmux `autocompact`): `capped`, `none` (no
   *  --autocompact or CLAUDE_CODE_AUTO_COMPACT_WINDOW), or `unknown` (also when acpmux sent none).
   *  Only `none` is a session to warn about. */
  autocompact: "capped" | "none" | "unknown";
  /** The autocompact window in tokens, when acpmux read it. */
  autocompactCap?: number;
  /** Input and cache tokens of the last model call: what each call carries now. */
  contextTokens?: number;
  contextWindow?: number;
  /** Each count is absent when acpmux did not send it: unknown, never a synthesized zero. */
  compactions24h?: number;
  subagentsLive?: number;
  subagents1h?: number;
  /** Subagents spawned in the last 24 hours. */
  subagents24h?: number;
  /** Input, output, cache read and cache write tokens of the last 24 hours. */
  tokens24h?: number;
  costUsd24h?: number;
  /** Model calls of the last 24 hours, subagents' included. */
  calls24h?: number;
  /** Of those calls' prompt tokens (input, cache reads and cache writes), the share the prompt
   *  cache served, 0 to 1. Leo, 2026-11-03, on the hour-long prompt cache: "wow that's such a
   *  big win that cmux-next/acpmux can get....": the share and the cost per call show the win. */
  cacheReadShare24h?: number;
  /** `costUsd24h` over the priced calls: what one call costs at list prices. */
  costPerCallUsd24h?: number;
  updatedAt: number;
};

const count = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;
const share = (value: unknown) => {
  const n = count(value);
  return n !== undefined && n <= 1 ? n : undefined;
};
const label = (value: unknown) => (typeof value === "string" && value ? value : undefined);

const COST_WHOLE_OPTS: Intl.NumberFormatOptions = {
  style: "currency",
  currency: "USD",
  maximumFractionDigits: 0,
  minimumFractionDigits: 0,
};
const COST_CENTS_OPTS: Intl.NumberFormatOptions = {
  style: "currency",
  currency: "USD",
  maximumFractionDigits: 2,
  minimumFractionDigits: 2,
};
const SHARE_OPTS: Intl.NumberFormatOptions = {
  style: "percent",
  minimumFractionDigits: 1,
  maximumFractionDigits: 1,
};
const SMALL_COST_OPTS: Intl.NumberFormatOptions = {
  style: "currency",
  currency: "USD",
  maximumSignificantDigits: 2,
};
const COMPACT_TOKEN_OPTS: Intl.NumberFormatOptions = { notation: "compact", maximumFractionDigits: 1 };

/** acpmux's `usageStats`, or undefined when it sent none or sent something else. */
export function usageStatsOf(value: unknown): SessionUsageStats | undefined {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const updatedAt = count(raw.updatedAt);
  if (updatedAt === undefined) return undefined;
  const stats: SessionUsageStats = {
    autocompact: raw.autocompact === "capped" || raw.autocompact === "none" ? raw.autocompact : "unknown",
    updatedAt,
  };
  const launcher = label(raw.launcher);
  if (launcher !== undefined) stats.launcher = launcher;
  // A cap of 0 is no window: acpmux never sends one.
  const autocompactCap = count(raw.autocompactCap);
  if (autocompactCap) stats.autocompactCap = autocompactCap;
  const contextTokens = count(raw.contextTokens);
  if (contextTokens !== undefined) stats.contextTokens = contextTokens;
  const contextWindow = count(raw.contextWindow);
  if (contextWindow) stats.contextWindow = contextWindow;
  const compactions24h = count(raw.compactions24h);
  if (compactions24h !== undefined) stats.compactions24h = compactions24h;
  const subagentsLive = count(raw.subagentsLive);
  if (subagentsLive !== undefined) stats.subagentsLive = subagentsLive;
  const subagents1h = count(raw.subagents1h);
  if (subagents1h !== undefined) stats.subagents1h = subagents1h;
  const subagents24h = count(raw.subagents24h);
  if (subagents24h !== undefined) stats.subagents24h = subagents24h;
  const tokens24h = count(raw.tokens24h);
  if (tokens24h !== undefined) stats.tokens24h = tokens24h;
  const costUsd24h = count(raw.costUsd24h);
  if (costUsd24h !== undefined) stats.costUsd24h = costUsd24h;
  const calls24h = count(raw.calls24h);
  if (calls24h !== undefined) stats.calls24h = calls24h;
  const cacheReadShare24h = share(raw.cacheReadShare24h);
  if (cacheReadShare24h !== undefined) stats.cacheReadShare24h = cacheReadShare24h;
  const costPerCallUsd24h = count(raw.costPerCallUsd24h);
  if (costPerCallUsd24h !== undefined) stats.costPerCallUsd24h = costPerCallUsd24h;
  return stats;
}

/** `usageStatsOf(value)`, or `previous` when that reads the same: a snapshot per token then hands
 *  Usage the same object, so it draws nothing again until acpmux's numbers change. */
export function sameUsageStats(value: unknown, previous: SessionUsageStats | undefined): SessionUsageStats | undefined {
  const next = usageStatsOf(value);
  if (!next || !previous) return next;
  if (
    next.updatedAt === previous.updatedAt &&
    next.autocompact === previous.autocompact &&
    next.launcher === previous.launcher &&
    next.autocompactCap === previous.autocompactCap &&
    next.contextTokens === previous.contextTokens &&
    next.contextWindow === previous.contextWindow &&
    next.compactions24h === previous.compactions24h &&
    next.subagentsLive === previous.subagentsLive &&
    next.subagents1h === previous.subagents1h &&
    next.subagents24h === previous.subagents24h &&
    next.tokens24h === previous.tokens24h &&
    next.costUsd24h === previous.costUsd24h &&
    next.calls24h === previous.calls24h &&
    next.cacheReadShare24h === previous.cacheReadShare24h &&
    next.costPerCallUsd24h === previous.costPerCallUsd24h
  ) {
    return previous;
  }
  return next;
}

/** "$1,240" from 1240.4, "$12.40", "$0.08": whole dollars from $100, cents below. */
export function usageCost(usd: number, locale?: string): string {
  return intl.NumberFormat(locale, usd >= 100 ? COST_WHOLE_OPTS : COST_CENTS_OPTS).format(usd);
}

/** "94.3%" from 0.9431: one decimal, so a 94.3% and a 98.1% chat read apart. */
export function usageShare(share: number, locale?: string): string {
  return intl.NumberFormat(locale, SHARE_OPTS).format(share);
}

/** "$0.35", "$0.004": a call can cost under a cent, so small costs keep two significant digits. */
export function usageCallCost(usd: number, locale?: string): string {
  if (usd >= 0.01) return usageCost(usd, locale);
  return intl.NumberFormat(locale, SMALL_COST_OPTS).format(usd);
}

/** How Usage draws the prompt cache's numbers: two rows (shipped), or one row with both. */
export type UsageCacheLayout = "rows" | "combined";

/** Usage's prompt cache rows for this chat (web and native panels): the share of prompt tokens
 *  the cache served and the cost of one call, each over the last 24 hours. A number acpmux did
 *  not send reads as the unknown mark. */
export function cacheUsageRows(
  t: Translate,
  stats: SessionUsageStats,
  locale?: string,
  layout: UsageCacheLayout = "rows",
): { id: string; name: string; value: string }[] {
  const shareText = stats.cacheReadShare24h === undefined ? UNKNOWN : usageShare(stats.cacheReadShare24h, locale);
  const costText = stats.costPerCallUsd24h === undefined ? UNKNOWN : usageCallCost(stats.costPerCallUsd24h, locale);
  if (layout === "combined")
    return [
      {
        id: "cache",
        name: t("sessionInfo.usage.promptCache24h"),
        value: t("sessionInfo.usage.promptCacheValue", { share: shareText, cost: costText }),
      },
    ];
  return [
    { id: "cache-read", name: t("sessionInfo.usage.cacheRead24h"), value: shareText },
    { id: "call-cost", name: t("sessionInfo.usage.costPerCall24h"), value: costText },
  ];
}

/** What an unknown number shows: never a synthesized 0 or $0.00. */
export const UNKNOWN = "—";

/** "312K", "1.2M": the compact token count the Context section uses. */
export function usageTokens(tokens: number, locale?: string): string {
  return intl.NumberFormat(locale, COMPACT_TOKEN_OPTS).format(tokens);
}

/** How the Sessions by usage list orders its rows. */
export type UsageSort = "cost" | "context";

/** The sessions with usage, highest first by `sort`; ties by the other measure, then by id so a
 *  refresh never reorders equal rows. Sessions without `usageStats` are left out. */
export function byUsage<T extends { sessionId: string; usageStats?: SessionUsageStats }>(
  sessions: readonly T[],
  sort: UsageSort,
): T[] {
  const out: T[] = [];
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = sessions[i]!;
    if (entry.usageStats) out.push(entry);
  }
  const byCost = sort === "cost";
  out.sort((a, b) => {
    const aCost = a.usageStats?.costUsd24h ?? -1;
    const bCost = b.usageStats?.costUsd24h ?? -1;
    const aCtx = a.usageStats?.contextTokens ?? -1;
    const bCtx = b.usageStats?.contextTokens ?? -1;
    const primary = byCost ? bCost - aCost : bCtx - aCtx;
    if (primary !== 0) return primary;
    const secondary = byCost ? bCtx - aCtx : bCost - aCost;
    if (secondary !== 0) return secondary;
    return a.sessionId < b.sessionId ? -1 : a.sessionId > b.sessionId ? 1 : 0;
  });
  return out;
}

type ContextUsage = NonNullable<AcpmuxSnapshot["summary"]>["usage"];

/** Live context usage, or the harness's stored reading before a live event arrives, read against
 *  the window the session compacts at, as Claude Code's own
 *  /context reads it (Leo 2026-10-20, of a ring that read "213.1K of 1M tokens": "I usually have,
 *  like, 400K on my typical [Claude] sessions"; 2026-11-02, of "/ 1M" on a 400k chat: "whatever a
 *  user set their compact window to it should be that instead of always showing the defautl"). The
 *  smaller of the window /context itself names (`breakdown.maxTokens`, which already reads the
 *  person's autocompact setting) and acpmux's autocompact cap, each only when it is under the
 *  model's window. `usage` itself when neither is. */
export function compactingUsage(
  usage: ContextUsage,
  stats: SessionUsageStats | undefined,
  breakdown?: { maxTokens?: unknown; totalTokens?: unknown },
): ContextUsage {
  let reading = usage;
  if (!reading) {
    const savedUsed = count(stats?.contextTokens);
    const savedSize = count(stats?.contextWindow);
    const reportedUsed = count(breakdown?.totalTokens);
    const reportedSize = count(breakdown?.maxTokens);
    if (savedUsed !== undefined && savedSize !== undefined && savedSize > 0)
      reading = { used: savedUsed, size: savedSize };
    else if (reportedUsed !== undefined && reportedSize !== undefined && reportedSize > 0)
      reading = { used: reportedUsed, size: reportedSize };
  }
  if (!reading) return undefined;
  const under = (n: unknown) =>
    typeof n === "number" && Number.isFinite(n) && n > 0 && (reading.size <= 0 || n < reading.size) ? n : undefined;
  const first = under(breakdown?.maxTokens);
  const second = under(stats?.autocompact === "capped" ? stats.autocompactCap : undefined);
  const capped = first === undefined ? second : second === undefined ? first : Math.min(first, second);
  return capped === undefined ? reading : { ...reading, size: capped };
}
