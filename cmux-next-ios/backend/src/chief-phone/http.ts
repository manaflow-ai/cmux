// Small shared pieces of the Chief phone routes and webhooks.

import type { Env } from "../env.ts"
import { userHubName } from "../team-hub.ts"
import type { LineOwner } from "./line.ts"

export const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } })

export const fail = (status: number, code: string, message: string) => {
  const res = json({ error: { code, message } }, status)
  if (status === 429) res.headers.set("retry-after", "3600")
  return res
}

/** The origin the carrier and the Mac reach this Worker at. */
export const publicOrigin = (req: Request, env: Pick<Env, "CHIEF_PHONE_PUBLIC_ORIGIN">): string => {
  const configured = env.CHIEF_PHONE_PUBLIC_ORIGIN?.replace(/\/+$/, "")
  return configured || new URL(req.url).origin
}

/** The URL as the carrier signed it: the public origin, then the request's own path and query. */
export const publicUrl = (req: Request, env: Pick<Env, "CHIEF_PHONE_PUBLIC_ORIGIN">): string => {
  const u = new URL(req.url)
  return `${publicOrigin(req, env)}${u.pathname}${u.search}`
}

export const lineOf = (env: Env, number: string) => env.CHIEF_PHONE_LINE.get(env.CHIEF_PHONE_LINE.idFromName(number))

/** The Chief phone face of a user's hub. */
export const chiefHub = (env: Env, owner: LineOwner) => env.TEAM_HUB.get(env.TEAM_HUB.idFromName(userHubName(owner.ownerKey, owner.space))).chiefPhone(owner)
