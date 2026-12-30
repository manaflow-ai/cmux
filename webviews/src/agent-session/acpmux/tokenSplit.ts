// A turn's tokens, read from acpmux's records (hub/turn_usage.rs, claude_stdio/prompt_cache.rs).
// Every count but `context` is the turn's model calls added up, and each call reads the whole
// context again: a turn of 58 calls whose context ended at 125K read 4.7M, nearly all of it from
// the prompt cache. So "in" is never that sum: it is the uncached input (the fresh input and the
// cache's writes, what the turn sent the model new), the cache's reads are named apart as cached,
// and `context` is what the context held after the turn's last call (Leo, 2026-11-08: "I feel like
// you're overcounting it by a bit ... you can probably say cached, uncached, perhaps, like, amount
// from context").
import type { TurnTokenSplit } from "./model";

const CLAUDE_MODEL_RE = /claude|opus|sonnet|haiku/i;

const tokenCount = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0);
const nonNeg = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;
const positive = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined;

/// What the turn sent the model new: its fresh input and the cache's writes, over all its calls.
export const uncachedTokens = (split: TurnTokenSplit) => split.input + split.cacheWrite;

/// What its calls read again from the prompt cache, added up.
export const cachedTokens = (split: TurnTokenSplit) => split.cacheRead;

/// A marked call's split (claude_stdio/prompt_cache.rs `call_usage`): its output apart from what it
/// read, the fresh input, cache reads and cache writes, and the chat's context after it
/// (`contextTokens`, a main-loop call's only). Unset for a call that names no output or no input (an
/// older acpmux).
export function callTokenSplit(update: any, output: number | undefined): TurnTokenSplit | undefined {
  if (output === undefined || typeof update?.inputTokens !== "number") return undefined;
  const context = positive(update.contextTokens);
  const split: TurnTokenSplit = {
    output,
    input: tokenCount(update.inputTokens),
    cacheRead: tokenCount(update.cachedReadTokens),
    cacheWrite: tokenCount(update.cachedWriteTokens),
  };
  if (context !== undefined) split.context = context;
  return split;
}

/// The chat a `turn_result` is from, as acpmux's session summary names it: its harness and family,
/// and `backgroundsWork`, which acpmux sets for a chat running Claude Code over its stream
/// (claude-stdio), whatever its profile is named (hub/processes.rs `backgrounds_work`).
export type ResultHarness = { harness?: string; family?: string; backgroundsWork?: boolean };

function trimmedOf(value: string | undefined): string {
  if (!value) return "";
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(value.length - 1);
  return first > 32 && first < 128 && last > 32 && last < 128 ? value : value.trim();
}

function startsWithAsciiLower(value: string, lowerPrefix: string): boolean {
  const len = lowerPrefix.length;
  if (value.length < len) return false;
  for (let i = 0; i < len; i++) {
    let c = value.charCodeAt(i);
    if (c >= 65 && c <= 90) c |= 32;
    if (c !== lowerPrefix.charCodeAt(i)) return false;
  }
  return true;
}

function equalsAsciiLower(value: string, lowerTarget: string): boolean {
  return value.length === lowerTarget.length && startsWithAsciiLower(value, lowerTarget);
}

