import { describe, expect, test } from "bun:test";
import {
  CLOUD_LIMIT_CODES,
  cloudLimit,
  cloudLimitPayActions,
  cloudLimitFraction,
  cloudLimitWords,
  cloudPlanAbove,
} from "./cloudLimit";

const t = (key: string, values: Record<string, string | number> = {}) =>
  `${key}${Object.keys(values).length ? ` ${JSON.stringify(values)}` : ""}`;

describe("a Cloud limit's card", () => {
  test("a code that is no limit has no card", () => {
    expect(cloudLimit("cloud_start_failed", {})).toBeUndefined();
    expect(cloudLimit("cloud_setup_required", { limit: { kind: "nonsense" } })).toBeUndefined();
  });

  test("every limit code reads as a limit, with no numbers it was not given", () => {
    for (const code of CLOUD_LIMIT_CODES) {
      const limit = cloudLimit(code);
      expect(limit, code).toBeDefined();
      expect(limit?.used, code).toBeUndefined();
      expect(limit?.limit, code).toBeUndefined();
      expect(limit?.credits, code).toBeUndefined();
    }
  });

  test("machines at once: upgrade to the next plan, Retry, This Mac; never credits", () => {
    const limit = cloudLimit("cloud_machine_limit", {}, "next_plus")!;
    expect(limit).toMatchObject({ kind: "machines", plan: "next_plus", upgradeTo: "next_pro", unit: "machines" });
    expect(cloudLimitPayActions(limit)).toEqual(["upgrade"]);
  });

  test("the largest plan is offered no upgrade", () => {
    const limit = cloudLimit("cloud_machine_limit", {}, "next_max")!;
    expect(limit.upgradeTo).toBeUndefined();
    expect(cloudLimitPayActions(limit)).toEqual([]);
    expect(cloudPlanAbove("next_max")).toBeUndefined();
    expect(cloudPlanAbove("pro")).toBeUndefined();
  });

  test("machine minutes with credits the server says can be bought: Upgrade leads, then Buy credits", () => {
    const limit = cloudLimit("cloud_hours_exhausted", {
      limit: {
        kind: "machine_minutes",
        plan: "next_pro",
        used: 225000,
        limit: 225000,
        resets_at: 1798761600000,
        upgrade_to: "next_max",
        credits: { kind: "machine_minutes", balance: 0, can_buy: true },
      },
    })!;
    expect(limit).toMatchObject({ kind: "machine_minutes", unit: "minutes", upgradeTo: "next_max" });
    expect(cloudLimitPayActions(limit)).toEqual(["upgrade", "buy-credits"]);
    expect(cloudLimitFraction(limit)).toBe(1);
    const words = cloudLimitWords(limit, t as never, "en-US");
    expect(words.headline).toBe("cloudLimit.machineMinutes");
    expect(words.used).toContain("225,000");
    expect(words.resets).toContain("cloudLimit.resets");
  });

  test("a pack's own checkout only on the server's own true; without it the credits button opens billing", () => {
    for (const can_buy of [undefined, false, "true", 1]) {
      const limit = cloudLimit("cloud_inference_limit", {
        limit: { kind: "inference_zdr", credits: { kind: "inference", can_buy } },
      })!;
      // The button is there wherever the backend keeps credits; only `true` makes it a checkout.
      expect(cloudLimitPayActions(limit), String(can_buy)).toContain("buy-credits");
      expect(limit.credits?.canBuy, String(can_buy)).toBe(false);
    }
    const odd = cloudLimit("cloud_inference_limit", {
      limit: { kind: "inference_zdr", credits: { kind: "gold", can_buy: true } },
    })!;
    expect(odd.credits).toBeUndefined();
  });

  test("the plan's model allowance as the control plane says it today: own login always, upgrade by plan", () => {
    const limit = cloudLimit(
      "cloud_inference_limit",
      { tier: "zdr", included_usd: 4.55, resets_at: 1798761600000 },
      "next_plus",
    )!;
    expect(limit).toMatchObject({ kind: "inference_zdr", limit: 4.55, resetsAt: 1798761600000, upgradeTo: "next_pro" });
    expect(cloudLimitPayActions(limit)).toEqual(["upgrade"]);
    expect(cloudLimitFraction(limit)).toBeUndefined();
  });

  test("the data-sharing tier's quota is its own kind", () => {
    const limit = cloudLimit("cloud_inference_limit", {
      tier: "retained",
      window_hours: 5,
      limit_usd: 1.5,
      resets_at: 5,
    })!;
    expect(limit.kind).toBe("inference_retained");
    expect(limit.limit).toBe(1.5);
    expect(cloudLimitWords(limit, t as never).headline).toBe("cloudLimit.inferenceRetained");
    expect(cloudLimitPayActions(limit)).toEqual([]);
  });

  test("a spend cap is raised where billing is managed; no plan lifts it", () => {
    const limit = cloudLimit("cloud_spend_cap", { cap_usd: 10, spent_usd: 10.02 }, "next_plus")!;
    expect(limit).toMatchObject({ kind: "spend_cap", used: 10.02, limit: 10, unit: "usd" });
    expect(limit.upgradeTo).toBeUndefined();
    expect(cloudLimitPayActions(limit)).toEqual(["manage-billing"]);
    expect(cloudLimitFraction(limit)).toBe(1);
    expect(cloudLimitWords(limit, t as never, "en-US").used).toContain("$10.02");
  });

  test("nothing is unlimited or negative: odd amounts are not said, and a zero limit draws no bar", () => {
    const limit = cloudLimit("cloud_inference_limit", {
      limit: { kind: "inference_zdr", used: -1, limit: Number.POSITIVE_INFINITY, resets_at: "soon" },
    })!;
    expect(limit.used).toBeUndefined();
    expect(limit.limit).toBeUndefined();
    expect(limit.resetsAt).toBeUndefined();
    expect(
      cloudLimit("cloud_inference_limit", { limit: { kind: "inference_zdr", used: 0, limit: 0 } })!.limit,
    ).toBeUndefined();
  });

  test("an upgrade is never to the plan the person already has", () => {
    const limit = cloudLimit("cloud_machine_limit", {
      limit: { kind: "machines", plan: "next_pro", upgrade_to: "next_pro" },
    })!;
    expect(limit.upgradeTo).toBeUndefined();
  });
});

