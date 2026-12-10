import type { RawEnv } from "./env.ts"
import { entry, rootResponse, servedAtFront } from "./wire-entry.ts"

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
 */
export type FrontEnv = RawEnv & { readonly API: Fetcher }

/** What the ticket and socket paths read in place of FRONT_LINK: authenticate (auth.ts) and the Stack team heal (stack-server.ts). */
export const FRONT_SECRETS = ["JWT_PRIVATE_JWK", "STACK_SECRET_SERVER_KEY"] as const

/** Whether the front answers this path itself: the root always; the ticket and sockets with FRONT_LINK, or else with every FRONT_SECRETS set. */
export const frontServes = (request: Request, path: string, raw: FrontEnv): boolean =>
  path === "/" || ((raw.FRONT_LINK !== undefined || FRONT_SECRETS.every((k) => typeof raw[k] === "string" && raw[k] !== "")) && servedAtFront(request, path))

export default {
  async fetch(request: Request, raw: FrontEnv): Promise<Response> {
    if (!frontServes(request, new URL(request.url).pathname, raw)) return raw.API.fetch(request)
    const entered = await entry(request, raw)
    if ("response" in entered) return entered.response
    // Only the root gets here: entry answers the ticket and every socket.
    return rootResponse()
  }
} satisfies ExportedHandler<FrontEnv>
