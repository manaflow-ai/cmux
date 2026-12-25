import { describe, expect, it } from "vitest"
import { fcmConfig, fcmPackages, fcmRequest, fcmTargets, validFcmRegistration, sealedFcmData, sendFcm } from "../src/fcm.ts"
import type { FcmRegistration } from "../src/store-types.ts"

describe("optional FCM adapter", () => {
  it("is disabled by empty and partial secrets", () => {
    expect(fcmConfig({} as any)).toBeNull()
    expect(fcmConfig({ FCM_PROJECT_ID: "p", FCM_CLIENT_EMAIL: "", FCM_PRIVATE_KEY_P8: "x" } as any)).toBeNull()
  })
  it("requires package allow-list and bounded provider token", () => {
    const allowed = fcmPackages({ FCM_ANDROID_PACKAGES: "dev.cmux.android" })
    expect(validFcmRegistration("token", "cmux-project", "dev.cmux.android", allowed)).toBe(true)
    expect(validFcmRegistration("token", "cmux-project", "dev.evil", allowed)).toBe(false)
    expect(validFcmRegistration("\n", "cmux-project", "dev.cmux.android", allowed)).toBe(false)
  })
  it("keeps lead and numbered batches one notification per target", () => {
    const base = (deviceId: string): FcmRegistration => ({ deviceId, space: "", ownerUserId: "u", token: deviceId,
      projectId: "cmux-project", packageName: "dev.cmux.android", kinds: ["question"],
      mutedMacs: [], previews: true, updatedAt: "" })
    const regs = [base("p1"), base("p2"), base("p3")]
    const sealed = { p1: { box: "a", sig: "a".repeat(128) }, p2: { box: "b", sig: "b".repeat(128) }, p3: { box: "c", sig: "c".repeat(128) } }
    expect(fcmTargets(regs, "m", "question", { sealed, batchedPhones: ["p2"] }).map((r) => r.deviceId)).toEqual(["p1", "p3"])
    expect(fcmTargets(regs, "m", "question", { sealed: { p2: sealed.p2 }, batch: 1 }).map((r) => r.deviceId)).toEqual(["p2"])
  })

  it("builds sealed data-only requests", async () => {
    const config = { projectId: "cmux-project", clientEmail: "svc@example.com", privateKey: "secret" }
    const data = sealedFcmData({ eventId: "evt", kind: "question", macId: "mac" }, { box: "A", sig: "a".repeat(128) }, false)
    const req = fcmRequest(config, { token: "t", projectId: "cmux-project", packageName: "dev.cmux.android", deviceId: "d", space: "", ownerUserId: "u", kinds: ["question"], mutedMacs: [], previews: false, updatedAt: "" }, "oauth-token", data, "question")
    const body = await req.clone().json() as any
    expect(body.message.notification).toBeUndefined()
    expect(body.message.android.ttl).toBe("86400s")
    expect(body.message.android.restricted_package_name).toBe("dev.cmux.android")
    expect(body.message.data.cmuxMobile).toContain('"v":3')
  })

  it("keeps provider and configuration failures distinct from an expired phone registration", async () => {
    const target: FcmRegistration = { token: "test", projectId: "cmux-project", packageName: "dev.cmux.android",
      deviceId: "d", space: "", ownerUserId: "u", kinds: ["terminal"], mutedMacs: [], previews: false, updatedAt: "" }
    const config = { projectId: target.projectId, clientEmail: "svc@example.com", privateKey: "fixture" }
    const send = async (details: unknown) => sendFcm(config, target, "fixture", {}, "terminal",
      async () => Response.json({ error: { status: "NOT_FOUND", details } }, { status: 404 }))
    expect((await send(undefined)).outcome).toBe("failed")
    expect((await send([{ errorCode: "UNREGISTERED" }])).outcome).toBe("failed")
    const type = "type.googleapis.com/google.firebase.fcm.v1.FcmError"
    expect((await send([{ "@type": type, errorCode: "UNREGISTERED" }])).outcome).toBe("drop_target")
    expect(() => fcmRequest({ ...config, projectId: "other" }, target, "fixture", {}, "terminal")).toThrow()
    expect(() => fcmRequest(config, target, "fixture", { data: "x".repeat(4096) }, "terminal")).toThrow()
  })
})
