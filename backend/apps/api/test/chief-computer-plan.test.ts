import { describe, expect, it } from "vitest"
import { COMPUTER_PLANS, computerPlanAllowed } from "../src/chief-brain-cc/sandbox-plan.ts"

/**
 * A Chief's own Cloud computer is for every paid Cloud grant, classic or cmux NEXT, by the platform's grant rank
 * (cloud-vm-plan.ts grantRank). No plan, free, the NEXT entry plans and an unknown answer get none
 * (chief-brain-cc/sandbox-plan.ts COMPUTER_PLANS).
 */
describe("which plans get a Chief's computer", () => {
  it("allows Plus, Pro, Max, Founders and Team", () => {
    for (const plan of ["go", "pro", "max", "founders", "team"]) expect(computerPlanAllowed(plan), plan).toBe(true)
  })

  // A cmux NEXT subscriber's grant reads `next_plus`, `next_pro` or `next_max` (cloud-vm-plan.ts RANK); a Pro
  // subscriber on NEXT was refused the computer it pays for (cmux issue 66018).
  it("allows the cmux NEXT paid plans, as their classic peers", () => {
    for (const plan of ["next_plus", "next_pro", "next_max", "NEXT_PRO"]) expect(computerPlanAllowed(plan), plan).toBe(true)
  })

  it("refuses no plan, free, the NEXT entry plans, an unknown plan and an unanswered read", () => {
    for (const plan of ["none", "free", "next_intro", "next_taste", "enterprise", ""]) expect(computerPlanAllowed(plan), plan).toBe(false)
    expect(computerPlanAllowed(null)).toBe(false)
  })

  it("keeps the stub plan of development, staging and test", () => {
    expect(COMPUTER_PLANS.has("stub_default")).toBe(true)
    expect(computerPlanAllowed("stub_default")).toBe(true)
  })

  it("lists every plan it allows, for the Mac's copy (HomeChiefComputer.computerPlans)", () => {
    expect([...COMPUTER_PLANS].sort()).toEqual(["founders", "go", "max", "next_max", "next_plus", "next_pro", "pro", "stub_default", "team"])
  })
})

describe("what a Chief is told about its computer", () => {
  it("tells an owner with a computer plan how to use it", async () => {
    const { ccAddendum } = await import("../src/chief-brain-cc/turn.ts")
    const on = ccAddendum(25, true)
    expect(on).toContain("chief-vm computer setup ID")
    expect(on).not.toContain("cmux.com/pricing")
  })

  it("keeps the computer off without a plan, with the pricing link only for a task that needs a screen", async () => {
    const { ccAddendum } = await import("../src/chief-brain-cc/turn.ts")
    const off = ccAddendum(25, false)
    expect(off).not.toContain("chief-vm computer setup")
    expect(off).toContain("Do not offer it")
    expect(off).toContain("https://cmux.com/pricing")
    // The rest of the route (sandboxes, timers, network) is the same: Chief works without a plan.
    expect(off).toContain("Sandboxes: `chief-vm list")
    expect(off).toContain("Timers: `chief-wake")
  })
})
