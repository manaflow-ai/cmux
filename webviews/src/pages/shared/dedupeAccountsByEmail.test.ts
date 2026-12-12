import { describe, expect, test } from "bun:test";
import { accountKindOfPlan, dedupeAccountsByEmail, normalizeAccountEmail, planTierRank } from "./dedupeAccountsByEmail";

describe("dedupeAccountsByEmail", () => {
  test("normalizes valid emails and rejects non-emails", () => {
    expect(normalizeAccountEmail("  Lucas@LucasRib.com ")).toBe("lucas@lucasrib.com");
    expect(normalizeAccountEmail("")).toBeNull();
    expect(normalizeAccountEmail("   ")).toBeNull();
    expect(normalizeAccountEmail("CLI login")).toBeNull();
    expect(normalizeAccountEmail(null)).toBeNull();
  });

  test("merges CLI login and subscription routes sharing the same email and provider", () => {
    const groups = dedupeAccountsByEmail([
      {
        item: { id: "claude-login" },
        scope: "claude",
        email: "lucas@lucasrib.com",
        signedIn: true,
        enabled: true,
        builtin: true,
        plan: "max",
      },
      {
        item: { id: "claude-4" },
        scope: "claude",
        email: "LUCAS@lucasrib.com",
        signedIn: true,
        enabled: true,
        builtin: false,
        plan: "ultra",
      },
      {
        item: { id: "claude-5" },
        scope: "claude",
        email: "lucas@lucasrib.com",
        signedIn: false,
        enabled: true,
        builtin: false,
      },
    ]);

    expect(groups).toHaveLength(1);
    expect(groups[0]!.email).toBe("lucas@lucasrib.com");
    expect(groups[0]!.primary.id).toBe("claude-login");
    expect(groups[0]!.members.map((m) => m.id)).toEqual(["claude-login", "claude-4", "claude-5"]);
    expect(groups[0]!.bestPlan).toBe("ultra");
    expect(groups[0]!.anySignedIn).toBe(true);
    expect(groups[0]!.anyEnabled).toBe(true);
  });

  test("picks the working signed-in enabled member over a broken or signed-out builtin", () => {
    const groups = dedupeAccountsByEmail([
      {
        item: { id: "codex-login" },
        scope: "codex",
        email: "lucas@lucasrib.com",
        signedIn: false,
        enabled: true,
        builtin: true,
      },
      {
        item: { id: "chatgpt-plan" },
        scope: "codex",
        email: "lucas@lucasrib.com",
        signedIn: true,
        enabled: true,
        healthy: false,
      },
      {
        item: { id: "codex-2" },
        scope: "codex",
        email: "lucas@lucasrib.com",
        signedIn: true,
        enabled: true,
        healthy: true,
      },
    ]);

    expect(groups).toHaveLength(1);
    expect(groups[0]!.primary.id).toBe("codex-2");
    expect(groups[0]!.members.map((m) => m.id)).toEqual(["codex-2", "chatgpt-plan", "codex-login"]);
  });

  test("prefers active/default member when health tier ties", () => {
    const groups = dedupeAccountsByEmail([
      {
        item: { id: "claude-login" },
        scope: "claude",
        email: "lucas@lucasrib.com",
        signedIn: true,
        enabled: true,
        builtin: true,
        active: false,
      },
      {
        item: { id: "claude-4" },
        scope: "claude",
        email: "lucas@lucasrib.com",
        signedIn: true,
        enabled: true,
        builtin: false,
        active: true,
      },
    ]);

    expect(groups[0]!.primary.id).toBe("claude-4");
    expect(groups[0]!.anyActive).toBe(true);
  });

  test("never merges across different provider scopes", () => {
    const groups = dedupeAccountsByEmail([
      { item: { id: "claude-login" }, scope: "claude", email: "lucas@lucasrib.com", signedIn: true },
      { item: { id: "codex-login" }, scope: "codex", email: "lucas@lucasrib.com", signedIn: true },
    ]);

    expect(groups).toHaveLength(2);
    expect(groups.map((g) => g.primary.id)).toEqual(["claude-login", "codex-login"]);
  });

  test("never merges API keys, setup tokens, endpoints, or email-less rows", () => {
    const groups = dedupeAccountsByEmail([
      { item: { id: "claude-login" }, scope: "claude", email: "lucas@lucasrib.com", signedIn: true },
      { item: { id: "anthropic-key" }, scope: "claude", email: "lucas@lucasrib.com", mergeable: false, signedIn: true },
      { item: { id: "codex-2" }, scope: "codex", email: null, signedIn: false },
      { item: { id: "codex-3" }, scope: "codex", email: null, signedIn: false },
    ]);

    expect(groups).toHaveLength(4);
    expect(groups.map((g) => g.primary.id)).toEqual(["claude-login", "anthropic-key", "codex-2", "codex-3"]);
  });

  test("preserves visual position of first appearance while merging later duplicates", () => {
    const groups = dedupeAccountsByEmail([
      { item: { id: "a1" }, scope: "claude", email: "first@example.com", signedIn: false },
      { item: { id: "b1" }, scope: "claude", email: "second@example.com", signedIn: true },
      { item: { id: "a2" }, scope: "claude", email: "first@example.com", signedIn: true },
    ]);

    expect(groups).toHaveLength(2);
    expect(groups[0]!.primary.id).toBe("a2");
    expect(groups[0]!.members.map((m) => m.id)).toEqual(["a2", "a1"]);
    expect(groups[1]!.primary.id).toBe("b1");
  });

  test("ranks plan tiers with ultra/max_20x above max and pro/plus", () => {
    expect(planTierRank("ultra")).toBeGreaterThan(planTierRank("max"));
    expect(planTierRank("max_20x")).toBeGreaterThan(planTierRank("max_5x"));
    expect(planTierRank("max")).toBeGreaterThan(planTierRank("pro"));
    expect(planTierRank("plus")).toBeGreaterThan(planTierRank("free"));
    expect(planTierRank("free")).toBeGreaterThan(planTierRank(null));
  });
  test("keeps a personal and an org account of one email apart", () => {
    const groups = dedupeAccountsByEmail([
      { item: { id: "codex-login" }, scope: "codex", email: "a@x.com", signedIn: true, plan: "plus" },
      { item: { id: "codex-2" }, scope: "codex", email: "a@x.com", signedIn: true, plan: "team" },
      { item: { id: "codex-3" }, scope: "codex", email: "A@x.com", signedIn: false },
      { item: { id: "codex-4" }, scope: "codex", email: "a@x.com", signedIn: true, plan: "pro" },
    ]);
    expect(groups.map((g) => g.members.map((m) => m.id))).toEqual([["codex-login", "codex-4", "codex-3"], ["codex-2"]]);
    expect(groups.map((g) => g.bestPlan)).toEqual(["plus", "team"]);
  });

  test("keeps one email's accounts in two orgs of one plan apart by acpmux's accountKey", () => {
    const groups = dedupeAccountsByEmail([
      { item: { id: "a" }, scope: "claude", email: "a@x.com", signedIn: true, plan: "team", accountKey: "a@x.com/o1" },
      { item: { id: "b" }, scope: "claude", email: "A@x.com", signedIn: true, plan: "team", accountKey: "a@x.com/o2" },
      { item: { id: "c" }, scope: "claude", email: "a@x.com", signedIn: true, plan: "team", accountKey: "a@x.com/o1" },
      { item: { id: "d" }, scope: "claude", email: "a@x.com", signedIn: false },
    ]);
    expect(groups.map((g) => g.members.map((m) => m.id))).toEqual([["a", "c", "d"], ["b"]]);
  });

  test("names the account kind of a plan", () => {
    expect(accountKindOfPlan("max_20x")).toBe("personal");
    expect(accountKindOfPlan("Plus")).toBe("personal");
    expect(accountKindOfPlan("team")).toBe("team");
    expect(accountKindOfPlan("enterprise")).toBe("enterprise");
    expect(accountKindOfPlan("  ")).toBeNull();
  });
});
