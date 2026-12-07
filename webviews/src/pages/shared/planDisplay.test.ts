import { expect, test } from "bun:test";
import { isPlanTier, normalizePlanId, resolvePlanDisplay } from "./planDisplay";

test("normalizePlanId strips cmux_ prefix on NEXT ids and defaults absent values to free", () => {
  expect(normalizePlanId("cmux_next_plus")).toBe("next_plus");
  expect(normalizePlanId("  CMUX_NEXT_PRO  ")).toBe("next_pro");
  expect(normalizePlanId("cmux_next_max")).toBe("next_max");
  expect(normalizePlanId("cmux_next_team")).toBe("next_team");
  expect(normalizePlanId("next_pro")).toBe("next_pro");
  expect(normalizePlanId("pro")).toBe("pro");
  expect(normalizePlanId("")).toBe("free");
  expect(normalizePlanId("   ")).toBe("free");
  expect(normalizePlanId(null)).toBe("free");
  expect(normalizePlanId(undefined)).toBe("free");
});

test("resolvePlanDisplay maps absent, free, none, and entry passes to Free", () => {
  for (const raw of [
    null,
    undefined,
    "",
    " ",
    "free",
    "none",
    "next_free",
    "cmux_next_free",
    "next_intro",
    "next_taste",
  ]) {
    expect(resolvePlanDisplay(raw)).toEqual({
      id: "free",
      tier: "free",
      badge: "Free",
      name: "Free",
      isPaid: false,
    });
  }
});

test("resolvePlanDisplay maps cmux NEXT and classic paid plans to compact badges and product names", () => {
  expect(resolvePlanDisplay("cmux_next_plus")).toEqual({
    id: "next_plus",
    tier: "plus",
    badge: "Plus",
    name: "cmux NEXT Plus",
    isPaid: true,
  });
  expect(resolvePlanDisplay("next_pro")).toEqual({
    id: "next_pro",
    tier: "pro",
    badge: "Pro",
    name: "cmux NEXT Pro",
    isPaid: true,
  });
  expect(resolvePlanDisplay("cmux_next_max")).toEqual({
    id: "next_max",
    tier: "max",
    badge: "Max",
    name: "cmux NEXT Max",
    isPaid: true,
  });
  expect(resolvePlanDisplay("next_team")).toEqual({
    id: "next_team",
    tier: "team",
    badge: "Team",
    name: "cmux NEXT Team",
    isPaid: true,
  });
  expect(resolvePlanDisplay("go")).toEqual({
    id: "go",
    tier: "plus",
    badge: "Plus",
    name: "cmux Plus",
    isPaid: true,
  });
  expect(resolvePlanDisplay("pro")).toEqual({
    id: "pro",
    tier: "pro",
    badge: "Pro",
    name: "cmux Pro",
    isPaid: true,
  });
  expect(resolvePlanDisplay("max")).toEqual({
    id: "max",
    tier: "max",
    badge: "Max",
    name: "cmux Max",
    isPaid: true,
  });
  expect(resolvePlanDisplay("team")).toEqual({
    id: "team",
    tier: "team",
    badge: "Team",
    name: "cmux Team",
    isPaid: true,
  });
  expect(resolvePlanDisplay("founders")).toEqual({
    id: "founders",
    tier: "pro",
    badge: "Pro",
    name: "cmux Founders",
    isPaid: true,
  });
});

test("isPlanTier accepts only canonical tiers", () => {
  for (const tier of ["free", "plus", "pro", "max", "team"]) expect(isPlanTier(tier)).toBe(true);
  for (const bad of [null, undefined, "", "enterprise", "PRO"]) expect(isPlanTier(bad)).toBe(false);
});
