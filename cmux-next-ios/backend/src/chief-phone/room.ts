import { DurableObject } from "cloudflare:workers"
import type { TeamHub } from "../team-hub.ts"
import { MAC_JOIN_TIMEOUT_MS, ROOM_BUFFER_FRAMES, seconds } from "./rules.ts"

/**
 * One per Chief phone call (`idFromName(callId)`, PROTOCOL.md "Chief phone", "The call room"): the carrier's media
 * stream on one side, the user's Mac on the other, each frame passed on verbatim. The room holds at most 2 s of
 * the caller's audio while the Mac joins and keeps no audio after; it tells the user's hub whether the Mac
 * answered and for how long. A Mac that has not joined 5 s after the ring ends the call (the carrier then asks
 * `hooks/after`, which goes to voicemail).
 */
export interface RoomInit {
  readonly callId: string
  /** The user's hub (`userHubName`) and its owner, told how the call ended. */
  readonly hubName: string
  readonly owner: { readonly ownerKey: string; readonly space: string }
  /** The Mac the call was rung to: the only one its ticket admits. */
  readonly mac: string
  readonly startedAt: number
}

interface RoomMeta extends RoomInit {
  carrierJoined: boolean
  macJoined: boolean
  answered: boolean
  answeredAt: number | null
  ended: boolean
  seconds: number
  /** The carrier's `connected` and `start` frames, kept for a Mac that joins after them. */
  head: Array<string>
}

export interface RoomOutcome {
  readonly macJoined: boolean
  readonly answered: boolean
  readonly seconds: number
}

/** Frames a Mac may send toward the carrier; `hangup` is the Mac's own and ends the call. */
const MAC_EVENTS = new Set(["media", "mark", "clear"])
/** How long a finished room keeps its outcome for `hooks/after`. */
const KEEP_MS = 10 * 60_000
const MAX_FRAME = 64 * 1024

type RoomEnv = { readonly TEAM_HUB: DurableObjectNamespace<TeamHub> }

export class ChiefCallRoom extends DurableObject<RoomEnv> {
  private meta: RoomMeta | undefined
  /** Caller audio (and marks, dtmf) waiting for the Mac, at most ROOM_BUFFER_FRAMES. */
  private buffer: Array<string> = []

  private async load(): Promise<RoomMeta | undefined> {
    this.meta ??= await this.ctx.storage.get<RoomMeta>("meta")
    return this.meta
  }

  private async save() {
    if (this.meta) await this.ctx.storage.put("meta", this.meta)
  }

  async init(i: RoomInit): Promise<void> {
    if (await this.load()) return
    this.meta = { ...i, carrierJoined: false, macJoined: false, answered: false, answeredAt: null, ended: false, seconds: 0, head: [] }
    await this.save()
    await this.ctx.storage.setAlarm(i.startedAt + MAC_JOIN_TIMEOUT_MS)
  }

  /** Ends the call if it still runs, and answers how it went (`hooks/after`). */
  async finish(): Promise<RoomOutcome> {
    const m = await this.load()
    if (!m) return { macJoined: false, answered: false, seconds: 0 }
    await this.end()
    return { macJoined: m.macJoined, answered: m.answered, seconds: m.seconds }
  }

  override async fetch(req: Request): Promise<Response> {
    if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response(null, { status: 426 })
    const m = await this.load()
    if (!m || m.ended) return new Response(null, { status: 410 })
    const side = new URL(req.url).pathname
    if (side === "/carrier") {
      if (m.carrierJoined) return new Response(null, { status: 409 })
      m.carrierJoined = true
    } else if (side === "/mac") {
      if (req.headers.get("x-chief-mac") !== m.mac) return new Response(null, { status: 403 })
      if (m.macJoined) return new Response(null, { status: 409 })
      m.macJoined = true
    } else return new Response(null, { status: 404 })
    await this.save()
    const pair = new WebSocketPair()
    const tag = side.slice(1)
    this.ctx.acceptWebSocket(pair[1], [tag])
    if (tag === "mac") {
      for (const f of [...m.head, ...this.buffer.splice(0)]) pair[1].send(f)
    }
    return new Response(null, { status: 101, webSocket: pair[0] })
  }

  private sock(tag: "carrier" | "mac"): WebSocket | undefined {
    return this.ctx.getWebSockets(tag).find((w) => w.readyState === WebSocket.OPEN)
  }

  override async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const m = await this.load()
    if (!m || m.ended || typeof message !== "string" || message.length > MAX_FRAME) return
    let event: unknown
    try {
      event = (JSON.parse(message) as { event?: unknown }).event
    } catch {
      return
    }
    if (this.ctx.getTags(ws).includes("carrier")) {
      const mac = this.sock("mac")
      if (mac) mac.send(message)
      else if (event === "connected" || event === "start") {
        m.head.push(message)
        await this.save()
      } else if (event !== "stop") {
        this.buffer.push(message)
        if (this.buffer.length > ROOM_BUFFER_FRAMES) this.buffer.splice(0, this.buffer.length - ROOM_BUFFER_FRAMES)
      }
      if (event === "stop") await this.end()
      return
    }
    if (event === "hangup") return this.end()
    if (typeof event !== "string" || !MAC_EVENTS.has(event)) return
    if (!m.answered) {
      m.answered = true
      m.answeredAt = Date.now()
      await this.save()
    }
    this.sock("carrier")?.send(message)
  }

  override async webSocketClose(ws: WebSocket): Promise<void> {
    await this.end()
  }

  override async webSocketError(ws: WebSocket): Promise<void> {
    await this.end()
  }

  override async alarm(): Promise<void> {
    const m = await this.load()
    if (!m) return
    if (m.ended) {
      await this.ctx.storage.deleteAll()
      this.meta = undefined
      return
    }
    // The ring's join window passed without the Mac: the carrier goes to `hooks/after`, then voicemail.
    if (!m.macJoined) await this.end()
  }

  /** Once: closes both sides, reports to the hub, keeps the outcome a while for `hooks/after`. */
  private async end(): Promise<void> {
    const m = await this.load()
    if (!m || m.ended) return
    m.ended = true
    m.seconds = m.answered && m.answeredAt ? seconds(Date.now() - m.answeredAt) : 0
    m.head = []
    this.buffer = []
    await this.save()
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.close(1000, "call ended")
      } catch {}
    }
    await this.ctx.storage.setAlarm(Date.now() + KEEP_MS)
    const hub = this.env.TEAM_HUB.get(this.env.TEAM_HUB.idFromName(m.hubName))
    await hub
      .chiefPhone(m.owner)
      .callEnded(m.callId, m.answered, m.seconds)
      .catch((e: unknown) => console.log(JSON.stringify({ msg: "chief call report failed", error: String(e) })))
  }
}
