import { importPKCS8, SignJWT } from "jose"
import type { Env } from "./env.ts"
import { notifyTargets, pushLifetimeSeconds, pushTargets, type NotifyEvent, type SealedBox } from "./push.ts"
import type { FcmRegistration, PushKind } from "./store-types.ts"

/** Optional FCM HTTP v1 sender. No send is enabled by partial configuration. */
export interface FcmConfig { readonly projectId: string; readonly clientEmail: string; readonly privateKey: string }
export const fcmConfig = (env: Pick<Env, "FCM_PROJECT_ID" | "FCM_CLIENT_EMAIL" | "FCM_PRIVATE_KEY_P8">): FcmConfig | null => {
  const values = [env.FCM_PROJECT_ID, env.FCM_CLIENT_EMAIL, env.FCM_PRIVATE_KEY_P8]
  if (values.some((value) => !value)) return null
  const projectId = env.FCM_PROJECT_ID!.trim()
  const clientEmail = env.FCM_CLIENT_EMAIL!.trim()
  const privateKey = env.FCM_PRIVATE_KEY_P8!.replace(/\\n/g, "\n")
  if (!/^[a-z0-9][a-z0-9-]{4,61}[a-z0-9]$/.test(projectId) ||
      !/^[^@\s]{1,254}@[A-Za-z0-9.-]{1,253}$/.test(clientEmail) ||
      !privateKey.includes("BEGIN PRIVATE KEY")) return null
  return { projectId, clientEmail, privateKey }
}

export const fcmPackages = (env: Pick<Env, "FCM_ANDROID_PACKAGES">): ReadonlySet<string> =>
  new Set((env.FCM_ANDROID_PACKAGES ?? "").split(",").map((value) => value.trim()).filter(Boolean))

const TOKEN = /^[A-Za-z0-9:_-]{1,4096}$/
const PROJECT = /^[a-z0-9][a-z0-9-]{4,61}[a-z0-9]$/
const PACKAGE = /^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$/
export const validFcmRegistration = (token: unknown, projectId: unknown, packageName: unknown, allowed: ReadonlySet<string>): boolean =>
  typeof token === "string" && TOKEN.test(token) && typeof projectId === "string" && PROJECT.test(projectId) &&
  typeof packageName === "string" && PACKAGE.test(packageName) && allowed.has(packageName)

/** FCM reaches the same one-phone-per-event partition as APNs. A lead excludes
 * batched phones, while a numbered batch selects only the boxes in that batch. */
export const fcmTargets = (
  registrations: ReadonlyArray<FcmRegistration>,
  macId: string,
  kind: PushKind,
  event: Pick<NotifyEvent, "sealed" | "batch" | "batchedPhones">,
): Array<FcmRegistration> => {
  // Android accepts only sealed messages. Older Macs may omit the box for a phone.
  return notifyTargets(pushTargets(registrations, macId, kind), event)
    .filter((registration) => !!event.sealed?.[registration.deviceId.toLowerCase()])
}

const ACCESS_TOKEN_URL = "https://oauth2.googleapis.com/token"
const FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging"
let cached: { project: string; email: string; digest: string; token: string; issued: number; expires: number } | undefined

export const fcmAccessToken = async (config: FcmConfig, now: number, fetcher: typeof fetch = fetch): Promise<string | null> => {
  try {
    const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(config.privateKey))
    const digest = Array.from(new Uint8Array(hash)).join(",")
    if (cached && cached.project === config.projectId && cached.email === config.clientEmail &&
        cached.digest === digest && now >= cached.issued && now < cached.expires) return cached.token
    const assertion = await new SignJWT({ scope: FCM_SCOPE }).setProtectedHeader({ alg: "RS256", typ: "JWT" })
      .setIssuer(config.clientEmail).setAudience(ACCESS_TOKEN_URL).setIssuedAt(Math.floor(now / 1000))
      .setExpirationTime(Math.floor(now / 1000) + 3600).sign(await importPKCS8(config.privateKey, "RS256"))
    const response = await fetcher(ACCESS_TOKEN_URL, {
      method: "POST", redirect: "manual", signal: AbortSignal.timeout(8_000), headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }).toString(),
    })
    if (!response.ok) return null
    const value = await response.json().catch(() => ({})) as { access_token?: unknown; expires_in?: unknown }
    if (typeof value.access_token !== "string" || value.access_token.length < 16 || value.access_token.length > 8192) return null
    const ttl = typeof value.expires_in === "number" ? Math.min(3000, value.expires_in - 60) : 0
    if (ttl > 0) cached = { project: config.projectId, email: config.clientEmail, digest, token: value.access_token,
      issued: now, expires: now + ttl * 1000 }
    return value.access_token
  } catch (_) { return null }
}

/** FCM receives only the already signed/sealed v3 object. No display or action fields are trusted from data. */
export const sealedFcmData = (event: Pick<NotifyEvent, "eventId" | "kind" | "macId">, sealed: SealedBox, previews: boolean): Record<string, string> => ({
  cmuxMobile: JSON.stringify({ v: 3, mac: event.macId, kind: event.kind, eventId: event.eventId, previews, box: sealed.box, sig: sealed.sig }),
  eventId: event.eventId,
})

export const fcmRequest = (config: FcmConfig, target: FcmRegistration, accessToken: string, data: Record<string, string>, kind: PushKind): Request => {
  if (target.projectId !== config.projectId) throw new Error("FCM project mismatch")
  const body = JSON.stringify({ message: { token: target.token, data, android: { priority: "HIGH", ttl: String(pushLifetimeSeconds(kind)) + "s", restricted_package_name: target.packageName } } })
  if (new TextEncoder().encode(body).byteLength > 4096) throw new Error("FCM payload too large")
  return new Request(`https://fcm.googleapis.com/v1/projects/${encodeURIComponent(config.projectId)}/messages:send`, {
    method: "POST", redirect: "manual", signal: AbortSignal.timeout(8_000), headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json" }, body,
  })
}

export interface FcmSendResult { readonly token: string; readonly outcome: "sent" | "drop_target" | "failed"; readonly status: number; readonly reason?: string }
export const sendFcm = async (config: FcmConfig, target: FcmRegistration, accessToken: string, data: Record<string, string>, kind: PushKind, fetcher: typeof fetch = fetch): Promise<FcmSendResult> => {
  try {
    const response = await fetcher(fcmRequest(config, target, accessToken, data, kind))
    if (response.status === 200) return { token: target.token, outcome: "sent", status: 200 }
    if (response.status === 401 && cached?.token === accessToken) cached = undefined
    const body = await response.json().catch(() => null) as { error?: { details?: unknown } } | null
    const details = body?.error?.details
    // A missing project, bad key or transient provider error must never retire a phone.
    const expired = response.status === 404 && Array.isArray(details) && details.some((item) =>
      item?.["@type"] === "type.googleapis.com/google.firebase.fcm.v1.FcmError" && item.errorCode === "UNREGISTERED")
    return { token: target.token, outcome: expired ? "drop_target" : "failed", status: response.status,
      reason: expired ? "unregistered" : "provider_error" }
  } catch (_) { return { token: target.token, outcome: "failed", status: 0, reason: "network" } }
}
