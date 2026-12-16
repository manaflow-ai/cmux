// The carrier's media stream, as the simulator plays it: `<Connect><Stream>` opens this WebSocket, sends `connected`
// and `start`, then the caller's audio as 20 ms μ-law `media` frames in real time (silence between utterances),
// plays back the line's `media`, honors `clear` and `mark`, and sends `stop` when the caller hangs up.

import { decodeUlaw, encodeUlaw, FRAME, RATE, silence, type Track } from "./audio.ts"

export interface Call {
  readonly callSid: string
  readonly accountSid: string
  readonly caller: Track
  readonly line: Track
  /** Where the call is now, in samples (the WAV's clock). */
  pos: number
  /** The caller's utterances still to say, in order. */
  readonly utterances: Array<{ label: string; pcm: Int16Array }>
  readonly gapMs: number
  /** How long the caller waits for a reply before saying the next line anyway. */
  readonly replyWaitMs: number
  /** Line audio quiet this long after a reply counts as the reply's end. */
  readonly quietMs: number
  /** The longest stream. */
  readonly maxMs: number
  readonly latencies: Array<{ utterance: string; endedAtMs: number; firstReplyAtMs: number | null; latencyMs: number | null }>
  event(kind: string, data?: Record<string, unknown>): void
}

const ms = (samples: number) => Math.round((samples * 1000) / RATE)
const wait = (until: number) => new Promise<void>((r) => setTimeout(r, Math.max(0, until - performance.now())))

const b64 = (bytes: Uint8Array) => Buffer.from(bytes).toString("base64")
const unb64 = (s: string) => new Uint8Array(Buffer.from(s, "base64"))

/** Runs the stream; answers who ended it. */
export const runStream = async (url: string, call: Call): Promise<"caller" | "line" | "refused"> => {
  const ws = new WebSocket(url)
  const opened = await new Promise<boolean>((resolve) => {
    const timer = setTimeout(() => resolve(false), 5000)
    ws.addEventListener("open", () => (clearTimeout(timer), resolve(true)))
    ws.addEventListener("error", () => (clearTimeout(timer), resolve(false)))
    ws.addEventListener("close", () => (clearTimeout(timer), resolve(false)))
  })
  if (!opened) {
    call.event("stream_refused", { url: url.replace(/\/media\/.*/, "/media/<token>") })
    return "refused"
  }
  const streamSid = `MZ${crypto.randomUUID().replace(/-/g, "")}`
  const startPos = call.pos
  const t0 = performance.now()
  const nowPos = () => startPos + Math.round(((performance.now() - t0) * RATE) / 1000)
  let playAt = startPos
  let lineClosed = false
  const marks: Array<{ name: string; at: number }> = []
  let utteranceEnd: number | null = null
  let lastReply: number | null = null
  let seq = 1
  const send = (f: Record<string, unknown>) => ws.readyState === WebSocket.OPEN && ws.send(JSON.stringify({ ...f, sequenceNumber: String(seq++) }))
  const sendMark = (name: string) => send({ event: "mark", streamSid, mark: { name } })

  ws.addEventListener("message", (e) => {
    let f: { event?: string; media?: { payload?: string }; mark?: { name?: string } }
    try {
      f = JSON.parse(String(e.data))
    } catch {
      return
    }
    const now = nowPos()
    call.pos = now
    if (f.event === "media" && typeof f.media?.payload === "string") {
      const pcm = decodeUlaw(unb64(f.media.payload))
      playAt = Math.max(playAt, now)
      call.line.write(playAt, pcm)
      playAt += pcm.length
      lastReply = playAt
      const open = call.latencies.at(-1)
      if (open && open.firstReplyAtMs === null && utteranceEnd !== null) {
        open.firstReplyAtMs = ms(now)
        open.latencyMs = ms(now - utteranceEnd)
        call.event("first_reply_audio", { utterance: open.utterance, latencyMs: open.latencyMs })
      }
    } else if (f.event === "mark" && f.mark?.name) {
      marks.push({ name: f.mark.name, at: playAt })
    } else if (f.event === "clear") {
      call.event("clear", { droppedMs: ms(Math.max(0, playAt - now)) })
      call.line.truncate(now)
      playAt = now
      lastReply = now
      // A cleared mark is reported at once, as the carrier does.
      for (const m of marks.splice(0)) sendMark(m.name)
    } else if (f.event) call.event(`line_${f.event}`)
  })
  ws.addEventListener("close", () => {
    lineClosed = true
  })

  send({ event: "connected", protocol: "Call", version: "1.0.0" })
  send({
    event: "start",
    streamSid,
    start: { streamSid, accountSid: call.accountSid, callSid: call.callSid, tracks: ["inbound"], customParameters: {}, mediaFormat: { encoding: "audio/x-mulaw", sampleRate: RATE, channels: 1 } }
  })
  call.event("stream_started", { streamSid })

  let current: { label: string; pcm: Int16Array; at: number } | null = null
  let waitingSince = startPos
  let chunk = 1
  for (let frame = 0; ; frame++) {
    await wait(t0 + frame * 20)
    const now = startPos + frame * FRAME
    call.pos = now
    if (lineClosed) {
      call.event("line_hung_up")
      call.pos = nowPos()
      return "line"
    }
    if (ms(now - startPos) > call.maxMs) {
      call.event("max_length")
      break
    }
    // Marks whose audio has played.
    for (let i = marks.length - 1; i >= 0; i--) if (marks[i]!.at <= now) sendMark(marks.splice(i, 1)[0]!.name)
    if (!current) {
      const replied = lastReply !== null && utteranceEnd !== null && lastReply > utteranceEnd
      const quiet = replied && playAt <= now && now - Math.max(lastReply!, playAt) >= (call.quietMs * RATE) / 1000
      const waited = ms(now - waitingSince)
      const ready = waited >= call.gapMs && (utteranceEnd === null || quiet || waited >= call.replyWaitMs)
      if (ready) {
        const next = call.utterances.shift()
        if (!next) break
        current = { ...next, at: 0 }
        call.event("utterance_start", { utterance: next.label, atMs: ms(now) })
      }
    }
    let pcm: Int16Array
    if (current) {
      pcm = silence(20)
      pcm.set(current.pcm.subarray(current.at, current.at + FRAME))
      current.at += FRAME
      if (current.at >= current.pcm.length) {
        utteranceEnd = now + FRAME
        waitingSince = utteranceEnd
        call.latencies.push({ utterance: current.label, endedAtMs: ms(utteranceEnd), firstReplyAtMs: null, latencyMs: null })
        call.event("utterance_end", { utterance: current.label, atMs: ms(utteranceEnd) })
        current = null
      }
    } else pcm = silence(20)
    call.caller.write(now, pcm)
    send({ event: "media", streamSid, media: { track: "inbound", chunk: String(chunk++), timestamp: String(ms(now - startPos)), payload: b64(encodeUlaw(pcm)) } })
  }
  // The caller hangs up.
  send({ event: "stop", streamSid, stop: { accountSid: call.accountSid, callSid: call.callSid } })
  try {
    ws.close(1000, "caller hung up")
  } catch {}
  call.event("caller_hung_up")
  call.pos = Math.max(nowPos(), playAt)
  return "caller"
}