/// Whether a `turn_result`'s `inputTokens` is its fresh input alone. acpmux marks every record it
/// writes so (`inputExcludesCache`, hub/turn_usage.rs). An older acpmux wrote no mark: its Claude
/// records were fresh-only too (Claude names its input, cache reads and cache writes apart), but its
/// ACP records (Codex's, Gemini's) counted the cache in the input, so a Codex turn of 314.9K fresh
/// and 3M cached read "3.3M uncached". A Claude chat is told by how it runs where acpmux says
/// (`backgroundsWork`: Claude Code over its stream), else by its names: a harness that is a Claude
/// (`claude`, `claude-acp`), a Claude leaf family (`claude-sr2`), or the `cmux` model router's
/// profile (harness `cmux`, family `claude`: Claude Code too). Plain family `claude` alone is not
/// one, as opencode on a Claude model is filed under it with its own usage. With no chat named, the
/// record's model names a Claude. A record that says none of it is read as counting its cache, the
/// reading that can never count a token twice: at worst it shows a Claude turn's uncached input
/// low, never a Codex turn's cached reads again as uncached.
function inputIsFresh(msg: any, chat: ResultHarness | undefined): boolean {
  if (msg?.inputExcludesCache === true) return true;
  if (chat?.backgroundsWork === true) return true;
  const harness = trimmedOf(chat?.harness);
  const family = trimmedOf(chat?.family);
  if (harness || family) {
    return (
      startsWithAsciiLower(harness, "claude") ||
      startsWithAsciiLower(family, "claude-") ||
      (equalsAsciiLower(harness, "cmux") && equalsAsciiLower(family, "claude"))
    );
  }
  return typeof msg?.model === "string" && CLAUDE_MODEL_RE.test(msg.model);
}

/// A `turn_result`'s tokens (acpmux hub/turn_usage.rs), when it names its output and has any (an
/// all-zero result is an empty turn, with nothing to show), with its context and model calls when
/// the daemon names them (an older one does not). Its input is the fresh part alone: an older
/// acpmux's unmarked record of a harness that counted its cache in it has the cache taken out
/// (`inputIsFresh`), at no less than none.
export function resultTokenSplit(msg: any, chat?: ResultHarness): TurnTokenSplit | undefined {
  if (typeof msg?.outputTokens !== "number") return undefined;
  const output = tokenCount(msg.outputTokens);
  const cacheRead = tokenCount(msg.cacheReadTokens);
  const cacheWrite = tokenCount(msg.cacheWriteTokens);
  const rawInput = tokenCount(msg.inputTokens);
  const input = inputIsFresh(msg, chat) ? rawInput : Math.max(0, rawInput - cacheRead - cacheWrite);
  if (!(output + input + cacheRead + cacheWrite > 0)) return undefined;
  const context = positive(msg.contextTokens);
  const calls = positive(msg.modelCalls);
  const split: TurnTokenSplit = { output, input, cacheRead, cacheWrite };
  if (context !== undefined) split.context = context;
  if (calls !== undefined) split.calls = calls;
  return split;
}

/// The running turn's split with one more call: the counts add up, the call is counted, and the
/// context is the newest a main-loop call named (a subagent's call names none and leaves it).
export function addSplit(sum: TurnTokenSplit, call: TurnTokenSplit): TurnTokenSplit {
  const context = call.context ?? sum.context;
  const split: TurnTokenSplit = {
    output: sum.output + call.output,
    input: sum.input + call.input,
    cacheRead: sum.cacheRead + call.cacheRead,
    cacheWrite: sum.cacheWrite + call.cacheWrite,
  };
  if (context !== undefined) split.context = context;
  return split;
}

export const NO_TOKENS: TurnTokenSplit = { output: 0, input: 0, cacheRead: 0, cacheWrite: 0 };

/// Antigravity's per-turn usage object on a `usage_update` (`_meta.antigravity.turnUsage`, falling
/// back to `_meta.antigravity.usage`, matching `hub/turn_usage.rs` `antigravity_turn_usage`).
export function antigravityTurnUsage(update: any): Record<string, unknown> | undefined {
  const ag = update?._meta?.antigravity;
  if (!ag || typeof ag !== "object") return undefined;
  const turn = ag.turnUsage;
  if (turn && typeof turn === "object" && !Array.isArray(turn)) return turn;
  const usage = ag.usage;
  if (usage && typeof usage === "object" && !Array.isArray(usage)) return usage;
  return undefined;
}

