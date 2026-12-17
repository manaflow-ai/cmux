// Audio for the carrier simulator: 8 kHz mono PCM16 as Int16Array, G.711 μ-law, WAV in and out, macOS `say`.

import { execFileSync } from "node:child_process"
import { mkdtempSync, readFileSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

export const RATE = 8000
/** One 20 ms media frame. */
export const FRAME = 160

// ---- G.711 μ-law ------------------------------------------------------------------------------------------------

const BIAS = 0x84
const CLIP = 32635

export const linearToUlaw = (sample: number): number => {
  let s = Math.max(-32768, Math.min(32767, Math.round(sample)))
  const sign = s < 0 ? 0x80 : 0
  if (s < 0) s = -s
  s = Math.min(s, CLIP) + BIAS
  let exponent = 7
  for (let mask = 0x4000; (s & mask) === 0 && exponent > 0; mask >>= 1) exponent--
  const mantissa = (s >> (exponent + 3)) & 0x0f
  return ~(sign | (exponent << 4) | mantissa) & 0xff
}

export const ulawToLinear = (u: number): number => {
  const x = ~u & 0xff
  const sign = x & 0x80
  const exponent = (x >> 4) & 0x07
  const mantissa = x & 0x0f
  const magnitude = (((mantissa << 3) + BIAS) << exponent) - BIAS
  return sign ? -magnitude : magnitude
}

export const encodeUlaw = (pcm: Int16Array): Uint8Array => Uint8Array.from(pcm, linearToUlaw)
export const decodeUlaw = (bytes: Uint8Array): Int16Array => Int16Array.from(bytes, ulawToLinear)

// ---- WAV --------------------------------------------------------------------------------------------------------

/** Any PCM16 WAV as 8 kHz mono (channels averaged, linear resampling). */
export const readWav = (bytes: Uint8Array): Int16Array => {
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const tag = (at: number) => String.fromCharCode(...bytes.subarray(at, at + 4))
  if (tag(0) !== "RIFF" || tag(8) !== "WAVE") throw new Error("not a WAV file")
  let at = 12
  let channels = 1
  let rate = RATE
  let bits = 16
  let data: Uint8Array | null = null
  while (at + 8 <= bytes.byteLength) {
    const id = tag(at)
    const size = v.getUint32(at + 4, true)
    if (id === "fmt ") {
      channels = v.getUint16(at + 10, true)
      rate = v.getUint32(at + 12, true)
      bits = v.getUint16(at + 22, true)
    } else if (id === "data") data = bytes.subarray(at + 8, Math.min(bytes.byteLength, at + 8 + size))
    at += 8 + size + (size & 1)
  }
  if (!data || bits !== 16) throw new Error("only 16-bit PCM WAV is read")
  const frames = Math.floor(data.byteLength / (2 * channels))
  const dv = new DataView(data.buffer, data.byteOffset, data.byteLength)
  const mono = new Float64Array(frames)
  for (let i = 0; i < frames; i++) {
    let sum = 0
    for (let c = 0; c < channels; c++) sum += dv.getInt16((i * channels + c) * 2, true)
    mono[i] = sum / channels
  }
  if (rate === RATE) return Int16Array.from(mono, Math.round)
  const out = new Int16Array(Math.floor((frames * RATE) / rate))
  for (let i = 0; i < out.length; i++) {
    const x = (i * rate) / RATE
    const j = Math.floor(x)
    const a = mono[j] ?? 0
    const b = mono[j + 1] ?? a
    out[i] = Math.round(a + (b - a) * (x - j))
  }
  return out
}

/** A 16-bit WAV of `channels` equal-length tracks at 8 kHz. */
export const writeWav = (tracks: ReadonlyArray<Int16Array>): Uint8Array => {
  const channels = tracks.length
  const frames = Math.max(...tracks.map((t) => t.length))
  const out = new Uint8Array(44 + frames * channels * 2)
  const v = new DataView(out.buffer)
  const ascii = (at: number, s: string) => [...s].forEach((c, i) => v.setUint8(at + i, c.charCodeAt(0)))
  ascii(0, "RIFF")
  v.setUint32(4, 36 + frames * channels * 2, true)
  ascii(8, "WAVE")
  ascii(12, "fmt ")
  v.setUint32(16, 16, true)
  v.setUint16(20, 1, true)
  v.setUint16(22, channels, true)
  v.setUint32(24, RATE, true)
  v.setUint32(28, RATE * channels * 2, true)
  v.setUint16(32, channels * 2, true)
  v.setUint16(34, 16, true)
  ascii(36, "data")
  v.setUint32(40, frames * channels * 2, true)
  for (let i = 0; i < frames; i++) for (let c = 0; c < channels; c++) v.setInt16(44 + (i * channels + c) * 2, tracks[c]![i] ?? 0, true)
  return out
}

// ---- Speech -----------------------------------------------------------------------------------------------------

/** `text` spoken by macOS `say` as 8 kHz PCM16. */
export const synthesize = (text: string, voice?: string): Int16Array => {
  const dir = mkdtempSync(join(tmpdir(), "chief-phone-sim-"))
  try {
    const file = join(dir, "say.wav")
    execFileSync("/usr/bin/say", [...(voice ? ["-v", voice] : []), "-o", file, "--data-format=LEI16@8000", "--file-format=WAVE", "--", text])
    return readWav(new Uint8Array(readFileSync(file)))
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

/** The carrier's record tone: 250 ms at 1 kHz. */
export const beep = (): Int16Array => Int16Array.from({ length: RATE / 4 }, (_, i) => Math.round(8000 * Math.sin((2 * Math.PI * 1000 * i) / RATE)))

export const silence = (ms: number): Int16Array => new Int16Array(Math.round((RATE * ms) / 1000))

export const concat = (parts: ReadonlyArray<Int16Array>): Int16Array => {
  const out = new Int16Array(parts.reduce((n, p) => n + p.length, 0))
  let at = 0
  for (const p of parts) {
    out.set(p, at)
    at += p.length
  }
  return out
}

/** A growable track that audio is written into at a sample position. */
export class Track {
  private data = new Int16Array(RATE * 60)
  length = 0

  write(at: number, pcm: Int16Array) {
    const end = at + pcm.length
    if (end > this.data.length) {
      const next = new Int16Array(Math.max(end, this.data.length * 2))
      next.set(this.data)
      this.data = next
    }
    this.data.set(pcm, at)
    this.length = Math.max(this.length, end)
  }

  /** Drops what lies past `at` (a `clear` from the line). */
  truncate(at: number) {
    if (at < this.length) {
      this.data.fill(0, at, this.length)
      this.length = at
    }
  }

  samples(length = this.length): Int16Array {
    const out = new Int16Array(length)
    out.set(this.data.subarray(0, Math.min(length, this.length)))
    return out
  }
}
