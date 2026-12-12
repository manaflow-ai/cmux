import { readFileSync, readdirSync } from "node:fs"
import { join } from "node:path"
import { describe, expect, it } from "bun:test"
import { EVENT_WAIT_MS, TEST_OUTER_BOUND_MS } from "./support.ts"

// Detector for the class: no test in this package may fail a deploy on a short wall clock again.
describe("test waits are outer bounds", () => {
  it("the package's test script and support agree on a generous per-test bound", () => {
    const script = JSON.parse(readFileSync(join(import.meta.dir, "..", "package.json"), "utf8")).scripts.test as string
    const m = /bun test --timeout (\d+)/.exec(script)
    expect(m).not.toBeNull()
    expect(Number(m![1])).toBe(TEST_OUTER_BOUND_MS)
    expect(TEST_OUTER_BOUND_MS).toBeGreaterThanOrEqual(60_000)
    expect(EVENT_WAIT_MS).toBeGreaterThanOrEqual(30_000)
    expect(EVENT_WAIT_MS).toBeLessThan(TEST_OUTER_BOUND_MS)
  })

  it("no test file sets a per-test or per-wait clock under the outer bounds", () => {
    const short: Array<string> = []
    for (const name of readdirSync(import.meta.dir).filter((n) => n.endsWith(".test.ts") && n !== "outer-bound.test.ts")) {
      const lines = readFileSync(join(import.meta.dir, name), "utf8").split("\n")
      lines.forEach((line, i) => {
        // `}, 5000)` closing an it(), or `.next(match, 3000)`: a literal clock handed to bun or to the socket wait.
        const perTest = /^\s*\}, (\d[\d_]*)\)\s*$/.exec(line)
        const perWait = /\.next\(.*, (\d[\d_]*)\)/.exec(line)
        const ms = Number((perTest ?? perWait)?.[1]?.replaceAll("_", "") ?? Number.NaN)
        if (!Number.isNaN(ms) && ms < EVENT_WAIT_MS) short.push(`${name}:${i + 1}: ${line.trim()}`)
      })
    }
    expect(short).toEqual([])
  })
})