/// Output tokens reported in an Antigravity cumulative `turnUsage` / `usage` object
/// (`outputTokens` / `output_tokens`, falling back to `totalTokens - inputTokens` as
/// `hub/turn_usage.rs` `generic_usage` does).
export function antigravityOutputTokens(ag: Record<string, unknown>): number | undefined {
  const direct = nonNeg(ag.outputTokens) ?? nonNeg(ag.output_tokens);
  if (direct !== undefined) return direct;
  const total = nonNeg(ag.totalTokens) ?? nonNeg(ag.total_tokens);
  if (total === undefined) return undefined;
  const input = nonNeg(ag.inputTokens) ?? nonNeg(ag.promptTokens) ?? nonNeg(ag.input_tokens);
  return input !== undefined ? Math.max(0, total - input) : undefined;
}

/// Cumulative turn token split from an Antigravity `usage_update` (`_meta.antigravity.turnUsage` /
/// `_meta.antigravity.usage`), matching `hub/turn_usage.rs` `generic_usage`: input excludes cache
/// only when explicitly marked or when `totalTokens` covers input + output + thought + cached.
export function antigravityTokenSplit(
  update: any,
  ag: Record<string, unknown>,
  output: number | undefined,
): TurnTokenSplit | undefined {
  if (output === undefined) return undefined;
  const input = nonNeg(ag.inputTokens) ?? nonNeg(ag.promptTokens) ?? nonNeg(ag.input_tokens);
  if (input === undefined) return undefined;
  const cacheRead =
    nonNeg(ag.cacheReadTokens) ??
    nonNeg(ag.cachedReadTokens) ??
    nonNeg(ag.cachedTokens) ??
    nonNeg(ag.cache_read_input_tokens) ??
    0;
  const cacheWrite =
    nonNeg(ag.cacheWriteTokens) ?? nonNeg(ag.cachedWriteTokens) ?? nonNeg(ag.cache_creation_input_tokens) ?? 0;
  const cached = cacheRead + cacheWrite;
  let fresh = ag.inputExcludesCache === true;
  if (!fresh && cached > 0) {
    const total = nonNeg(ag.totalTokens) ?? nonNeg(ag.total_tokens);
    if (total !== undefined) {
      const thought = nonNeg(ag.thoughtTokens) ?? nonNeg(ag.thoughtsTokens) ?? nonNeg(ag.reasoningTokens) ?? 0;
      fresh = total >= input + output + thought + cached;
    }
  }
  const context =
    positive(nonNeg(ag.contextTokens) ?? nonNeg(ag.context_tokens) ?? nonNeg(ag.used) ?? nonNeg(ag.contextUsed)) ??
    positive(update?.used) ??
    positive(input);
  const calls = positive(nonNeg(ag.modelCalls) ?? nonNeg(ag.model_calls) ?? nonNeg(ag.calls) ?? nonNeg(ag.numCalls));
  const split: TurnTokenSplit = {
    output,
    input: fresh ? input : Math.max(0, input - cached),
    cacheRead,
    cacheWrite,
  };
  if (context !== undefined) split.context = context;
  if (calls !== undefined) split.calls = calls;
  return split;
}

/// Merges a cumulative per-turn split (Antigravity `turnUsage`) into the turn's running split
/// using `Math.max` on cumulative counters so repeated updates never double-count, while taking
/// the latest `context` occupancy.
export function maxSplit(prev: TurnTokenSplit, next: TurnTokenSplit): TurnTokenSplit {
  const context = next.context ?? prev.context;
  const calls =
    next.calls !== undefined || prev.calls !== undefined ? Math.max(prev.calls ?? 0, next.calls ?? 0) : undefined;
  const split: TurnTokenSplit = {
    output: Math.max(prev.output, next.output),
    input: Math.max(prev.input, next.input),
    cacheRead: Math.max(prev.cacheRead, next.cacheRead),
    cacheWrite: Math.max(prev.cacheWrite, next.cacheWrite),
  };
  if (context !== undefined) split.context = context;
  if (calls !== undefined && calls > 0) split.calls = calls;
  return split;
}
