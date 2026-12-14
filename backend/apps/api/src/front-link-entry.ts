import { WorkerEntrypoint } from "cloudflare:workers"
import type { JWK } from "jose"
import { publicJwks } from "./auth.ts"
import { BASE_SPACE, spacedEnv } from "./build-space.ts"
import type { RawEnv } from "./env.ts"
import type { FrontLinkRpc } from "./front-link.ts"
import { stackServer } from "./stack-server.ts"

/**
 * The API Worker's side of FRONT_LINK (front-link.ts): the front Worker's only way to the API's secrets, and it
 * reaches no secret itself. The key set is the public one /.well-known/jwks.json serves; a Stack team read is the
 * same read the API's own heal makes. Reachable only over a service binding, never an HTTP route.
 */
export class FrontLink extends WorkerEntrypoint<RawEnv> implements FrontLinkRpc {
  async apiJwks(): Promise<{ keys: Array<JWK> }> {
    // Keys and the Stack project are the same in every build space: the base space's env serves both.
    return publicJwks(spacedEnv(this.env, BASE_SPACE)) as { keys: Array<JWK> }
  }

  async stackUserTeams(stackUser: string): Promise<ReadonlyArray<string> | "no_stack" | "unread"> {
    const stack = stackServer(spacedEnv(this.env, BASE_SPACE))
    if (!stack) return "no_stack"
    try {
      return [...(await stack.listUserTeams(stackUser))]
    } catch (e) {
      // Stack did not answer the API: the front answers what the API's own heal would (stack-team-heal.ts), not `unchecked`.
      console.error(JSON.stringify({ msg: "stack teams unreadable", error: e instanceof Error ? e.name : typeof e }))
      return "unread"
    }
  }
}
