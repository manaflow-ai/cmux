// The Chief phone face of a user's hub (TeamHub.chiefPhone): an RpcTarget the Worker's routes and webhooks call,
// over the hub's tables (hub-state.ts) and its Mac sockets (the port).

import { RpcTarget } from "cloudflare:workers"
import { ChiefPhoneStore, type Recent, type Voicemail } from "./hub-state.ts"
import type { ChiefCallRoom } from "./room.ts"
import { decideInbound, maskNumber, type InboundDecision, type LineState } from "./rules.ts"
import { macTicket, mediaToken, roomKey } from "./tokens.ts"
import type { ChiefPhoneEnv } from "./carrier.ts"

/** A Mac of the user as the hub sees it now. */
export interface PortMac {
  readonly deviceId: string
  /** An open signaling socket. */
  readonly online: boolean
  /** Its registration listed `chief-phone-v1`. */
  readonly capable: boolean
  readonly offlineReason?: string
  readonly connectedAt?: number
}

/** What the hub lends: its Macs and a way to send a frame to one's socket. */
export interface HubPort {
  readonly env: ChiefPhoneEnv & { readonly CHIEF_CALL_ROOM: DurableObjectNamespace<ChiefCallRoom> }
  /** The name of this hub (`userHubName`), which the call room reports back to. */
  readonly hubName: string
  readonly owner: { readonly ownerKey: string; readonly space: string }
  macs(): ReadonlyArray<PortMac>
  send(deviceId: string, text: string): boolean
}

export interface MacState {
  online: boolean
  /** Null when online; else `no_mac` (none registered), `not_supported` (none lists the capability), `offline`, or the Mac's own offline reason. */
  reason: string | null
}

export interface ChiefPhoneView {
  state: LineState
  number: string | null
  owner: { number_masked: string; verified: boolean } | null
  verify: { code: string; expires_at: string } | null
  mac: MacState
  voicemail: { waiting: number }
  recent: Array<Recent>
}

export type InboundAnswer = { decision: Exclude<InboundDecision, "connect"> } | { decision: "connect"; callId: string; streamUrl: string }

const wsOrigin = (origin: string) => origin.replace(/^http/, "ws")

/** The Mac that takes calls: a capable Mac with an open socket, the most recently connected. */
export const callMac = (macs: ReadonlyArray<PortMac>): PortMac | undefined =>
  macs.filter((m) => m.capable && m.online && m.offlineReason !== "sleep").sort((a, b) => (b.connectedAt ?? 0) - (a.connectedAt ?? 0))[0]

export const macState = (macs: ReadonlyArray<PortMac>): MacState => {
  if (callMac(macs)) return { online: true, reason: null }
  if (macs.length === 0) return { online: false, reason: "no_mac" }
  const capable = macs.filter((m) => m.capable)
  if (capable.length === 0) return { online: false, reason: macs.some((m) => m.online) ? "not_supported" : "offline" }
  return { online: false, reason: capable.find((m) => m.offlineReason)?.offlineReason ?? "offline" }
}

/** The `chief_voicemail` frame for a Mac, or null when none waits. */
export const voicemailFrame = (waiting: number) => (waiting > 0 ? JSON.stringify({ type: "chief_voicemail", waiting }) : null)

export class ChiefPhoneHub extends RpcTarget {
  constructor(
    private readonly store: ChiefPhoneStore,
    private readonly port: HubPort
  ) {
    super()
  }

  view(now: number): ChiefPhoneView {
    this.store.sweep(now)
    const l = this.store.line()
    const pending = this.store.pending(now)
    return {
      state: l.state,
      number: l.number,
      owner: l.owner ? { number_masked: maskNumber(l.owner), verified: l.ownerVerified } : null,
      verify: pending?.live && l.code && l.codeExpires ? { code: l.code, expires_at: new Date(l.codeExpires).toISOString() } : null,
      mac: macState(this.port.macs()),
      voicemail: { waiting: this.store.waiting() },
      recent: this.store.recent()
    }
  }

