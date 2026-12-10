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
  /** The Stack team ids the person is a member of now (StackServer.listUserTeams); `no_stack` when the API has no Stack server key. */
  stackUserTeams(stackUser: string): Promise<ReadonlyArray<string> | "no_stack">
}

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

/** Runs a verification with the API's keys; a key the held set does not have, or a signature it does not verify, asks the API again once. */
export type LinkedVerifier = <T>(verify: (keys: JWTVerifyGetKey) => Promise<T>) => Promise<T>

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
  return async (verify) => {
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
}

const verifiers = new Map<string, LinkedVerifier>()

/** One verifier per environment per isolate (a front serves one environment; the key is a safeguard). */
export const linkedVerifierFor = (environment: string, link: Pick<FrontLinkRpc, "apiJwks">): LinkedVerifier => {
  let v = verifiers.get(environment)
  if (!v) verifiers.set(environment, (v = linkedVerifier(link)))
  return v
}

/**
 * The Stack reads a heal makes (stack-team-heal.ts StackHealDeps.stack), answered by the API's Stack server. An API
 * without its Stack key lists no team, as a Worker without the key does itself (stackTeamsRead's empty map).
 */
export const linkedStack = (link: Pick<FrontLinkRpc, "stackUserTeams">) => ({
  listUserTeams: async (stackUser: string): Promise<ReadonlyArray<string>> => {
    const teams = await link.stackUserTeams(stackUser)
    return teams === "no_stack" ? [] : teams
  }
})
