import type { RawEnv } from "./env.ts"
import { forwardedUnchecked, isUnchecked, linkedVerifierFor, type LinkOutcome } from "./front-link.ts"
import { entry, rootResponse, servedAtFront } from "./wire-entry.ts"
import { reissueTicket } from "./wire-ticket.ts"

/**
 * The front Worker (wrangler.front.jsonc): the API's public hostname. Its bundle is small because a Worker's
 * cold start grows with its script size. It serves the root, the wire ticket and the wire sockets itself, through
 * the same entry as the full Worker (wire-entry.ts). Every other request goes unchanged to the full API Worker
 * over the `API` service binding, before any ticket is spent, so that Worker spends it exactly as before.
 *
 * The Durable Objects stay in the full Worker: the front binds them by `script_name`, so no class moves and no
 * migration runs. Crons, workflows and named entrypoints stay there too.
 *
 * It owns the API's public hostname (scripts/front-config.ts FRONT_ROUTES), so it must never answer differently
 * from the API Worker, and it holds no private secret: it verifies install tokens with the API's public keys and
 * reads a person's Stack teams through the API, both over the FRONT_LINK binding to the API's FrontLink entrypoint
 * (front-link.ts), under the same rate limits (it binds the API's namespaces). Without that binding, and without
 * the two secrets that would stand in for it, it serves only the root and passes everything else on (frontServes).
 * A failed FRONT_LINK call is `unchecked` (front-link.ts): the front does not know the API's answer then, so it
 * forwards the whole request to the API: before entry when no key set can be read (no ticket spent, no body read),
 * and after it when a socket's Stack read could not be asked (with a fresh ticket in place of the one it spent).
 */
export type FrontEnv = RawEnv & { readonly API: Fetcher }

/** What the ticket and socket paths read in place of FRONT_LINK: authenticate (auth.ts) and the Stack team heal (stack-server.ts). */
export const FRONT_SECRETS = ["JWT_PRIVATE_JWK", "STACK_SECRET_SERVER_KEY"] as const

/** Whether the front answers this path itself: the root always; the ticket and sockets with FRONT_LINK, or else with every FRONT_SECRETS set. */
export const frontServes = (request: Request, path: string, raw: FrontEnv): boolean =>
  path === "/" || ((raw.FRONT_LINK !== undefined || FRONT_SECRETS.every((k) => typeof raw[k] === "string" && raw[k] !== "")) && servedAtFront(request, path))

/** Whether the front holds the API's keys to verify install tokens with: `unchecked` when it verifies over FRONT_LINK and none could be read (auth.ts installKeys). */
export const frontKeys = (raw: FrontEnv): Promise<LinkOutcome> =>
  !raw.JWT_PRIVATE_JWK && raw.FRONT_LINK ? linkedVerifierFor(raw.ENVIRONMENT, raw.FRONT_LINK).ready() : Promise.resolve("ready")

export default {
  async fetch(request: Request, raw: FrontEnv): Promise<Response> {
    const path = new URL(request.url).pathname
    if (!frontServes(request, path, raw)) return raw.API.fetch(request)
    // No key set held and the API's could not be read: the API answers, before any ticket is spent or body read.
    if (path !== "/" && (await frontKeys(raw)) === "unchecked") return raw.API.fetch(request)
    const entered = await entry(request, raw)
    if ("response" in entered) {
      if (!isUnchecked(entered.response)) return entered.response
      // A socket's Stack read could not be asked over FRONT_LINK: the API answers it, spending a fresh ticket.
      const { env, spent } = entered
      const forwarded = await forwardedUnchecked(request, async () => (env && spent ? reissueTicket(env, spent) : undefined))
      return forwarded ? raw.API.fetch(forwarded) : entered.response
    }
    // Only the root gets here: entry answers the ticket and every socket.
    return rootResponse()
  }
} satisfies ExportedHandler<FrontEnv>
