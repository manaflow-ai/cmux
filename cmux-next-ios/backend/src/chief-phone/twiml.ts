// Chief phone TwiML (PROTOCOL.md "Chief phone"): every webhook answer is one of these documents. Every text and
// attribute is XML-escaped; nothing a caller sent is ever put in one.

import { LINES, VOICEMAIL_MAX_SECONDS } from "./rules.ts"

export const xml = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&apos;")

const doc = (body: string) => `<?xml version="1.0" encoding="UTF-8"?><Response>${body}</Response>`
const say = (text: string) => `<Say>${xml(text)}</Say>`

/** A fixed line, then the call ends. */
export const sayHangup = (text: string) => doc(`${say(text)}<Hangup/>`)

export const hangup = () => doc(`<Hangup/>`)

/** Refused without a word (a caller past the daily refusal lines). */
export const reject = () => doc(`<Reject/>`)

/** The owner-verify prompt: six digits, posted to `action`. */
export const gatherCode = (action: string, prompt: string = LINES.verifyPrompt) =>
  doc(`<Gather numDigits="6" timeout="10" action="${xml(action)}" method="POST">${say(prompt)}</Gather>${say(LINES.verifyGiveUp)}<Hangup/>`)

/** The voicemail line, the tone and a recording posted to `action`. */
export const record = (action: string, line: string = LINES.macOffline) =>
  doc(`${say(line)}<Record maxLength="${VOICEMAIL_MAX_SECONDS}" playBeep="true" action="${xml(action)}" method="POST"/><Hangup/>`)

/** The live call: the carrier streams both ways to `streamUrl`, then requests `action` when the stream ends. */
export const connectStream = (action: string, streamUrl: string) => doc(`<Connect action="${xml(action)}" method="POST"><Stream url="${xml(streamUrl)}"/></Connect>`)

export const TWIML_HEADERS = { "content-type": "text/xml; charset=utf-8", "cache-control": "no-store" } as const
export const twimlResponse = (body: string) => new Response(body, { status: 200, headers: TWIML_HEADERS })
