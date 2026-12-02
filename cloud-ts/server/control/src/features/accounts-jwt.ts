// Verifies JWTs issued by an outside identity provider against its JWKS. WebCrypto only, so
// it runs unchanged on Bun and on a Worker. Used by the accounts feature.

export type JwtProvider = {
  issuer: string; // exact `iss`
  audience?: string; // required in `aud` when set
  jwksUrl?: string;
  jwks?: { keys: JsonWebKey[] }; // inline keys instead of a URL (tests, pinned keys)
  algs?: string[]; // default: ES256, RS256
  /** A claim that names the team the token is bound to (a token minted for one team). */
  teamClaim?: string;
};

export type JwtClaims = Record<string, unknown> & { iss: string; sub: string; exp: number };
export type Verified = { claims: JwtClaims; provider: JwtProvider };

type Jwk = JsonWebKey & { kid?: string };
type KeySet = { keys: Jwk[]; fetchedAt: number; imported: Map<string, CryptoKey> };

const ALGS: Record<string, { kty: string; import: EcKeyImportParams | RsaHashedImportParams; verify: AlgorithmIdentifier | EcdsaParams }> = {
  ES256: { kty: "EC", import: { name: "ECDSA", namedCurve: "P-256" }, verify: { name: "ECDSA", hash: "SHA-256" } },
  ES384: { kty: "EC", import: { name: "ECDSA", namedCurve: "P-384" }, verify: { name: "ECDSA", hash: "SHA-384" } },
  RS256: { kty: "RSA", import: { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, verify: { name: "RSASSA-PKCS1-v1_5" } },
};
const DEFAULT_ALGS = ["ES256", "RS256"];
const CLOCK_TOLERANCE_S = 60;
const JWKS_TTL_MS = 10 * 60_000;
const JWKS_MIN_REFETCH_MS = 30_000; // an unknown kid refetches at most this often

function b64url(s: string): Uint8Array<ArrayBuffer> {
  const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/"));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function json(part: string): Record<string, unknown> | null {
  try {
    const v = JSON.parse(new TextDecoder().decode(b64url(part))) as unknown;
    return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

/** Three base64url parts: worth trying as a JWT. */
export function looksLikeJwt(token: string) {
  return /^[\w-]+\.[\w-]+\.[\w-]+$/.test(token);
}

export class JwtVerifier {
  private sets = new Map<JwtProvider, KeySet>();
  // token -> result until it expires, so a busy client costs one signature check per token
  private cache = new Map<string, Verified>();

  constructor(
    readonly providers: JwtProvider[],
    private readonly fetchFn: typeof fetch = fetch,
    private readonly now: () => number = Date.now,
  ) {}

  /** The verified claims, or null for anything wrong (bad signature, issuer, audience, expiry, key). */
  async verify(token: string): Promise<Verified | null> {
    const hit = this.cache.get(token);
    if (hit) {
      if (hit.claims.exp * 1000 > this.now()) return hit;
      this.cache.delete(token);
    }
    const v = await this.verifyUncached(token).catch(() => null);
    if (v) {
      if (this.cache.size >= 2000) this.cache.clear();
      this.cache.set(token, v);
    }
    return v;
  }

  private async verifyUncached(token: string): Promise<Verified | null> {
    const [h, p, s] = token.split(".");
    if (!h || !p || !s) return null;
    const header = json(h);
    const claims = json(p);
    if (!header || !claims) return null;
    const provider = this.providers.find((x) => x.issuer === claims.iss);
    if (!provider) return null;
    const alg = String(header.alg);
    const spec = ALGS[alg];
    if (!spec || !(provider.algs ?? DEFAULT_ALGS).includes(alg)) return null; // never "none" or a shared-secret alg
    const key = await this.key(provider, typeof header.kid === "string" ? header.kid : undefined, alg);
    if (!key) return null;
    const ok = await crypto.subtle.verify(spec.verify, key, b64url(s), new TextEncoder().encode(`${h}.${p}`));
    if (!ok) return null;

    const nowS = this.now() / 1000;
    if (typeof claims.exp !== "number" || claims.exp + CLOCK_TOLERANCE_S < nowS) return null;
    if (typeof claims.nbf === "number" && claims.nbf - CLOCK_TOLERANCE_S > nowS) return null;
    if (typeof claims.sub !== "string" || !claims.sub) return null;
    if (provider.audience) {
      const aud = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
      if (!aud.includes(provider.audience)) return null;
    }
    return { claims: claims as JwtClaims, provider };
  }

  private async key(provider: JwtProvider, kid: string | undefined, alg: string): Promise<CryptoKey | null> {
    let set = await this.keySet(provider, false);
    let jwk = pick(set, kid, alg);
    if (!jwk && provider.jwksUrl && this.now() - set.fetchedAt > JWKS_MIN_REFETCH_MS) {
      set = await this.keySet(provider, true); // the provider rotated its keys
      jwk = pick(set, kid, alg);
    }
    if (!jwk) return null;
    const id = `${alg}:${jwk.kid ?? ""}`;
    let key = set.imported.get(id);
    if (!key) {
      const spec = ALGS[alg]!;
      // Only the public numbers: a JWK's own alg/use/key_ops must not widen what the key may do.
      const bare: JsonWebKey = spec.kty === "EC" ? { kty: "EC", crv: jwk.crv, x: jwk.x, y: jwk.y } : { kty: "RSA", n: jwk.n, e: jwk.e };
      key = await crypto.subtle.importKey("jwk", bare, spec.import, false, ["verify"]);
      set.imported.set(id, key);
    }
    return key;
  }

  private async keySet(provider: JwtProvider, force: boolean): Promise<KeySet> {
    const have = this.sets.get(provider);
    if (provider.jwks) {
      if (have) return have;
      const set = { keys: provider.jwks.keys as Jwk[], fetchedAt: this.now(), imported: new Map() };
      this.sets.set(provider, set);
      return set;
    }
    if (have && !force && this.now() - have.fetchedAt < JWKS_TTL_MS) return have;
    try {
      const r = await this.fetchFn(provider.jwksUrl!, { headers: { accept: "application/json" } });
      if (!r.ok) throw new Error(`jwks ${r.status}`);
      const body = (await r.json()) as { keys?: Jwk[] };
      if (!Array.isArray(body.keys)) throw new Error("jwks without keys");
      const set = { keys: body.keys, fetchedAt: this.now(), imported: new Map() };
      this.sets.set(provider, set);
      return set;
    } catch (e) {
      if (have) return have; // keep serving the last good keys through an outage
      throw e;
    }
  }
}

function pick(set: KeySet, kid: string | undefined, alg: string): Jwk | undefined {
  const kty = ALGS[alg]!.kty;
  const fits = (k: Jwk) => k.kty === kty && (!k.alg || k.alg === alg) && (!k.use || k.use === "sig");
  if (kid) return set.keys.find((k) => k.kid === kid && fits(k));
  const c = set.keys.filter(fits);
  return c.length === 1 ? c[0] : undefined; // without a kid, only an unambiguous key
}

/** Providers from env: CLOUD_TS_JWT_ISSUER (+ _JWKS_URL, _AUDIENCE, _TEAM_CLAIM), and/or CLOUD_TS_JWT_PROVIDERS (a JSON array). */
export function providersFromEnv(env: Record<string, string | undefined>): JwtProvider[] {
  const out: JwtProvider[] = [];
  if (env.CLOUD_TS_JWT_ISSUER && (env.CLOUD_TS_JWT_JWKS_URL || env.CLOUD_TS_JWT_JWKS)) {
    out.push({
      issuer: env.CLOUD_TS_JWT_ISSUER,
      audience: env.CLOUD_TS_JWT_AUDIENCE || undefined,
      jwksUrl: env.CLOUD_TS_JWT_JWKS_URL || undefined,
      jwks: env.CLOUD_TS_JWT_JWKS ? (JSON.parse(env.CLOUD_TS_JWT_JWKS) as { keys: JsonWebKey[] }) : undefined,
      algs: env.CLOUD_TS_JWT_ALGS?.split(",").map((s) => s.trim()).filter(Boolean),
      teamClaim: env.CLOUD_TS_JWT_TEAM_CLAIM || undefined,
    });
  }
  if (env.CLOUD_TS_JWT_PROVIDERS) {
    for (const p of JSON.parse(env.CLOUD_TS_JWT_PROVIDERS) as JwtProvider[]) {
      if (!p.issuer || (!p.jwksUrl && !p.jwks)) throw new Error("CLOUD_TS_JWT_PROVIDERS: each entry needs issuer and jwksUrl or jwks");
      out.push(p);
    }
  }
  return out;
}
