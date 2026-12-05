import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

// An environment's values at rest: each variable and the git token is sealed on its own with
// AES-256-GCM under the deployment's environment keyring, and the AAD binds the ciphertext to its
// team, environment and name, so a sealed value copied to another record or name does not open.
// Plaintext lives only in memory: when a build or a session start reads the record, and on the way
// to the machine (where it is the harness process's environment, never a file).
//
// The keyring is `CLOUD_TS_ENV_KEK`: `{"current":"k1","keys":{"k1":"<base64 of 32 bytes>"}}` (the
// same shape as cmux-platform's ENVIRONMENT_SECRETS_KEK). New seals use `current`; a sealed value
// keeps its key id, so an older key still opens it after a rotation until that key is removed.
// A deployment sets it as a secret. A control plane on one computer with none set keeps a generated
// keyring beside its database, readable by its owner only (`localKeyring`).
//
// Nothing here logs or throws a value or a key.

export const KEK_ENV = "CLOUD_TS_ENV_KEK";
const PREFIX = "sealed:v1";
const KEY_BYTES = 32;
const NONCE_BYTES = 12;
const TAG_BYTES = 16;

export type Keyring = { current: string; keys: ReadonlyMap<string, Buffer> };

/** Why the keyring is unusable. The message never echoes the secret's contents. */
export class KeyringError extends Error {}

export function parseKeyring(json: string): Keyring {
  let raw: unknown;
  try {
    raw = JSON.parse(json);
  } catch {
    throw new KeyringError(`${KEK_ENV} is not JSON`);
  }
  const o = raw as { current?: unknown; keys?: unknown };
  if (typeof o?.current !== "string" || !o.keys || typeof o.keys !== "object") throw new KeyringError(`${KEK_ENV} needs "current" and "keys"`);
  const keys = new Map<string, Buffer>();
  for (const [id, b64] of Object.entries(o.keys as Record<string, unknown>)) {
    const key = typeof b64 === "string" ? Buffer.from(b64, "base64") : Buffer.alloc(0);
    if (key.length !== KEY_BYTES || id.includes(":")) throw new KeyringError(`${KEK_ENV} key ${JSON.stringify(id)} must be 32 bytes of base64 under an id without ":"`);
    keys.set(id, key);
  }
  if (!keys.has(o.current)) throw new KeyringError(`${KEK_ENV} has no key named by "current"`);
  return { current: o.current, keys };
}

/**
 * The keyring of a control plane on one computer with no `CLOUD_TS_ENV_KEK`: made once in
 * `dataDir/env-kek.json` (mode 0600) and read from there after. A deployment sets the secret instead.
 */
export function localKeyring(dataDir: string): string {
  const file = join(dataDir, "env-kek.json");
  if (!existsSync(file)) {
    const json = JSON.stringify({ current: "local1", keys: { local1: randomBytes(KEY_BYTES).toString("base64") } });
    writeFileSync(file, json, { mode: 0o600, flag: "wx" });
  }
  chmodSync(file, 0o600);
  return readFileSync(file, "utf8");
}

/** The AAD of one value: its team, environment and name (`gitToken` has its own name). */
const aad = (team: string | null, env: string, name: string) => Buffer.from(`cloud-ts-environment/v1|${JSON.stringify([team, env, name])}`);

export const isSealed = (v: string) => v.startsWith(`${PREFIX}:`);

export class Sealer {
  constructor(private readonly ring: Keyring) {}

  static fromEnv(env: Record<string, string | undefined>): Sealer {
    const json = env[KEK_ENV];
    if (!json) throw new KeyringError(`${KEK_ENV} is not set: environment values cannot be stored`);
    return new Sealer(parseKeyring(json));
  }

  seal(team: string | null, env: string, name: string, value: string): string {
    const nonce = randomBytes(NONCE_BYTES);
    const c = createCipheriv("aes-256-gcm", this.ring.keys.get(this.ring.current)!, nonce);
    c.setAAD(aad(team, env, name));
    const ct = Buffer.concat([c.update(value, "utf8"), c.final(), c.getAuthTag()]);
    return `${PREFIX}:${this.ring.current}:${nonce.toString("base64")}:${ct.toString("base64")}`;
  }

  open(team: string | null, env: string, name: string, sealed: string): string {
    const [p, v, kid, n, body] = sealed.split(":");
    const key = kid === undefined ? undefined : this.ring.keys.get(kid);
    if (`${p}:${v}` !== PREFIX || !key || !n || !body) throw new KeyringError(`the value of ${name} cannot be opened with this keyring`);
    const ct = Buffer.from(body, "base64");
    try {
      const d = createDecipheriv("aes-256-gcm", key, Buffer.from(n, "base64"));
      d.setAAD(aad(team, env, name));
      d.setAuthTag(ct.subarray(ct.length - TAG_BYTES));
      return Buffer.concat([d.update(ct.subarray(0, ct.length - TAG_BYTES)), d.final()]).toString("utf8");
    } catch {
      throw new KeyringError(`the value of ${name} cannot be opened with this keyring`);
    }
  }
}

/**
 * Removes values from text before it is kept (a build's log): each value of at least 4 characters
 * becomes `[redacted]`. Text comes in chunks, and a value may straddle two, so the end of each chunk
 * that could still begin a value is held back until the next chunk or `flush`.
 */
export class Redactor {
  private readonly values: string[];
  private readonly hold: number;
  private carry = "";

  constructor(values: Iterable<string>) {
    this.values = [...new Set([...values].filter((v) => v.length >= 4))].sort((a, b) => b.length - a.length);
    this.hold = Math.max(0, ...this.values.map((v) => v.length - 1));
  }

  private scrub(s: string) {
    for (const v of this.values) s = s.split(v).join("[redacted]");
    return s;
  }

  push(chunk: string): string {
    if (!this.values.length) return chunk;
    const s = this.scrub(this.carry + chunk);
    // Hold back only a tail that is a prefix of some value: anything else can be written now.
    let keep = 0;
    for (let k = Math.min(this.hold, s.length); k > 0; k--) {
      const tail = s.slice(s.length - k);
      if (this.values.some((v) => v.startsWith(tail))) {
        keep = k;
        break;
      }
    }
    this.carry = s.slice(s.length - keep);
    return s.slice(0, s.length - keep);
  }

  flush(): string {
    const s = this.carry;
    this.carry = "";
    return s;
  }
}
