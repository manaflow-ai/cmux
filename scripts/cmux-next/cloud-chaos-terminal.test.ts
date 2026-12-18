import { describe, expect, it } from "bun:test"
import { createHash } from "node:crypto"
import { assembleTerminal, judgeTerminal, readMachineSha256, type TerminalRead } from "./cloud-chaos.ts"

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

/** mulberry32: a seeded generator, so a failing seed reruns the same way. */
function seeded(seed: number): () => number {
  let a = seed >>> 0
  return () => {
    a = (a + 0x6d2b79f5) >>> 0
    let t = a
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

const sha256 = (text: string) => createHash("sha256").update(text).digest("hex")
const seqText = (n: number) => Array.from({ length: n }, (_, i) => `${i + 1}\n`).join("")

/**
 * SeqTerminal's poll against terminal.output_read as cmux-tui answers it (terminal_exit_wait.rs): the window is cut at
 * the stream's end, and a line that lands between the cut and the end_offset check makes the answer complete:false
 * with next_offset short of end_offset. The carrier drops for `drop` ticks (no read is answered), so lines pile up and
 * the reads around the drop race the writer. The next read asks from next_offset, so nothing is lost.
 */
function liveReads(seed: number, n: number): TerminalRead[] {
  const random = seeded(seed)
  const dropAt = 1 + Math.floor(random() * n)
  const drop = 1 + Math.floor(random() * 60)
  let stream = ""
  let written = 0
  let offset = 0
  const reads: TerminalRead[] = []
  const write = () => {
    if (written < n) stream += `${++written}\n`
  }
  for (let tick = 0; written < n || offset < stream.length; tick++) {
    if (random() < 0.7) write()
    if (tick >= dropAt && tick < dropAt + drop) continue
    const text = stream.slice(offset)
    const next = stream.length
    if (random() < 0.3) write() // output arrived after the window was cut
    const end = stream.length
    reads.push({ after: offset, start: offset, next, end, complete: end === next, text })
    offset = next
  }
  reads.push({ after: offset, start: offset, next: offset, end: offset, complete: true, text: "" })
  return reads
}

describe("judgeTerminal", () => {
  it("passes every live stream across a carrier drop, windows cut before output that arrived later included", () => {
    const n = 300
    let incomplete = 0
    for (let seed = 1; seed <= 500; seed++) {
      const reads = liveReads(seed, n)
      incomplete += reads.filter((r) => !r.complete).length
      const verdict = judgeTerminal({ n, reads, machineSha256: sha256(seqText(n)), sha256 })
      expect({ seed, ...verdict }).toEqual({ seed, ok: true, text: expect.stringContaining(`all ${n} lines`) })
    }
    // The synthetic drops did race the writer: the case the chaos leg met (run 49146167672, read 9 from 187).
    expect(incomplete).toBeGreaterThan(100)
  })

  it("still fails a read whose window starts past the offset asked (output past retention)", () => {
    const reads: TerminalRead[] = [
      { after: 0, start: 0, next: 4, complete: true, text: "1\n2\n" },
      { after: 4, start: 6, next: 10, complete: false, text: "4\n5\n" },
      { after: 10, start: 10, next: 10, complete: true, text: "" },
    ]
    const verdict = judgeTerminal({ n: 5, reads, machineSha256: sha256(seqText(5)), sha256 })
    expect(verdict.ok).toBe(false)
    expect(verdict.text).toContain("skipped 2 bytes")
  })

  it("still fails a reconnect gap and a last window that left output unread", () => {
    const gap = assembleTerminal([
      { after: 0, start: 0, next: 2, complete: true, text: "1\n" },
      { after: 2, start: 2, next: 4, complete: false, gap: true, text: "2\n" },
      { after: 4, start: 4, next: 4, complete: true, text: "" },
    ])
    expect(gap.problems).toEqual(["read 1 from 2 followed a reconnect gap (output before it is missing)"])
    const short = assembleTerminal([
      { after: 0, start: 0, next: 2, end: 4, complete: false, text: "1\n" },
    ])
    expect(short.problems).toEqual(["read 0 from 0 was the last and not complete: output to 4 was never read"])
  })
})
