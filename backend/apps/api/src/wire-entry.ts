import type { Principal } from "@cmux/ownership"
import { spaceOf, spacedEnv } from "./build-space.ts"
import { floorRefusal, noteClient } from "./client-census.ts"
import type { Env, RawEnv } from "./env.ts"
import { markUnchecked } from "./front-link.ts"
import { isMachineInstallKind } from "./machine-installs.ts"
import { isCloudPath, platformForward } from "./platform-forward.ts"
import { signInRules, ssoGate, versionRefusal } from "./policy-gate.ts"
import { principalForOwner, selectTeam, TEAM_SUBPROTOCOL_PREFIX } from "./team-select.ts"
import { forwardHeaders, handleWireTicket, spendTicketAtEntry, wireCredential, wireUnauthenticated, type SpentTicket, type WireScope } from "./wire-ticket.ts"

/**
 * The entry every request takes, and the wire sockets (`/v1/wire/*`): shared by the full API Worker (index.ts) and
 * the small front Worker (front.ts). Nothing here may import a route handler, a driver or the Chief code: the
 * front's bundle is this module's closure, and its size sets the front's cold start.
 */

/** The owner each wire scope reaches (principalForOwner). */
const WIRE_OWNER: Readonly<Record<string, string>> = { team: "cloud:TeamDO", feed: "cloud:FeedDO", cloud: "cloud:CloudDO", conv: "cloud:ConversationDO", mux: "cloud:MuxDO" }

/** The SSO gate could not reach a TeamDO or UserDO: retryable, never a 500 (cx-44j.51). */
export const gateUnreachable = (e: unknown) => {
  console.error(JSON.stringify({ msg: "sso gate unreachable", error: String(e) }))
  return Response.json({ error: { code: "owner.unreachable", message: "the sign-in policy could not be checked; retry", retryable: true } }, { status: 503 })
}

/**
 * WebSocket gateway: `GET /v1/wire/{user|team|feed|cloud}` and `/v1/wire/conv/<conversation>` with subprotocol
 * `cmux.wire.v1`. The credential is the Authorization header (native clients), a `ticket.<ticket>`
 * subprotocol from POST /v1/wire/ticket, bound to its scope (browsers); the legacy `bearer.<token>` subprotocol is
 * retired (wire-ticket.ts; invocation logs record every header but Authorization). The Worker
 * authenticates and passes the principal to the owner DO; frames never carry identity.
 */
const wire = async (request: Request, env: Env, spent: SpentTicket | undefined, scope: WireScope, conversation?: string /* or agent for mux */): Promise<Response> => {
  const credential = await wireCredential(request, env, spent, scope)
  if (!credential.ok) return credential.response
  const { principal: authenticatedToken, protocols } = credential
  if (!authenticatedToken?.user || !authenticatedToken.team) return wireUnauthenticated()
  // A session names a shared team with the `team.<id>` subprotocol; TeamDO confirms the membership (team-select.ts).
  const selected = await selectTeam(env, { ...authenticatedToken, user: authenticatedToken.user, team: authenticatedToken.team }, protocols.find((p) => p.startsWith(TEAM_SUBPROTOCOL_PREFIX))?.slice(TEAM_SUBPROTOCOL_PREFIX.length))
  if (!selected.ok) {
    const refused = Response.json({ error: { code: selected.code, message: selected.message } }, { status: selected.code === "owner.unreachable" ? 503 : 403 })
    // The front's FRONT_LINK call failed: front.ts forwards the request to the API instead of sending this.
    return selected.unchecked ? markUnchecked(refused) : refused
  }
  const authenticated = selected.principal
  // A VM install has no socket (review P1): it reaches only the cloud.vm.* ops.
  if (isMachineInstallKind(authenticated.install_kind)) return Response.json({ error: { code: "auth.forbidden", message: "a VM install has no socket" } }, { status: 403 })
  // Team policy (P17-4): SSO (own team and the email domain's team), minimum client version for every connect.
  let rules: Awaited<ReturnType<typeof signInRules>>, gate: Awaited<ReturnType<typeof ssoGate>>
  try {
    ;[rules, gate] = [await signInRules(env, authenticated.team, authenticated.user), await ssoGate(env, authenticated)]
  } catch (e) {
    return gateUnreachable(e)
  }
  // The Stack session id and the install's email domain serve only this gate; owners never receive them.
  const { stack_session: _session, email_domain: _domain, ...authed } = gate.principal
  const clientVersion = request.headers.get("x-cmux-client-version")
  const refused = gate.refusal ?? versionRefusal(clientVersion, rules) ?? floorRefusal(env, clientVersion)
  noteClient(env, "connect", authenticated.install_kind ?? authenticated.kind, clientVersion, refused?.code === "client.too_old")
  if (refused) return Response.json({ error: refused }, { status: 403 })
  // TeamDO and FeedDO cannot see UserDO's revocations; resolve the grant first (UserDO checks its own installs).
  // In a shared team, a role without team.resources (guest, billing) opens no owner's socket but TeamDO's, which checks by grant (review P2-2).
  const granted = scope === "user" ? authed : await principalForOwner(env, WIRE_OWNER[scope] ?? "", authed).catch(() => null)
  if (granted === null) return Response.json({ error: { code: "owner.unreachable", message: "team membership could not be checked; retry" } }, { status: 503 })
  const principal = granted && !("refused" in granted) ? granted : undefined
  if (!principal) return new Response("forbidden", { status: 403 })
  if (scope === "host") return hostReplica(request, env, protocols, principal, conversation!)
  const [ns, entity] =
    scope === "user"
      ? [env.USER_DO, principal.user]
      : scope === "team"
        ? [env.TEAM_DO, principal.team]
        : scope === "feed"
          ? [env.FEED_DO, principal.user]
          : scope === "cloud"
            ? [env.CLOUD_DO, principal.team]
          : scope === "conv"
            ? [env.CONVERSATION_DO, conversation]
            : scope === "mux"
              ? [env.MUX_DO, conversation]
              : [undefined, undefined]
  if (!ns || !entity) return new Response("not found", { status: 404 })
  const headers = forwardHeaders(request, protocols)
  headers.set("x-cmux-entity", entity)
  headers.set("x-cmux-principal", JSON.stringify(principal))
  const stub = (ns as DurableObjectNamespace).get((ns as DurableObjectNamespace).idFromName(entity))
  return stub.fetch(new Request(request.url, { headers, method: "GET" }))
}

