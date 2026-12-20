import { expect, test } from "bun:test";
import { compactingUsage, type SessionUsageStats } from "./usageStats";

const stats = (over: Partial<SessionUsageStats> = {}): SessionUsageStats => ({
  autocompact: "capped",
  autocompactCap: 400_000,
  updatedAt: 1,
  ...over,
});

const usage = { used: 213_100, size: 1_000_000, setup: 9_000 };
const claude = { family: "claude", usage, usageStats: stats() };

test("a Claude 1M model window stays visible with a separate 400K autocompact cap", () => {
  expect(compactingUsage(claude)).toBe(usage);
  expect(compactingUsage({ ...claude, usage: { ...usage, size: 0 } })).toEqual({ ...usage, size: 400_000 });
  expect(compactingUsage({ harness: "claude-work", usage, usageStats: stats() })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ launcher: "claude" }) })).toBe(usage);
});

test("other and unidentified harnesses retain their configured compaction window", () => {
  const capped = { ...usage, size: 400_000 };
  expect(compactingUsage({ ...claude, family: "codex", harness: "claude" })).toEqual(capped);
  expect(compactingUsage({ usage, usageStats: stats() })).toEqual(capped);
});

test("a reopened Claude chat reads persisted context counts before a live usage event arrives", () => {
  expect(
    compactingUsage({ family: "claude", usageStats: stats({ contextTokens: 160_000, contextWindow: 1_000_000 }) }),
  ).toEqual({
    used: 160_000,
    size: 1_000_000,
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
  ).toBe(live);
});

test("missing or invalid source counts stay unknown instead of becoming a synthetic zero", () => {
  expect(compactingUsage(undefined)).toBeUndefined();
  expect(compactingUsage({ usageStats: stats({ contextWindow: 200_000 }) })).toBeUndefined();
  expect(compactingUsage({ usageStats: stats({ contextTokens: 30_000 }) })).toBeUndefined();
  expect(compactingUsage({ usageStats: stats({ contextTokens: NaN, contextWindow: 200_000 }) })).toBeUndefined();
  expect(compactingUsage({ contextBreakdown: { maxTokens: 200_000 } })).toBeUndefined();
});

test("no smaller cap keeps the model's window and the original object", () => {
  const usage = { used: 50_000, size: 200_000, setup: 9_000 };
  expect(compactingUsage({ usage, usageStats: stats() })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ autocompact: "none", autocompactCap: undefined }) })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ autocompact: "unknown" }) })).toBe(usage);
  expect(compactingUsage({ usage, usageStats: stats({ autocompactCap: undefined }) })).toBe(usage);
  expect(compactingUsage({ usage })).toBe(usage);
  expect(compactingUsage({ usageStats: stats() })).toBeUndefined();
});

test("Claude Code's explicit /context window takes precedence over compaction metadata", () => {
  const contextBreakdown = { maxTokens: 400_000 };
  expect(compactingUsage({ usage, contextBreakdown })).toEqual({ ...usage, size: 400_000 });
  expect(compactingUsage({ ...claude, contextBreakdown, usageStats: stats({ autocompactCap: 411_150 }) })).toEqual({
    ...usage,
    size: 400_000,
  });
  expect(compactingUsage({ ...claude, contextBreakdown: { maxTokens: 980_000 } })).toEqual({ ...usage, size: 980_000 });
  for (const maxTokens of [1_000_000, 2_000_000, "400000", 0, -1, NaN, Infinity]) {
    expect(compactingUsage({ ...claude, contextBreakdown: { maxTokens } })).toBe(usage);
  }
});
