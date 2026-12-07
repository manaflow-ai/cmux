import { describe, expect, it } from "vitest"
import { pickMachine, wedged } from "../src/auto-sessions/machine-pick.ts"

const OWNER = "user_owner"
const vm = (id: string, extra: Record<string, unknown> = {}) => ({ id, creator: OWNER, status: "running", classic: false, created_at: 1, last_active_at: 1, ...extra })
const STUCK = { code: "cloud.machine.pause_unconfirmed", message: "the pause was not confirmed by its deadline (the VM reads pausing)" }

describe("auto sessions: the store's pick skips a machine that cannot answer (RFD 0080: Auto placement)", () => {
  it("a live machine whose last change failed is wedged; a paused one with an error, or a clean one, is not", () => {
    expect(wedged("running", STUCK)).toBe(true)
    expect(wedged("pausing", STUCK)).toBe(true)
    expect(wedged("starting", { code: "cloud.machine.start_unconfirmed" })).toBe(true)
    expect(wedged("paused", STUCK)).toBe(false)
    expect(wedged("stopped", STUCK)).toBe(false)
    expect(wedged("running", null)).toBe(false)
    expect(wedged("running", undefined)).toBe(false)
    expect(wedged("running", { message: "no code" })).toBe(false)
  })

  it("a running machine stuck on a pause that was not confirmed loses to an older healthy one, though it was used last", () => {
    const stuck = vm("vm_aaaaaaaaaaaaaaaaaaaa", { error: STUCK, last_active_at: 900 })
    const healthy = vm("vm_bbbbbbbbbbbbbbbbbbbb", { last_active_at: 10 })
    expect(pickMachine([stuck, healthy], OWNER)).toBe("vm_bbbbbbbbbbbbbbbbbbbb")
  })

  it("a stuck machine alone is not picked: the chat waits for a machine and the alarm looks again", () => {
    expect(pickMachine([vm("vm_aaaaaaaaaaaaaaaaaaaa", { error: STUCK })], OWNER)).toBeNull()
  })

  it("a paused machine with an old error is still picked: its start retries", () => {
    expect(pickMachine([vm("vm_aaaaaaaaaaaaaaaaaaaa", { status: "paused", error: STUCK })], OWNER)).toBe("vm_aaaaaaaaaaaaaaaaaaaa")
  })
})
