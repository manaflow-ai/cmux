import { createExecutionContext, env, waitOnExecutionContext } from "cloudflare:test"
import handler from "../src/index.ts"
import { expect, describe, it } from "vitest"
import { exportPKCS8, generateKeyPair } from "jose"
import type { Env } from "../src/env.ts"
import { token } from "./helpers.ts"

const packageName = "dev.cmux.android"
const fcmEnv = async (packages = packageName) => {
  const { privateKey } = await generateKeyPair("RS256", { extractable: true })
  return {
    ...(env as unknown as Env),
    FCM_PROJECT_ID: "cmux-project",
    FCM_CLIENT_EMAIL: "fcm-test@example.com",
    FCM_PRIVATE_KEY_P8: await exportPKCS8(privateKey),
    FCM_ANDROID_PACKAGES: packages,
  } as unknown as Parameters<typeof handler.fetch>[1]
}

const callWith = async (runtimeEnv: Parameters<typeof handler.fetch>[1], method: string, path: string, tok: string | undefined, body?: unknown) => {
  const ctx = createExecutionContext()
  const res = await handler.fetch(new Request(`https://api.test${path}`, {
    method,
    headers: { "content-type": "application/json", ...(tok ? { authorization: `Bearer ${tok}` } : {}) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) })
  }), runtimeEnv, ctx)
  await waitOnExecutionContext(ctx)
  return { status: res.status, json: (await res.json()) as any }
}

const defaults = env as unknown as Parameters<typeof handler.fetch>[1]
const baseCall = (method: string, path: string, tok: string, body?: unknown) => callWith(defaults, method, path, tok, body)
const register = async (tok: string, kind: "mac" | "phone", teamId: string) => {
  const deviceId = crypto.randomUUID()
  const response = await baseCall("POST", "/v1/devices", tok, { deviceId, kind, name: kind, teamId })
  expect(response.status).toBe(200)
  return deviceId
}

const body = (packageOverride = packageName) => ({ token: "fcm-token-abcdefghijklmnopqrstuvwxyz", projectId: "cmux-project", packageName: packageOverride })

describe("FCM route security and migration behavior", () => {
  it("returns fcm_disabled without writing a token", async () => {
    const t = await token("fcm-disabled-route")
    const phone = await register(t, "phone", "personal-fcm-disabled-route")
    expect(await baseCall("PUT", `/v1/devices/${phone}/fcm`, t, body())).toMatchObject({ status: 503, json: { error: { code: "fcm_disabled" } } })
    const devices = await baseCall("GET", "/v1/me/devices", t)
    expect(devices.json.devices.find((d: any) => d.deviceId === phone).push).toBe(false)
  })

  it("scopes registration to an owner's phone and reports FCM-only push state", async () => {
    const t = await token("fcm-owner-route")
    const other = await token("fcm-other-route")
    const runtimeEnv = await fcmEnv()
    const phone = await register(t, "phone", "personal-fcm-owner-route")
    const mac = await register(t, "mac", "personal-fcm-owner-route")
    const otherPhone = await register(other, "phone", "personal-fcm-other-route")
    expect(await callWith(runtimeEnv, "PUT", `/v1/devices/${phone}/fcm`, t, body())).toMatchObject({ status: 200, json: { fcm: { projectId: "cmux-project", packageName } } })
    expect((await callWith(runtimeEnv, "PUT", `/v1/devices/${mac}/fcm`, t, body())).status).toBe(400)
    expect((await callWith(runtimeEnv, "PUT", `/v1/devices/${otherPhone}/fcm`, t, body())).status).toBe(403)
    expect((await callWith(runtimeEnv, "GET", "/v1/me/devices", t)).json.devices.find((d: any) => d.deviceId === phone).push).toBe(true)
  })

  it("rejects a deleted phone's token registration", async () => {
    const t = await token("fcm-deleted-route")
    const runtimeEnv = await fcmEnv()
    const phone = await register(t, "phone", "personal-fcm-deleted-route")
    expect((await callWith(runtimeEnv, "DELETE", `/v1/devices/${phone}`, t)).status).toBe(200)
    expect((await callWith(runtimeEnv, "PUT", `/v1/devices/${phone}/fcm`, t, body())).status).toBe(404)
  })

  it("filters registrations after package allow-list rotation", async () => {
    const t = await token("fcm-rotation-route")
    const runtimeEnv = await fcmEnv(packageName)
    const rotated = await fcmEnv("dev.cmux.new")
    const mac = await register(t, "mac", "personal-fcm-rotation-route")
    const phone = await register(t, "phone", "personal-fcm-rotation-route")
    expect((await callWith(runtimeEnv, "PUT", `/v1/devices/${phone}/fcm`, t, body())).status).toBe(200)
    const r = await callWith(rotated, "POST", `/v1/devices/${mac}/notify`, t, { eventId: "fcm-rotation-event", kind: "question", agent: "Claude", place: "repo" })
    expect(r).toMatchObject({ status: 200, json: { configured: true, sent: 0, failed: 0, dropped: 0, wants: [] } })
  })
})
