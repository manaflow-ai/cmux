// Leo, 2026-11-29: "what's our time until useful work can exist without your computer being up?" The journey's two
// answers (sign-in to the VM's first tool call; the Mac back to the client showing the VM's progress) and their p50/p95.
import { describe, expect, it } from "bun:test"
import { firstToolCallAt, firstToolCallCommand, lastSeq, signInToFirstToolCall } from "./cloud-chaos.ts"
import { parseUsefulWorkLog, summaryMarkdown, usefulWorkLines, usefulWorkSamples, type Step } from "./cloud-journey.ts"

const step = (name: string, ms: number, status: Step["status"] = "pass"): Step => ({ step: name, status, ms, detail: "" })

describe("first tool call on the VM", () => {
  it("maps the journal's time onto this host's clock by the guest clock read", () => {
    // Guest clock 5 s ahead: guest_now 105_000 at host midpoint 100_000; the tool ran at guest 103_000 = host 98_000.
    const got = firstToolCallAt("@@first_tool 103000\n@@guest_now 105000\n@@exit 0\n", 99_000, 101_000)
    expect(got).toEqual({ at: 98_000, skew_ms: 1_000, why: "" })
  })
  it("names why with no tool call, no clock, or no journal", () => {
    expect(firstToolCallAt("@@first_tool -\n@@guest_now 1\n@@exit 0\n", 0, 0).why).toMatch(/no tool call/)
    expect(firstToolCallAt("@@first_tool 5\n@@exit 0\n", 0, 0).why).toMatch(/guest clock/)
    expect(firstToolCallAt("boom\n@@exit 2\n", 0, 0).why).toMatch(/could not be read/)
  })
  it("reads the session's journal from the start and picks the first tool_call", () => {
    const cmd = firstToolCallCommand("s-1")
    expect(cmd).toContain(`acp tail 's-1' --since 0`)
    expect(cmd).toContain("tool_call")
    expect(cmd).toContain("date +%s%3N")
  })
  it("times sign-in to the first tool call", async () => {
    const exec = async () => ({ code: 0, stdout: `@@first_tool ${Date.now() + 2_000}\n@@guest_now ${Date.now()}\n@@exit 0\n`, stderr: "" })
    const got = await signInToFirstToolCall(exec, "", "s-1", Date.now() - 10_000)
    expect(got.ms).toBeGreaterThan(11_000)
    expect(got.ms).toBeLessThan(13_000)
  })
})

describe("journal head", () => {
  it("is the highest seq, the floor with none", () => {
    expect(lastSeq('{"seq":4,"kind":"x"}\n{"seq":9,"kind":"y"}\n@@exit 0\n', 3)).toBe(9)
    expect(lastSeq("@@exit 0\n", 3)).toBe(3)
  })
})

describe("useful-work summary", () => {
  const steps = [
    step("reply", 900),
    step("useful work: sign-in to first tool call (VM)", 40_000),
    step("useful work: mac comes back 1/3", 1_200),
    step("useful work: mac comes back 2/3", 800),
    step("useful work: mac comes back 3/3", 0, "fail"),
  ]
  it("takes only passed steps as samples", () => {
    expect(usefulWorkSamples(steps).map((s) => s.ms)).toEqual([40_000, 1_200, 800])
  })
  it("gives n, p50, p95 with earlier runs folded in and names the samples that did not pass", () => {
    const past = parseUsefulWorkLog(`{"metric":"Mac back to the client showing the VM's progress","ms":3000}\nnot json\n{"metric":"x"}\n`)
    expect(past).toHaveLength(1)
    const lines = usefulWorkLines(steps, past)
    expect(lines).toContain("## Time until useful work without your computer")
    expect(lines.find((l) => l.startsWith("| sign-in"))).toBe("| sign-in to first tool call on the VM | 1 | 40000 | 40000 | 40000 |")
    expect(lines.find((l) => l.startsWith("| Mac back"))).toBe("| Mac back to the client showing the VM's progress | 3 | 1200 | 3000 | 1200, 800 (1 not passed) |")
  })
  it("is left out of a run that measured neither, and in summary.md when one ran", () => {
    expect(usefulWorkLines([step("reply", 1)])).toEqual([])
    const md = summaryMarkdown({ name: "staging", api: "https://x", stack: "staging" } as any, steps)
    expect(md).toContain("| metric | n | p50 ms | p95 ms | this run ms |")
  })
})
