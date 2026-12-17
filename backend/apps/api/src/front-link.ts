import { createLocalJWKSet, errors, type JWK, type JWTVerifyGetKey } from "jose"

/**
 * What the API Worker answers its front Worker (front.ts) over the FRONT_LINK service binding, a named entrypoint
 * (front-link-entry.ts FrontLink). With it the front holds no private secret: it verifies install tokens with the
 * API's public keys and reads a person's Stack teams through the API, so it never needs JWT_PRIVATE_JWK or
 * STACK_SECRET_SERVER_KEY. This module is the front's side and imports no Worker code (test-node/front-link.test.ts).
 */
export interface FrontLinkRpc {
  /** The API's public key set: what it serves at /.well-known/jwks.json (auth.ts publicJwks). */
  apiJwks(): Promise<{ keys: Array<JWK> }>
  /**
   * The Stack team ids the person is a member of now (StackServer.listUserTeams); `no_stack` when the API has no
   * Stack server key; `unread` when Stack did not answer the API (the API's own heal answers the same then).
   */
  stackUserTeams(stackUser: string): Promise<ReadonlyArray<string> | "no_stack" | "unread">
}

/**
 * What the front knows after asking the API over FRONT_LINK: `ready` it can answer as the API would; `unchecked`
 * the link itself failed, so the front cannot know the API's answer and forwards the whole request to it (front.ts).
 */
export type LinkOutcome = "ready" | "unchecked"

/** How long the front uses a key set before it asks the API again: a key the API dropped is refused within this. */
export const LINK_KEYS_MAX_AGE_MS = 60_000
/** A token no held key verifies asks the API again only once the held set is this old (a forged token cannot drive a read per request). */
export const LINK_KEYS_COOLDOWN_MS = 5_000

/** The API's keys could not be read and none were held: the token was never judged (auth.ts answers "unreachable"). */
export class LinkKeysUnreachable extends Error {
  constructor() {
    super("the API's public keys could not be read")
  }
}

/** Runs a verification with a key set (auth.ts installKeys). */
export type VerifyWith = <T>(verify: (keys: JWTVerifyGetKey) => Promise<T>) => Promise<T>

/**
 * Runs a verification with the API's keys; a key the held set does not have, or a signature it does not verify, asks
 * the API again once. `ready()`: `unchecked` when no key set is held and the API's could not be read (front.ts
 * forwards then, before any ticket is spent); once `ready`, a verification never throws LinkKeysUnreachable, since a
 * failed read keeps the held set.
 */
export type LinkedVerifier = VerifyWith & { readonly ready: () => Promise<LinkOutcome> }

/**
 * The API's public keys as the front holds them, per isolate: read over the link, reused for LINK_KEYS_MAX_AGE_MS,
 * read again sooner when a token names a key the set lacks or does not verify with it (a rotation, the same kid
 * included). A failed read keeps the last set (as auth.ts resilientKeys does for Stack's keys); with none it throws
 * LinkKeysUnreachable. Concurrent reads share one call.
 */
export const linkedVerifier = (link: Pick<FrontLinkRpc, "apiJwks">, now: () => number = () => Date.now()): LinkedVerifier => {
  let held: { readonly keys: JWTVerifyGetKey; readonly at: number } | undefined
  let reading: Promise<{ readonly keys: JWTVerifyGetKey; readonly at: number }> | undefined
  const read = () =>
    (reading ??= Promise.resolve()
      .then(() => link.apiJwks())
      .then((jwks) => (held = { keys: createLocalJWKSet(jwks), at: now() }))
      .finally(() => (reading = undefined)))
  const current = async () => {
    if (held && now() - held.at < LINK_KEYS_MAX_AGE_MS) return held
    try {
      return await read()
    } catch (e) {
      if (held) return held
      // The error's class only: a binding error names no token, but nothing here needs more.
      console.error(JSON.stringify({ msg: "api keys unreachable", code: "owner.unreachable", error: e instanceof Error ? e.name : typeof e }))
      throw new LinkKeysUnreachable()
    }
  }
  const verifyWith: VerifyWith = async (verify) => {
    const used = await current()
    try {
      return await verify(used.keys)
    } catch (e) {
      const keyFault = e instanceof errors.JWKSNoMatchingKey || e instanceof errors.JWSSignatureVerificationFailed
      if (!keyFault || now() - used.at < LINK_KEYS_COOLDOWN_MS) throw e
      const again = await read().catch(() => undefined)
      if (!again) throw e
      return verify(again.keys)
    }
  }
  const ready = (): Promise<LinkOutcome> => current().then(
    () => "ready" as const,
    () => "unchecked" as const
  )
  return Object.assign(verifyWith, { ready })
}

