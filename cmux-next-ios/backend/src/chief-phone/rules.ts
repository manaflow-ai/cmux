// Chief phone (PROTOCOL.md "Chief phone", plans/cmux-next/chief-phone-call-DESIGN.md): the pure rules. Numbers,
// masking, verify codes, limits (design section 6) and the inbound call decision. No I/O here.

export const CHIEF_PHONE_CAPABILITY = "chief-phone-v1"

// ---- Limits (design section 6) ------------------------------------------------------------------------------

export const DAY_MS = 24 * 3600_000
export const HOUR_MS = 3600_000
/** Number provisions per user per rolling day. */
export const PROVISIONS_PER_DAY = 3
/** A verify code: 6 digits, 10 minutes, 5 tries; at most 3 codes started an hour. */
export const VERIFY_TTL_MS = 10 * 60_000
export const VERIFY_TRIES = 5
export const VERIFY_STARTS_PER_HOUR = 3
/** A caller who is not the owner hears the refusal line this many times a day, then is rejected silently. */
export const REFUSED_LINES_PER_DAY = 5
/** Voicemails waiting at most (the oldest go), and how long one is kept regardless. */
export const MAX_VOICEMAILS = 20
export const VOICEMAIL_TTL_MS = 7 * DAY_MS
/** The longest recording the carrier is asked for, seconds, and the largest body kept (120 s of 8 kHz 16-bit is 1.92 MB). */
export const VOICEMAIL_MAX_SECONDS = 120
export const VOICEMAIL_MAX_BYTES = 3 * 1024 * 1024
/** One call at a time; a call row counts as live this long at most (the Mac's own maximum is 30 minutes). */
export const LIVE_CALL_MAX_MS = 31 * 60_000
/** The Mac must join the call room within this long of the ring, else the call goes to voicemail. */
export const MAC_JOIN_TIMEOUT_MS = 5_000
/** At most this much carrier audio is held while the Mac joins (100 frames of 20 ms). */
export const ROOM_BUFFER_FRAMES = 100
/** A carrier media token and a Mac ticket live this long. */
export const MEDIA_TOKEN_TTL_MS = 60_000
export const MAC_TICKET_TTL_MS = 60_000
/** Recent calls kept per user. */
export const RECENT_CALLS = 50

// ---- What the caller hears (design section 3.2; never the owner's name or the Chief's) -----------------------

export const LINES = {
  notTaking: "This number isn't taking calls right now.",
  ownerOnly: "This number only takes calls from its owner.",
  verifyPrompt: "Enter the six digit code shown in the cmux app.",
  verified: "Your phone is verified. You can call Chief now.",
  verifyWrong: "That code didn't work. Try again.",
  verifyGiveUp: "That code didn't work. Start again in the cmux app.",
  macOffline: "Your Mac isn't available right now, so Chief can't pick up. Leave a message after the tone and Chief will get it when your Mac is back.",
  busy: "Chief is on another call. Leave a message after the tone and Chief will get it.",
  gotIt: "Got it. Goodbye."
} as const

// ---- Numbers ------------------------------------------------------------------------------------------------

/** E.164: a plus, a country code and 7 to 15 digits in all. */
export const E164 = /^\+[1-9]\d{6,14}$/
export const normalizeNumber = (raw: unknown): string | null => {
  if (typeof raw !== "string") return null
  const n = raw.replace(/[\s().-]/g, "")
  return E164.test(n) ? n : null
}
/** A number as the apps show an owner's: the country code at most and the last four digits. */
export const maskNumber = (n: string): string => `${n.slice(0, Math.min(3, n.length - 4))}••• ••${n.slice(-4)}`
/** An area code request: three digits, the first 2-9 (North America). */
export const AREA_CODE = /^[2-9]\d{2}$/

export const newCode = (): string => {
  const n = (crypto.getRandomValues(new Uint32Array(1))[0] ?? 0) % 1_000_000
  return n.toString().padStart(6, "0")
}
export const newCallId = (): string => crypto.randomUUID().replace(/-/g, "")
export const CALL_ID = /^[0-9a-f]{32}$/

/** Constant-time string compare (codes, signatures). */
export const sameString = (a: string, b: string): boolean => {
  const x = new TextEncoder().encode(a)
  const y = new TextEncoder().encode(b)
  let diff = x.length ^ y.length
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i % Math.max(x.length, 1)] ?? 0) ^ (y[i % Math.max(y.length, 1)] ?? 0)
  return diff === 0
}

// ---- Windows ------------------------------------------------------------------------------------------------

/** Timestamps still inside a rolling window ending at `now`. */
export const within = (stamps: ReadonlyArray<number>, windowMs: number, now: number): Array<number> => stamps.filter((t) => t > now - windowMs && t <= now)

// ---- The inbound call decision (design section 3.2) ------------------------------------------------------------

export type LineState = "off" | "provisioning" | "active" | "paused"

export interface InboundFacts {
  readonly state: LineState
  /** The verified owner's number, else null. */
  readonly owner: string | null
  /** The number waiting for its code, and whether that code is still good (unexpired, tries left). */
  readonly pending: { readonly number: string; readonly live: boolean } | null
  readonly from: string | null
  /** Refusal lines this caller already heard today. */
  readonly refusedToday: number
  /** A call of this user is live now. */
  readonly busy: boolean
  /** A Mac with `chief-phone-v1` has an open signaling socket. */
  readonly macOnline: boolean
}

export type InboundDecision = "not_taking" | "verify" | "refuse" | "reject" | "voicemail" | "busy" | "connect"

/** Steps 1 to 5 of design section 3.2, in order. */
export const decideInbound = (f: InboundFacts): InboundDecision => {
  if (f.state !== "active") return "not_taking"
  if (f.pending?.live && f.from === f.pending.number) return "verify"
  if (!f.owner) return "not_taking"
  if (f.from !== f.owner) return f.refusedToday >= REFUSED_LINES_PER_DAY ? "reject" : "refuse"
  if (f.busy) return "busy"
  return f.macOnline ? "connect" : "voicemail"
}

/** What the apps see of a voicemail's age, a call's length: whole seconds, never negative. */
export const seconds = (ms: number): number => Math.max(0, Math.round(ms / 1000))
