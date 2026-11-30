// Usage insight catalog 3, cold returns (hq docs/design/usage-efficiency-insights.md): "a large-context
// prompt after more than the cache lifetime idle", whose cost is "the whole context written again on
// return". Settings > Advanced > Experiments > Cold Return Insight (off by default) names it under the
// turn that paid for it. Presentation only: it reads the turn's own reported tokens and the idle gap
// before its prompt; nothing is sent, stored or changed.
import type { TurnTokenSplit } from "../model";

/// The Experiments switch (`experiments.coldReturnInsight`).
export const COLD_RETURN_SWITCH = "coldReturnInsight";

/// The prompt cache's default lifetime (Anthropic: 5 minutes). An idle shorter than this keeps the cache warm.
export const CACHE_LIFETIME_MS = 5 * 60_000;

/// A context this large written again is worth naming; a small chat's rewrite is noise.
export const COLD_RETURN_MIN_TOKENS = 20_000;

export type ColdReturn = { idleMs: number; rewritten: number };

/// The cold return a turn paid for, if any: its prompt came more than the cache lifetime after the
/// previous turn ended, and the turn wrote a large context to the cache again (more written than read).
export function coldReturnOf(
  previousEndAt: number | undefined,
  promptAt: number | undefined,
  tokens: TurnTokenSplit | undefined,
): ColdReturn | undefined {
  if (previousEndAt === undefined || promptAt === undefined || !tokens) return undefined;
  const idleMs = promptAt - previousEndAt;
  if (!Number.isFinite(idleMs) || idleMs <= CACHE_LIFETIME_MS) return undefined;
  const rewritten = tokens.cacheWrite;
  if (!Number.isSafeInteger(rewritten) || rewritten < COLD_RETURN_MIN_TOKENS) return undefined;
  if (rewritten <= tokens.cacheRead) return undefined;
  return { idleMs, rewritten };
}

/// "12 min", "2 h 5 min": the idle the note names.
export function idleSpan(ms: number): string {
  const minutes = Math.max(1, Math.round(ms / 60_000));
  if (minutes < 60) return `${minutes} min`;
  const hours = Math.floor(minutes / 60);
  const rest = minutes % 60;
  return rest ? `${hours} h ${rest} min` : `${hours} h`;
}