  provisionBegin(now: number) {
    return this.store.provisionBegin(now)
  }
  provisionDone(number: string, ref: string) {
    this.store.provisionDone(number, ref)
  }
  provisionFailed() {
    this.store.provisionFailed()
  }
  release() {
    return this.store.release()
  }
  setEnabled(enabled: boolean) {
    return this.store.setEnabled(enabled)
  }
  ownerStart(number: string, now: number) {
    return this.store.ownerStart(number, now)
  }
  ownerClear() {
    this.store.ownerClear()
  }
  verify(from: string, digits: string, now: number) {
    return this.store.verifyDigits(from, digits, now)
  }

  /** Steps 1 to 5 of an incoming call (design section 3.2); a `connect` has rung the Mac already. */
  async inbound(c: { from: string | null; callSid: string; origin: string; now: number }): Promise<InboundAnswer> {
    const { now } = c
    this.store.sweep(now)
    const l = this.store.line()
    const from = c.from
    const mac = callMac(this.port.macs())
    const decision = decideInbound({
      state: l.state,
      owner: l.ownerVerified ? l.owner : null,
      pending: this.store.pending(now),
      from,
      refusedToday: from ? this.store.refusedToday(from, now) : 0,
      busy: this.store.busy(now),
      macOnline: !!mac
    })
    const fromMasked = from ? maskNumber(from) : "unknown"
    if (decision === "refuse" || decision === "reject") {
      if (from) this.store.noteRefused(from, now)
      this.store.addCall({ callSid: c.callSid, kind: "refused", fromMasked, live: false }, now)
      return { decision }
    }
    if (decision === "voicemail" || decision === "busy") {
      this.store.addCall({ callSid: c.callSid, kind: "missed", fromMasked, live: false }, now)
      return { decision }
    }
    if (decision !== "connect" || !mac) return { decision: decision === "connect" ? "voicemail" : decision }
    const key = roomKey(this.port.env)
    if (!key) return { decision: "not_taking" }
    const callId = this.store.addCall({ callSid: c.callSid, kind: "missed", fromMasked, live: true, mac: mac.deviceId }, now)
    const ns = this.port.env.CHIEF_CALL_ROOM
    const startedAt = new Date(now).toISOString()
    await ns.get(ns.idFromName(callId)).init({ callId, hubName: this.port.hubName, owner: this.port.owner, mac: mac.deviceId, startedAt: now })
    const ticket = await macTicket(key, callId, mac.deviceId, now)
    const roomUrl = `${wsOrigin(c.origin)}/v1/chief-phone/calls/${callId}/mac`
    const sent = this.port.send(mac.deviceId, JSON.stringify({ type: "chief_call", callId, ticket, roomUrl, fromMasked, startedAt }))
    if (!sent) {
      this.store.callEnded(callId, false, 0)
      return { decision: "voicemail" }
    }
    return { decision: "connect", callId, streamUrl: `${wsOrigin(c.origin)}/v1/chief-phone/calls/${callId}/media/${await mediaToken(key, callId, now)}` }
  }

  /** The call a carrier call id rang, for `hooks/after`. */
  callOf(callSid: string): { id: string; live: boolean } | null {
    const c = this.store.callOfSid(callSid)
    return c ? { id: c.id, live: c.live } : null
  }

  callEnded(callId: string, answered: boolean, seconds: number) {
    this.store.callEnded(callId, answered, seconds)
  }

  /** Keeps a voicemail and tells an online Mac at once. */
  voicemailPut(c: { callSid: string; from: string | null; audio: Uint8Array; seconds: number; now: number }): string {
    this.store.sweep(c.now)
    const id = this.store.voicemailPut(c.callSid, c.from, c.audio, c.seconds, c.now)
    const mac = callMac(this.port.macs())
    const frame = voicemailFrame(this.store.waiting())
    if (mac && frame) this.port.send(mac.deviceId, frame)
    return id
  }

  voicemails(now: number): Array<Voicemail> {
    this.store.sweep(now)
    return this.store.voicemails()
  }
  voicemailAudio(id: string): Uint8Array | null {
    return this.store.voicemailAudio(id)
  }
  voicemailDelete(id: string): boolean {
    return this.store.voicemailDelete(id)
  }
}