const verifiers = new Map<string, LinkedVerifier>()

/** One verifier per environment per isolate (a front serves one environment; the key is a safeguard). */
export const linkedVerifierFor = (environment: string, link: Pick<FrontLinkRpc, "apiJwks">): LinkedVerifier => {
  let v = verifiers.get(environment)
  if (!v) verifiers.set(environment, (v = linkedVerifier(link)))
  return v
}

/** The FRONT_LINK call of a Stack read failed: the API was not asked, so its answer is not known (stack-team-heal.ts answers `unchecked`). */
export class LinkUnchecked extends Error {
  constructor() {
    super("the API's Stack read could not be asked")
  }
}

/**
 * The Stack reads a heal makes (stack-team-heal.ts StackHealDeps.stack), answered by the API's Stack server. An API
 * without its Stack key lists no team, as a Worker without the key does itself (stackTeamsRead's empty map). Stack
 * not answering the API throws as Stack not answering does (the same `pending`); the link failing throws LinkUnchecked.
 */
export const linkedStack = (link: Pick<FrontLinkRpc, "stackUserTeams">) => ({
  listUserTeams: async (stackUser: string): Promise<ReadonlyArray<string>> => {
    const teams = await Promise.resolve()
      .then(() => link.stackUserTeams(stackUser))
      .catch((e: unknown) => {
        console.error(JSON.stringify({ msg: "api stack read unreachable", code: "owner.unreachable", error: e instanceof Error ? e.name : typeof e }))
        throw new LinkUnchecked()
      })
    if (teams === "unread") throw new Error("Stack did not answer the API")
    return teams === "no_stack" ? [] : teams
  }
})

/** Responses the front must not send (wire-entry.ts marks them): a link call failed on the way, so front.ts forwards the request to the API instead. */
const uncheckedResponses = new WeakSet<Response>()

/** Marks `response` as the outcome of a failed link call (an `unchecked` membership, team-select.ts). */
export const markUnchecked = (response: Response): Response => {
  uncheckedResponses.add(response)
  return response
}

/** Whether `response` came from a failed link call: the front forwards the request instead of answering it. */
export const isUnchecked = (response: Response): boolean => uncheckedResponses.has(response)

/** The subprotocol prefix of a wire ticket (wire-ticket.ts TICKET_PREFIX; repeated so this module imports no Worker code). */
const TICKET_PREFIX = "ticket."

/**
 * The request the front forwards to the API for an `unchecked` socket: unchanged, except that a ticket the front
 * already spent is replaced by `reissue`'s fresh one for the same principal and scope (the API spends that one as
 * if it were the first). Undefined when a ticket was spent and none could be issued.
 */
export const forwardedUnchecked = async (request: Request, reissue: () => Promise<string | undefined>): Promise<Request | undefined> => {
  const offered = request.headers.get("sec-websocket-protocol")
  const protocols = offered ? offered.split(",").map((p) => p.trim()).filter((p) => p !== "") : []
  if (!protocols.some((p) => p.startsWith(TICKET_PREFIX))) return request
  const ticket = await reissue()
  if (ticket === undefined) return undefined
  const headers = new Headers(request.headers)
  headers.set("sec-websocket-protocol", protocols.map((p) => (p.startsWith(TICKET_PREFIX) ? `${TICKET_PREFIX}${ticket}` : p)).join(", "))
  return new Request(request, { headers })
}
