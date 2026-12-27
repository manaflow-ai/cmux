import { DatabaseSync } from "node:sqlite"
import { describe, expect, it } from "vitest"
import { OwnerEngine } from "../src/engine.ts"
import type { Domain, OwnerFrame } from "../src/types.ts"
import { sqliteStore } from "./harness.ts"

type P = { size: number }
let decided = 0
const machines: Domain<{ made: ReadonlyArray<number> }, P> = {
  initial: () => ({ made: [] }),
  reduce: (s, _op, p) => {
    decided += 1
    if (p.size > 4) return { ok: false, code: "plan.required", message: "too large" }
    return { ok: true, state: { made: [...s.made, p.size] }, value: { size: p.size } }
  }
}

const owner = () => {
  decided = 0
  const engine = new OwnerEngine(sqliteStore(new DatabaseSync(":memory:")), machines, { stream: "team" })
  const ask = (size: number, key = "k") => {
    const out: Array<OwnerFrame> = []
    engine.submit({ identity: "a" }, { t: "op", op: "create", params: { size }, idempotency_key: key }, (_to, f) => out.push(f))
    return out.find((f) => f.t === "result" || f.t === "reject")
  }
  return { engine, ask }
}

describe("a key whose request was refused", () => {
  it("is decided again for other arguments, and then holds that answer", () => {
    const { engine, ask } = owner()
    expect(ask(8)).toMatchObject({ t: "reject", code: "plan.required", replayed: false })
    expect(ask(2)).toMatchObject({ t: "result", value: { size: 2 }, replayed: false })
    expect(ask(2)).toMatchObject({ t: "result", replayed: true })
    expect(engine.currentState.made).toEqual([2])
    // A request that succeeded keeps its key: another one under it is a conflict and makes nothing.
    expect(ask(3)).toMatchObject({ t: "reject", code: "idempotency.conflict" })
    expect(engine.currentState.made).toEqual([2])
  })

  it("answers the same arguments from the ledger, without deciding again", () => {
    const { ask } = owner()
    ask(8)
    expect(ask(8)).toMatchObject({ t: "reject", code: "plan.required", replayed: true })
    expect(decided).toBe(1)
  })

  it("holds the newest refusal", () => {
    const { ask } = owner()
    ask(8)
    expect(ask(9)).toMatchObject({ t: "reject", code: "plan.required", replayed: false })
    expect(ask(9)).toMatchObject({ t: "reject", code: "plan.required", replayed: true })
    expect(decided).toBe(2)
  })
})
