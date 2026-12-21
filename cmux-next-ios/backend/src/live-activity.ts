import { classifyApns, forgetProviderToken, sendEachApns, signingConfig, tokensByEnvironment, previewsOffTitle, type ApnsConfig, type NotifyEvent } from "./push.ts"
import type { PushKind, PushRegistration } from "./store-types.ts"

/**
 * Live Activities (PROTOCOL.md "Live Activities", API 0.22.0, `live-activity-v1`): one activity per Mac on each
 * phone, updated by an APNs `liveactivity` push beside each notify. The Worker writes only fixed words and the
 * event's routing ids, never agent output, so a sealed notify updates the activity with nothing of its content.
 */

/**
 * The headline words, equal to the no-agent variants of the Swift `Headline` enum
 * (cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSurfaces/ActivityPlan.swift); keep them in step. `chief` is the
 * Chief banner's own title (src/push.ts TITLES), which the activity shows as a finished turn.
 */
export const HEADLINES = {
  needsYou: "An agent needs you",
  done: "Finished",
  failed: "An agent stopped with an error",
  chief: "Chief replied"
} as const

/** Tokens per phone: at most this many Macs' activities. */
export const MAX_ACTIVITY_MACS = 32
/** An ActivityKit push token in lowercase hex (Apple's are 80 bytes or more today; the bound leaves room). */
export const ACTIVITY_TOKEN = /^[0-9a-f]{64,512}$/
/** At most one push-to-start per Mac and phone in this window (the alert push still goes every time). */
export const START_WINDOW_MS = 5 * 60_000

/** What `PUT /v1/devices/:id/push` stores for a phone; Mac ids lowercase. */
export interface LiveActivityTokens {
  readonly pushToStart: string | null
  readonly activities: Readonly<Record<string, string>>
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v)

/**
 * The body's `liveActivities`: undefined when absent (the stored tokens stay), null to forget them, else the
 * tokens (a string when malformed: the reason for the 400). Ownership of the Mac ids is checked by the caller.
 */
export const parseLiveActivities = (v: unknown): LiveActivityTokens | null | undefined | string => {
  if (v === undefined) return undefined
  if (v === null) return null
  const bad = `liveActivities must be {pushToStart?: hex, activities?: {<Mac device id>: hex}} with at most ${MAX_ACTIVITY_MACS} Macs`
  if (!isObject(v)) return bad
  let pushToStart: string | null = null
  if (v.pushToStart !== undefined && v.pushToStart !== null) {
    if (typeof v.pushToStart !== "string" || !ACTIVITY_TOKEN.test(v.pushToStart.toLowerCase())) return bad
    pushToStart = v.pushToStart.toLowerCase()
  }
  const activities: Record<string, string> = {}
  if (v.activities !== undefined && v.activities !== null) {
    if (!isObject(v.activities)) return bad
    const entries = Object.entries(v.activities)
    if (entries.length > MAX_ACTIVITY_MACS) return bad
    for (const [mac, token] of entries) {
      if (!UUID.test(mac.toLowerCase()) || typeof token !== "string" || !ACTIVITY_TOKEN.test(token.toLowerCase())) return bad
      activities[mac.toLowerCase()] = token.toLowerCase()
    }
  }
  return { pushToStart, activities }
}

/** Kinds that update an activity; `terminal` never does. */
export const activityKind = (kind: PushKind): boolean => kind !== "terminal"
const isAsk = (kind: PushKind) => kind === "question" || kind === "permission"

/** The `content-state` (the Swift `MacActivityAttributes.ContentState` keys; dates in Unix seconds). */
export const contentState = (e: Pick<NotifyEvent, "kind" | "eventId">, now: number): Record<string, unknown> => {
  const updatedAt = Math.floor(now / 1000)
  switch (e.kind) {
    case "question":
    case "permission":
      return { phase: "needsYou", headline: HEADLINES.needsYou, waiting: 1, ask: { eventID: e.eventId, kind: e.kind }, updatedAt }
    case "failed":
      return { phase: "failed", headline: HEADLINES.failed, waiting: 0, updatedAt }
    case "chief":
      return { phase: "done", headline: HEADLINES.chief, waiting: 0, updatedAt }
    default:
      return { phase: "done", headline: HEADLINES.done, waiting: 0, updatedAt }
  }
}

/** How long an activity's state stands before iOS shows it as stale: an ask an hour, an ended turn 30 minutes. */
export const staleAfterMs = (kind: PushKind) => (isAsk(kind) ? 3600_000 : 30 * 60_000)
/** APNs priority: 10 for what needs the person or went wrong, 5 for the rest (iOS budgets priority 10). */
export const activityPriority = (kind: PushKind) => (isAsk(kind) || kind === "failed" ? "10" : "5")

/** The `aps` of an update push. No `alert`: the notify's own alert push reaches the same phone. */
export const updatePayload = (e: Pick<NotifyEvent, "kind" | "eventId">, now: number) => ({
  aps: {
    timestamp: Math.floor(now / 1000),
    event: "update",
    "content-state": contentState(e, now),
    "stale-date": Math.floor((now + staleAfterMs(e.kind)) / 1000)
  }
})

