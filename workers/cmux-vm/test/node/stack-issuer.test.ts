import { Effect, Redacted } from "effect";
import { SignJWT, createLocalJWKSet, exportJWK, generateKeyPair } from "jose";
import { describe, expect, it } from "vitest";
import { makeStackSessionVerifier } from "../../src/auth/credentials.ts";

const PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895";

describe("Stack session issuer", () => {
  it("accepts both names of Stack's hosted API for the project, and no other host or project", async () => {
    const { publicKey, privateKey } = await generateKeyPair("ES256");
    const getKey = createLocalJWKSet({ keys: [{ ...(await exportJWK(publicKey)), kid: "k1", alg: "ES256" }] });
    const accepts = async (apiUrl: string, issuer: string): Promise<boolean> => {
      const token = await new SignJWT({})
        .setProtectedHeader({ alg: "ES256", kid: "k1" })
        .setIssuer(issuer)
        .setAudience(PROJECT)
        .setSubject("user_amy")
        .setIssuedAt()
        .setExpirationTime("10m")
        .sign(privateKey);
      const verifier = makeStackSessionVerifier({ apiUrl, projectId: PROJECT, getKey });
      return (await Effect.runPromise(Effect.either(verifier.verify(Redacted.make(token), new Date()))))._tag === "Right";
    };
    const hosted = "https://api.stack-auth.com";
    expect(await accepts(hosted, `${hosted}/api/v1/projects/${PROJECT}`)).toBe(true);
    expect(await accepts(hosted, `https://api.hexclave.com/api/v1/projects/${PROJECT}`)).toBe(true);
    expect(await accepts(hosted, `https://api.hexclave.com.evil.example/api/v1/projects/${PROJECT}`)).toBe(false);
    expect(await accepts(hosted, "https://api.hexclave.com/api/v1/projects/other")).toBe(false);
    // Another Stack server has only its own name.
    expect(await accepts("https://stack.test", `https://api.hexclave.com/api/v1/projects/${PROJECT}`)).toBe(false);
  });
});
