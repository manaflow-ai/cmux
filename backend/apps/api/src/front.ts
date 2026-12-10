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
 */
export type FrontEnv = RawEnv & { readonly API: Fetcher }

export default {
  async fetch(request: Request, raw: FrontEnv): Promise<Response> {
    if (!servedAtFront(request, new URL(request.url).pathname)) return raw.API.fetch(request)
    const entered = await entry(request, raw)
    if ("response" in entered) return entered.response
    // Only the root gets here: entry answers the ticket and every socket.
    return rootResponse()
  }
} satisfies ExportedHandler<FrontEnv>
