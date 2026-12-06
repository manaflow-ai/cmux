import { describe, expect, it } from "vitest"
import { apnsPayload, apnsRequest, collapseId, loudness, parseNotify, sealedPayload, type NotifyEvent } from "../src/push.ts"
import type { PushRegistration } from "../src/store.ts"

// CMUX-2252: an ask asked while the person sits at the Mac goes to the phone quiet (passive: Notification
// Center and the Needs-you list, no sound, no banner); the ring when they leave replaces it.
const MAC = "11111111-1111-4111-8111-111111111111"
const ask: NotifyEvent = { eventId: "p-1", kind: "question", macId: MAC, macName: "Mac mini", sessionId: "s1", title: "Deploy?" }
const reg: PushRegistration = {
  deviceId: "d1",
  space: "",
  ownerUserId: "o",
  token: "aa",
  environment: "production",
  topic: "dev.cmux.mobile",
  kinds: ["question", "permission", "completed", "failed", "chief", "terminal"],
  mutedMacs: [],
  previews: true,
  updatedAt: ""
}

describe("quiet asks", () => {
  it("reads the Mac's alert, and drops an unknown one (rings)", () => {
    expect(parseNotify({ eventId: "p-1", kind: "question", alert: "quiet" })).toMatchObject({ alert: "quiet" })
    expect(parseNotify({ eventId: "p-1", kind: "question", alert: "ring" })).toMatchObject({ alert: "ring" })
    const loud = parseNotify({ eventId: "p-1", kind: "question", alert: "LOUD" })
    expect(typeof loud === "object" && "alert" in loud).toBe(false)
  })

  it("a quiet ask is passive with no sound; a ring or an ask from an older Mac is time-sensitive with sound", () => {
    expect(loudness({ ...ask, alert: "quiet" })).toEqual({ "interruption-level": "passive" })
    expect(loudness({ ...ask, alert: "ring" })).toEqual({ sound: "default", "interruption-level": "time-sensitive" })
    expect(loudness(ask)).toEqual({ sound: "default", "interruption-level": "time-sensitive" })
    // Not an ask: as before, whatever the field says.
    expect(loudness({ ...ask, kind: "completed", alert: "quiet" })).toEqual({ sound: "default" })
    const quiet = apnsPayload({ ...ask, alert: "quiet" }).aps
    expect(quiet["interruption-level"]).toBe("passive")
    expect("sound" in quiet).toBe(false)
    const sealed = sealedPayload({ ...ask, alert: "quiet" }, { box: "b", sig: "s" }).aps
    expect(sealed["interruption-level"]).toBe("passive")
    expect("sound" in sealed).toBe(false)
  })

  it("a quiet ask goes at low priority, and its ring replaces its banner", async () => {
    const quiet = apnsRequest(reg, { ...ask, alert: "quiet" }, "jwt", 0)
    expect(quiet.headers.get("apns-priority")).toBe("5")
    const ring = apnsRequest(reg, { ...ask, eventId: "p-1:ring", alert: "ring" }, "jwt", 0)
    expect(ring.headers.get("apns-priority")).toBe("10")
    expect(ring.headers.get("apns-collapse-id")).toBe(quiet.headers.get("apns-collapse-id"))
    expect(collapseId({ ...ask, eventId: "p-1:ring" })).toBe("p-1")
    // A long ask id: the Mac's ring keeps its first 59 characters, and still replaces the quiet banner.
    const long = `p-${"x".repeat(62)}`
    const ringID = `${long.slice(0, 59)}:ring`
    expect(collapseId({ ...ask, eventId: ringID })).toBe(collapseId({ ...ask, eventId: long }))
    // Other asks (a Needs-you item, `feed-<id>`) keep their whole id: two of them never share a banner.
    const feed = `feed-${"y".repeat(54)}`
    expect(collapseId({ ...ask, eventId: `${feed}a` })).not.toBe(collapseId({ ...ask, eventId: `${feed}b` }))
    // Only an ask is cut: another kind with a `p-` id and no session keeps 64 characters.
    const { sessionId: _, ...bare } = ask
    expect(collapseId({ ...bare, kind: "terminal", eventId: `p-${"z".repeat(62)}` })).toHaveLength(64)
  })
})
