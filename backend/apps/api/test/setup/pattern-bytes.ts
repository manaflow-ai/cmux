/**
 * Builds a `Uint8Array(length)` filled with `(i * mul + offset) % mod` — bit-for-bit identical
 * to `new Uint8Array(length).map((_, i) => (i * mul + offset) % mod)` without 32M JS callback
 * invocations or a second full-size intermediate allocation.
 */
export const patternBytes = (length: number, mod: number, mul = 1, offset = 0): Uint8Array => {
  const out = new Uint8Array(length)
  if (length <= 0) return out
  const period = Math.min(length, mod)
  for (let i = 0; i < period; i++) out[i] = (i * mul + offset) % mod
  let filled = period
  while (filled < length) {
    const step = Math.min(filled, length - filled)
    out.set(out.subarray(0, step), filled)
    filled += step
  }
  return out
}