test("the card says everything the refusal's limit names: the window, whose it is and the credits left", () => {
  const limit = cloudLimit("cloud_inference_limit", {
    limit: {
      kind: "inference_zdr",
      scope: "team",
      plan: "next_pro",
      unit: "usd",
      used: 4,
      limit: 8,
      window_hours: 5,
      resets_at: Date.UTC(2027, 0, 1),
      upgrade_to: "next_max",
      credits: { kind: "inference", balance: 1200, can_buy: true },
      switch_to: "retained",
      retained_multiplier: 5,
    },
  })!;
  expect(limit).toMatchObject({
    kind: "inference_zdr",
    scope: "team",
    plan: "next_pro",
    unit: "usd",
    used: 4,
    limit: 8,
    windowHours: 5,
    upgradeTo: "next_max",
    credits: { kind: "inference", balance: 1200, canBuy: true },
  });
  // Legacy switch_to: "retained" and retained_multiplier fields are never surfaced on ZDR limit cards.
  expect(limit.switchTo).toBeUndefined();
  expect("retainedMultiplier" in limit).toBe(false);
  const words = cloudLimitWords(limit, undefined, "en");
  expect(words.window).toBe("5-hour limit.");
  expect(words.used).toContain("50%");
  expect(words.resets).toBeDefined();
  expect(words.scope).toBe("Shared by your team.");
  expect(words.credits).toBe("1,200 credits left.");
  expect(cloudLimitPayActions(limit)).toEqual(["upgrade", "buy-credits"]);
  // The headline says which stretch of time is used in plain words: a window of hours is "for now".
  expect(words.headline).toBe("You've used up your included model usage for now.");
  expect(cloudLimitWords({ ...limit, windowHours: 168 }, undefined, "en").headline).toBe(
    "You've used up your included model usage for this week.",
  );
  expect(cloudLimitWords({ kind: "inference_zdr" }, undefined, "en").headline).toBe(
    "You've used up your included model usage for this month.",
  );
  // One sentence says the ways to pay past it; none when there is neither.
  expect(words.hint).toBe("Upgrade your plan or buy usage credits to keep going.");
  expect(cloudLimitWords({ kind: "inference_zdr", upgradeTo: "next_pro" }, undefined, "en").hint).toBe(
    "Upgrade your plan to keep going.",
  );
  expect(
    cloudLimitWords({ kind: "machine_minutes", credits: { balance: 0, canBuy: true } }, undefined, "en").hint,
  ).toBe("Buy usage credits to keep going.");
  expect(cloudLimitWords({ kind: "inference_zdr" }, undefined, "en").hint).toBeUndefined();
  // No credits left is not said: the button beside it says to buy some.
  expect(
    cloudLimitWords({ kind: "inference_zdr", credits: { balance: 0, canBuy: true } }, undefined, "en").credits,
  ).toBeUndefined();
  // The week is said as the week; the month (no window) and the person's own quota say nothing more.
  expect(cloudLimitWords({ ...limit, windowHours: 168 }, undefined, "en").window).toBe("Weekly limit.");
  const plain = cloudLimitWords({ kind: "inference_zdr", scope: "person" }, undefined, "en");
  expect([plain.window, plain.scope, plain.credits]).toEqual([undefined, undefined, undefined]);
  expect(cloudLimitWords({ kind: "machine_minutes", scope: "team_wallet" }, undefined, "en").scope).toBe(
    "From your team's credits.",
  );
});

test("credits are one balance, with or without a kind; the team plan is its own way on", () => {
  const one = cloudLimit("cloud_hours_exhausted", {
    limit: { kind: "machine_minutes", unit: "minutes", plan: "next_plus", credits: { balance: 300, can_buy: true } },
  })!;
  expect(one.credits).toEqual({ balance: 300, canBuy: true });
  expect(cloudLimitPayActions(one)).toContain("buy-credits");
  const unsold = cloudLimit("cloud_inference_limit", {
    limit: { kind: "inference_zdr", plan: "next_plus", credits: { balance: 0, can_buy: false } },
  })!;
  // Sold nowhere here: the button stays and opens the billing page.
  expect(cloudLimitPayActions(unsold)).toContain("buy-credits");
  // Max's limit with the team plan as the way on: Move to cmux NEXT Team; on the team plan already: Add a seat.
  const move = cloudLimit("cloud_machine_limit", {
    limit: { kind: "machines", plan: "next_max", upgrade_to: "next_team" },
  })!;
  expect([move.teamPlan, move.upgradeTo]).toEqual(["move", undefined]);
  expect(cloudLimitPayActions(move)).toEqual(["team-plan"]);
  const seat = cloudLimit("cloud_inference_limit", {
    limit: { kind: "inference_zdr", plan: "next_team", upgrade_to: "next_team" },
  })!;
  expect(seat.teamPlan).toBe("seat");
  expect(
    cloudLimit("cloud_machine_limit", { limit: { kind: "machines", plan: "next_plus" } })!.teamPlan,
  ).toBeUndefined();
});
