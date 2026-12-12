import { describe, expect, it } from "bun:test"
import { readMachineSha256 } from "./cloud-chaos.ts"

describe("readMachineSha256", () => {
  it("keeps the guest copy for a retry after a transient exec failure", async () => {
    let calls = 0
    const hash = "a".repeat(64)
    const commands: string[] = []
    const result = await readMachineSha256(async (command) => {
      calls++
      commands.push(command)
      return calls === 1
        ? { code: 1, stdout: "", stderr: "exec temporarily unavailable" }
        : { code: 0, stdout: `${hash}  /tmp/seq.txt\n`, stderr: "" }
    }, "c=cmux; ", "/tmp/seq.txt", 100, 1)

    expect(result.hash).toBe(hash)
    expect(result.tries).toBe(2)
    expect(commands.every((command) => command.includes("sha256sum") && !command.includes("rm -f"))).toBe(true)
  })

  it("reports the last read error after the bounded budget", async () => {
    const result = await readMachineSha256(async () => ({ code: 1, stdout: "", stderr: "file disappeared" }), "", "/tmp/seq.txt", 5, 1)

    expect(result.hash).toBeNull()
    expect(result.detail).toBe("file disappeared")
    expect(result.tries).toBeGreaterThan(1)
  })
})
