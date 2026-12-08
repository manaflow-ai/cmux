import { Schema } from "effect"
import { describe, expect, it } from "vitest"
import { CloudMachine } from "../src/cloud-machine-ops.ts"

const decode = Schema.decodeUnknownSync(CloudMachine as unknown as Schema.Codec<unknown, unknown>)
const base = {
  id: `vm_${"a".repeat(20)}`,
  team: `team_${"b".repeat(20)}`,
  creator: `user_${"c".repeat(20)}`,
  name: "m",
  size: { cpu: 2, memory_mb: 4096, disk_mb: 16384 },
  status: "running",
  image: { id: "img", daemon_version: null },
  host: null,
  classic: false,
  created_at: 1790000000000,
  last_active_at: null,
  idle_policy: { idle_seconds: 1800 },
  error: null,
  running_since: 1790000300000,
  revision: "1"
}

describe("CloudMachine.running_seconds_period", () => {
  it.each([0, 3600, null])("keeps %s (seconds run this usage period; null = unknown)", (value) => {
    const machine = { ...base, running_seconds_period: value }
    expect(decode(machine, { onExcessProperty: "error" })).toEqual(machine)
  })

  it("stays optional: an older server that sends none decodes, and nothing reads absent as 0", () => {
    const decoded = decode(base, { onExcessProperty: "error" }) as Record<string, unknown>
    expect("running_seconds_period" in decoded).toBe(false)
  })

  it.each([-1, 1.5, "60"])("refuses %s", (value) => {
    expect(() => decode({ ...base, running_seconds_period: value })).toThrow()
  })
})
