import { expect, test } from "bun:test";
import { compactingUsage, type SessionUsageStats } from "./usageStats";

const stats = (over: Partial<SessionUsageStats> = {}): SessionUsageStats => ({
  autocompact: "capped",
  autocompactCap: 400_000,
  updatedAt: 1,
  ...over,
});

const usage = { used: 339_900, size: 1_000_000, setup: 9_000 };

test("the context reads against the autocompact window, keeping the model's beside it (Leo: 400K, not 1M)", () => {
  expect(compactingUsage({ usage, usageStats: stats() })).toEqual({ ...usage, size: 400_000, modelWindow: 1_000_000 });
});

// Claude Code 2.1.353, `opus[1m]`: `get_context_usage` answers maxTokens 1000000 with nothing set,
// 400000 with `"autocompactSource": "settings"` (autoCompactWindow, --autocompact) or `"env"`.
test("Claude Code's /context window and its source are the reading, as /context reads it", () => {
  expect(compactingUsage({ usage, contextBreakdown: { maxTokens: 400_000, autocompactSource: "settings" } })).toEqual({
    ...usage,
    size: 400_000,
    modelWindow: 1_000_000,
    compactSource: "settings",
  });
  expect(compactingUsage({ usage, contextBreakdown: { maxTokens: 400_000, autocompactSource: "env" } })).toEqual({
    ...usage,
    size: 400_000,
    modelWindow: 1_000_000,
    compactSource: "env",
  });
  // Claude Code's own window (or a word this pane does not know) names no setting.
  for (const autocompactSource of ["auto", "model-default", "served", 7, undefined]) {
    expect(compactingUsage({ usage, contextBreakdown: { maxTokens: 400_000, autocompactSource } })).toEqual({
      ...usage,
      size: 400_000,
      modelWindow: 1_000_000,
    });
  }
});

// The verifier's finding 3: the ring read 34% of 1M, then 85% of 400K once a breakdown came. Now
// a report replaces acpmux's own reading of the settings, whichever is smaller.
test("Claude Code's report replaces acpmux's cap, so one chat never reads two windows", () => {
  // Claude Code compacts at the model's 1M though acpmux read a 400K cap (as it did of
  // CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=40 before it stopped reading a percentage as a window).
  expect(compactingUsage({ usage, usageStats: stats(), contextBreakdown: { maxTokens: 1_000_000 } })).toBe(usage);
  expect(
    compactingUsage({
      usage,
      usageStats: stats({ autocompactCap: 411_150 }),
      contextBreakdown: { maxTokens: 400_000 },
    }),
  ).toEqual({ ...usage, size: 400_000, modelWindow: 1_000_000 });
  expect(compactingUsage({ usage, usageStats: stats(), contextBreakdown: { maxTokens: 980_000 } })).toEqual({
    ...usage,
    size: 980_000,
    modelWindow: 1_000_000,
  });
  // A report that is no number is no report: acpmux's cap stands.
  for (const maxTokens of ["400000", 0, -1, NaN, Infinity, undefined]) {
    expect(compactingUsage({ usage, usageStats: stats(), contextBreakdown: { maxTokens } })).toEqual({
      ...usage,
      size: 400_000,
      modelWindow: 1_000_000,
    });
  }
  // At or over the model's window: the model's, the same object.
  for (const maxTokens of [1_000_000, 2_000_000]) {
    expect(compactingUsage({ usage, contextBreakdown: { maxTokens } })).toBe(usage);
  }
});

test("a reopened chat reads persisted context counts before a live usage event arrives", () => {
  expect(compactingUsage({ usageStats: stats({ contextTokens: 160_000, contextWindow: 1_000_000 }) })).toEqual({
    used: 160_000,
    size: 400_000,
    modelWindow: 1_000_000,
  });
});

test("a reported context breakdown supplies the reading when live and saved usage are absent", () => {
  expect(compactingUsage({ contextBreakdown: { totalTokens: 85_000, maxTokens: 200_000 } })).toEqual({
    used: 85_000,
    size: 200_000,
  });
});

test("a live reading, including zero after a reset, wins over older stored counts", () => {
  const live = { used: 0, size: 200_000, setup: 0 };
  expect(
    compactingUsage({ usage: live, usageStats: stats({ contextTokens: 160_000, contextWindow: 1_000_000 }) }),
  ).toEqual({ ...live, size: 200_000 });
});

test("a model window not yet known takes the cap and names no model window", () => {
  expect(compactingUsage({ usage: { used: 10_000, size: 0 }, usageStats: stats() })).toEqual({
    used: 10_000,
    size: 400_000,
  });
});

test("missing or invalid source counts stay unknown instead of becoming a synthetic zero", () => {
  expect(compactingUsage(undefined)).toBeUndefined();
  expect(compactingUsage({ usageStats: stats({ contextWindow: 200_000 }) })).toBeUndefined();
  expect(compactingUsage({ usageStats: stats({ contextTokens: 30_000 }) })).toBeUndefined();
  expect(compactingUsage({ usageStats: stats({ contextTokens: NaN, contextWindow: 200_000 }) })).toBeUndefined();
  expect(compactingUsage({ contextBreakdown: { maxTokens: 200_000 } })).toBeUndefined();
});

test("no smaller cap keeps the model's window, the same object", () => {
  const usage = { used: 50_000, size: 200_000, setup: 9_000 };
  expect(compactingUsage({ usage, usageStats: stats() })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ autocompact: "none", autocompactCap: undefined }) })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ autocompact: "unknown" }) })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ autocompactCap: undefined }) })).toBe(usage);
  expect(compactingUsage({ usage })).toBe(usage);
  expect(compactingUsage({ usageStats: stats() })).toBeUndefined();
});

// Verifier round 2: before Claude Code's first /context answer, a chat whose only autocompact
// setting is CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=40 read "/ 400K" of its 1M model. acpmux now sends
// that chat as uncapped (usage_stats.rs `autocompact`, `a_pct_override_is_no_400k_cap_of_a_1m_window`),
// so live and reopened readings stay on the model's window with no compaction line.
test("before the first /context report, a percentage-override chat reads its model's 1M window", () => {
  const uncapped = stats({ autocompact: "none", autocompactCap: undefined });
  expect(compactingUsage({ usage, usageStats: uncapped })).toBe(usage);
  expect(compactingUsage({ usageStats: { ...uncapped, contextTokens: 339_900, contextWindow: 1_000_000 } })).toEqual({
    used: 339_900,
    size: 1_000_000,
  });
  // The first report then names the same 1M window: no flip.
  expect(
    compactingUsage({
      usage,
      usageStats: uncapped,
      contextBreakdown: { maxTokens: 1_000_000, autocompactSource: "model-default" },
    }),
  ).toBe(usage);
});