/**
 * A push-to-start for the Mac's activity. iOS requires an `alert` on a start; it carries the previews-off banner
 * words and no sound, since the notify's own alert push already sounded.
 */
export const startPayload = (e: Pick<NotifyEvent, "kind" | "eventId" | "macId" | "macName">, now: number) => ({
  aps: {
    timestamp: Math.floor(now / 1000),
    event: "start",
    "attributes-type": "MacActivityAttributes",
    attributes: { macID: e.macId, macName: e.macName },
    "content-state": contentState(e, now),
    "stale-date": Math.floor((now + staleAfterMs(e.kind)) / 1000),
    alert: { title: previewsOffTitle(e.kind), body: e.macName }
  }
})

/** One activity push to send: the phone's registration (environment, topic) and which token and event. */
export interface ActivitySend {
  readonly target: PushRegistration
  readonly token: string
  readonly event: "update" | "start"
}

export interface ActivitySendResult {
  readonly token: string
  readonly event: "update" | "start"
  readonly outcome: "sent" | "drop_target" | "failed" | "skipped"
  readonly status: number
  readonly reason?: string
}

/** APNs answers that mean an activity token is gone: the activity ended, or the token expired. */
const activityTokenGone = (status: number, reason: string | undefined) => classifyApns(status, reason) === "drop_target" || reason === "ExpiredToken"

export const activityTopic = (appTopic: string) => `${appTopic}.push-type.liveactivity`

export const activityRequest = (send: ActivitySend, e: NotifyEvent, bearer: string, now: number): Request => {
  const host = send.target.environment === "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
  return new Request(`https://${host}/3/device/${send.token}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${bearer}`,
      "apns-topic": activityTopic(send.target.topic),
      "apns-push-type": "liveactivity",
      "apns-priority": activityPriority(e.kind),
      "apns-expiration": String(Math.floor((now + staleAfterMs(e.kind)) / 1000)),
      "content-type": "application/json"
    },
    body: JSON.stringify(send.event === "start" ? startPayload(e, now) : updatePayload(e, now))
  })
}

/** Sends every activity push (as sendApns, APNS_IN_FLIGHT at a time, per environment and topic); never throws. */
export const sendActivityPushes = async (
  config: ApnsConfig,
  sends: ReadonlyArray<ActivitySend>,
  e: NotifyEvent,
  now: number,
  fetcher: typeof fetch = fetch
): Promise<Array<ActivitySendResult>> => {
  if (sends.length === 0) return []
  // sendEachApns groups by environment and topic: each send stands in as a registration of the activity topic.
  const targets = sends.map((s) => ({ ...s.target, token: s.token, topic: activityTopic(s.target.topic) }))
  const byToken = new Map(sends.map((s) => [s.token, s]))
  const bearers = await tokensByEnvironment(config, targets, now)
  return sendEachApns(
    targets,
    async (t): Promise<ActivitySendResult> => {
      const send = byToken.get(t.token)!
      try {
        const res = await fetcher(activityRequest(send, e, bearers.get(t.environment)!, now))
        const body = res.status === 200 ? undefined : ((await res.json().catch(() => ({}))) as { reason?: unknown } | null)?.reason
        const reason = typeof body === "string" ? body : undefined
        if (res.status === 403 && (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken")) forgetProviderToken(signingConfig(config, t.environment))
        const outcome = res.status === 200 ? "sent" : activityTokenGone(res.status, reason) ? "drop_target" : "failed"
        return { token: t.token, event: send.event, outcome, status: res.status, ...(reason ? { reason } : {}) }
      } catch (err) {
        return { token: t.token, event: send.event, outcome: "failed", status: 0, reason: String(err).slice(0, 120) }
      }
    },
    (t, by) => ({ token: t.token, event: byToken.get(t.token)!.event, outcome: "skipped", status: by.status, ...(by.reason ? { reason: by.reason } : {}) }),
    "live activity"
  )
}

/** What the hub hands back for one phone of a notify: its activity token for the Mac, or a start token it may use. */
export interface ActivityPlanEntry {
  readonly phone: string
  readonly activity?: string
  readonly start?: string
}

/**
 * Which activity push each target gets: an update where the phone holds a token for the Mac, else a start where
 * the hub granted one. Pure, for the notify route.
 */
export const activitySends = (targets: ReadonlyArray<PushRegistration>, plan: ReadonlyArray<ActivityPlanEntry>): Array<ActivitySend> => {
  const byPhone = new Map(plan.map((p) => [p.phone, p]))
  const out: Array<ActivitySend> = []
  for (const target of targets) {
    const p = byPhone.get(target.deviceId.toLowerCase())
    if (p?.activity) out.push({ target, token: p.activity, event: "update" })
    else if (p?.start) out.push({ target, token: p.start, event: "start" })
  }
  return out
}

/** Whether a notify of `kind` may start an activity on a phone: an ask, and the phone shows previews. */
export const mayStart = (kind: PushKind, target: Pick<PushRegistration, "previews">) => isAsk(kind) && target.previews
