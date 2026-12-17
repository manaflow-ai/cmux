// Access tokens for the stand-in Stack Auth the fault proof (scripts/fault-proof) runs the Worker against.
// They are test tokens, as test/helpers.ts mints for the vitest suite: the Worker verifies Stack Auth's own access
// tokens, which Stack signs with ES256 (src/auth.ts carries that classical use on the classical-crypto allowlist until
// Stack offers a post-quantum form), so a stand-in has to sign the same way. Keys are made per run or read from a
// file the caller names, never printed.
import { exportJWK, generateKeyPair, importJWK, SignJWT } from "jose"

const ALG = "ES256"
const KID = "stack-test"
export const STAND_IN_PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895"

/** A throwaway signing key and the public JWK the Worker reads from STACK_TEST_JWKS. */
export const newStandInKey = async () => {
  const pair = await generateKeyPair(ALG, { extractable: true })
  return { privateKey: pair.privateKey, publicJwk: { ...(await exportJWK(pair.publicKey)), kid: KID, alg: ALG } }
}

/** The private half of a key a preview deploy was given (`--key FILE`). */
export const importStandInKey = (jwk) => importJWK(jwk, ALG)

/** A 30-minute access token for `sub`, as Stack issues for the project. */
export const standInToken = (privateKey, sub, project = STAND_IN_PROJECT) =>
  new SignJWT({})
    .setProtectedHeader({ alg: ALG, kid: KID })
    .setIssuer(`https://api.stack-auth.com/api/v1/projects/${project}`)
    .setAudience(project)
    .setSubject(sub)
    .setIssuedAt()
    .setExpirationTime("30m")
    .sign(privateKey)