/**
 * `/v1/wire/host/<host>`: the host's read replica in its HostDO (host-replica/wire.ts). TeamDO names
 * the role from the host record: the enrolling install publishes, the owner's other sessions and
 * installs read, anyone else gets 403.
 */
const hostReplica = async (request: Request, env: Env, protocols: ReadonlyArray<string>, principal: Principal, host: string): Promise<Response> => {
  const team = env.TEAM_DO.get(env.TEAM_DO.idFromName(principal.team!))
  const role = await team.hostReplicaRole(principal.team!, host, principal).catch(() => undefined)
  if (role === undefined) return Response.json({ error: { code: "owner.unreachable", message: "the host directory could not be checked; retry" } }, { status: 503 })
  if (role === null) return new Response("forbidden", { status: 403 })
  const headers = forwardHeaders(request, protocols)
  headers.set("x-cmux-host", host)
  headers.set("x-cmux-replica-role", role)
  headers.set("x-cmux-principal", JSON.stringify(principal))
  return env.HOST_DO.get(env.HOST_DO.idFromName(host)).fetch(new Request(request.url, { headers, method: "GET" }))
}

type WireRoute = { readonly scope: WireScope; readonly id?: string }

/** The wire socket a request asks for: its path and a websocket upgrade; else undefined. */
export const wireRoute = (request: Request, path: string): WireRoute | undefined => {
  if (request.headers.get("Upgrade") !== "websocket") return undefined
  const m = path.match(/^\/v1\/wire\/(user|team|feed|cloud)$/)
  if (m) return { scope: m[1] as WireScope }
  // Home (E5): one socket per conversation; the ConversationDO admits current participants only.
  const conv = path.match(/^\/v1\/wire\/conv\/(conv_(?:dm_)?[0-9A-HJKMNP-TV-Z]{26})$/)
  if (conv) return { scope: "conv", id: conv[1]! }
  // A chief's wake queue (mux:<agent>): the chief's agent token or its owner; install_kind is resolved.
  const mux = path.match(/^\/v1\/wire\/mux\/(agent_[A-Za-z0-9_.-]{1,64})$/)
  if (mux) return { scope: "mux", id: mux[1]! }
  // A host's read replica (object-sync phase 3): its publisher and its owner's readers.
  const host = path.match(/^\/v1\/wire\/host\/(host_[a-z0-9]{20})$/)
  if (host) return { scope: "host", id: host[1]! }
  return undefined
}

/** The paths the front Worker serves itself: the root, the wire ticket and the wire sockets. Every other path it forwards. */
export const servedAtFront = (request: Request, path: string): boolean => path === "/" || path === "/v1/wire/ticket" || wireRoute(request, path) !== undefined

/** The root answers what the API router answers for a path it has no route for: an empty 404 (test/wire-entry.test.ts). */
export const rootResponse = (): Response => new Response(null, { status: 404 })

/** What `entry` leaves for the caller's own routes: the request's spaced env, its URL and the ticket it spent. */
export type Entered = { readonly env: Env; readonly url: URL; readonly spent: SpentTicket | undefined }

/** A response that ends the request; a socket's carries its spaced env and the ticket it spent (front.ts reissues it to forward an `unchecked` one). */
export type Ended = { readonly response: Response; readonly env?: Env; readonly spent?: SpentTicket }

/**
 * The start of every request, in order: the build space, the wire ticket spend, the platform cutover, the NEXT
 * Cloud refusal, the wire ticket mint and the wire sockets. A response ends the request; else the caller routes on.
 */
export const entry = async (request: Request, raw: RawEnv): Promise<Ended | Entered> => {
  // The request's build space (build-space.ts): every object it reaches is that space's. Production refuses a dev space.
  const space = spaceOf(request, raw)
  if (!space.ok) return { response: space.response }
  const env = spacedEnv(raw, space.space)
  const url = new URL(request.url)
  // A wire ticket is spent by the first request that carries it, on any path (wire-ticket.ts).
  const spent = await spendTicketAtEntry(request, env)
  // The platform cutover (platform-forward.ts): a surface in PLATFORM_SURFACES goes to the PLATFORM binding. Unset: nothing changes.
  const forwarded = await platformForward(request, env, url.pathname)
  if (forwarded) return { response: forwarded }
  // NEXT Cloud's routes outside the op path (bind, keyset, acpmux, trajectories, client session, guest exec and files)
  // are served by cmux-platform; platformForward above sends them there. Without that binding they have no server here.
  if (isCloudPath(url.pathname)) return { response: Response.json({ ok: false, error: { code: "owner.unreachable", message: "NEXT Cloud is served by cmux-platform", retryable: true } }, { status: 503 }) }
  // A single-use wire ticket for a browser socket (wire-ticket.ts): Authorization header only.
  if (url.pathname === "/v1/wire/ticket") return { response: await handleWireTicket(request, env) }
  const route = wireRoute(request, url.pathname)
  if (route) return { response: await wire(request, env, spent, route.scope, route.id), env, ...(spent ? { spent } : {}) }
  return { env, url, spent }
}
