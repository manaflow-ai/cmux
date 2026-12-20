import { createHash } from "node:crypto"
import { describe, expect, it } from "vitest"
import { ResumableSha256 } from "../src/home-attachment-stream.ts"
import { patternBytes } from "./setup/pattern-bytes.ts"

const PIECE = 4096
const bytes = patternBytes(3 * PIECE + 77, 256, 31, 7)
const expected = (b: Uint8Array) => createHash("sha256").update(b).digest("hex")

describe("Home attachments: SHA-256 carried between multipart pieces", () => {
  it("matches node:crypto at every padding boundary", () => {
    for (const size of [0, 1, 55, 56, 63, 64, 65, 119, 120, 1000]) {
      const sha = new ResumableSha256(null)
      sha.update(bytes.subarray(0, size))
      expect(sha.digest()).toBe(expected(bytes.subarray(0, size)))
    }
  })

  it("resumes from the state stored after each whole piece, whatever the chunk sizes", () => {
    let state: string | null = null
    for (let start = 0; start < bytes.length; start += PIECE) {
      const sha = new ResumableSha256(state)
      const piece = bytes.subarray(start, Math.min(bytes.length, start + PIECE))
      for (let i = 0; i < piece.length; i += 100) sha.update(piece.subarray(i, i + 100))
      if (start + PIECE < bytes.length) state = sha.state()
      else expect(sha.digest()).toBe(expected(bytes))
    }
    const partial = new ResumableSha256(null)
    partial.update(bytes.subarray(0, 10))
    // Only whole 64-byte blocks carry over: a piece boundary inside a block is refused.
    expect(() => partial.state()).toThrow()
  })

  it("matches node:crypto across multi-megabyte single-shot and resumed multipart streams", () => {
    const big = patternBytes(2 * 1024 * 1024 + 137, 251, 13, 5)
    const ref = expected(big)
    const single = new ResumableSha256(null)
    single.update(big)
    expect(single.digest()).toBe(ref)

    const partSize = 512 * 1024
    let state: string | null = null
    for (let start = 0; start < big.length; start += partSize) {
      const sha = new ResumableSha256(state)
      const part = big.subarray(start, Math.min(big.length, start + partSize))
      for (let offset = 0; offset < part.length; offset += 65_537) {
        sha.update(part.subarray(offset, Math.min(part.length, offset + 65_537)))
      }
      if (start + partSize < big.length) state = sha.state()
      else expect(sha.digest()).toBe(ref)
    }
  })

  it("patternBytes matches Uint8Array.prototype.map bit-for-bit", () => {
    for (const [mod, mul, offset] of [
      [191, 3, 0],
      [239, 1, 0],
      [251, 13, 0],
      [256, 31, 7],
    ] as const) {
      for (const length of [0, 1, mod - 1, mod, mod + 1, 3 * mod + 17]) {
        const fast = patternBytes(length, mod, mul, offset)
        const ref = new Uint8Array(length).map((_, i) => (i * mul + offset) % mod)
        expect(fast).toEqual(ref)
      }
    }
  })
})
