import { expect, test } from "bun:test";
import { randomBytes } from "node:crypto";
import { KeyringError, Redactor, Sealer, parseKeyring } from "../server/control/src/features/env-sealing.ts";

const key = () => randomBytes(32).toString("base64");
const ring = (current: string, keys: Record<string, string>) => JSON.stringify({ current, keys });

test("a sealed value opens only for its own team, environment and name", () => {
  const s = Sealer.fromEnv({ CLOUD_TS_ENV_KEK: ring("k1", { k1: key() }) });
  const sealed = s.seal("team_a", "env_1", "API_URL", "https://example.test");
  expect(sealed).not.toContain("example");
  expect(s.open("team_a", "env_1", "API_URL", sealed)).toBe("https://example.test");
  expect(() => s.open("team_b", "env_1", "API_URL", sealed)).toThrow(KeyringError);
  expect(() => s.open("team_a", "env_2", "API_URL", sealed)).toThrow(KeyringError);
  expect(() => s.open("team_a", "env_1", "OTHER", sealed)).toThrow(KeyringError);
  // Each seal has its own nonce.
  expect(s.seal("team_a", "env_1", "API_URL", "https://example.test")).not.toBe(sealed);
});

test("after a rotation the old key still opens what it sealed; new seals use the new key", () => {
  const k1 = key();
  const before = Sealer.fromEnv({ CLOUD_TS_ENV_KEK: ring("k1", { k1 }) });
  const old = before.seal(null, "env_1", "X", "v");
  const after = Sealer.fromEnv({ CLOUD_TS_ENV_KEK: ring("k2", { k1, k2: key() }) });
  expect(after.open(null, "env_1", "X", old)).toBe("v");
  expect(after.seal(null, "env_1", "X", "v").startsWith("sealed:v1:k2:")).toBe(true);
  // With k1 removed, its values no longer open.
  const removed = Sealer.fromEnv({ CLOUD_TS_ENV_KEK: ring("k2", { k2: key() }) });
  expect(() => removed.open(null, "env_1", "X", old)).toThrow(KeyringError);
});

test("a bad keyring is refused without echoing it", () => {
  expect(() => Sealer.fromEnv({})).toThrow("CLOUD_TS_ENV_KEK is not set");
  for (const bad of ["{", ring("k9", { k1: key() }), ring("k1", { k1: "c2hvcnQ=" })]) {
    try {
      parseKeyring(bad);
      throw new Error("accepted");
    } catch (e) {
      expect(e).toBeInstanceOf(KeyringError);
      expect((e as Error).message).not.toContain("c2hvcnQ");
    }
  }
});

test("the redactor removes values, also when one straddles two chunks", () => {
  const r = new Redactor(["s3cr3t-token", "abc"]);
  let out = r.push("token is s3cr");
  out += r.push("3t-token, done\n");
  out += r.flush();
  expect(out).toBe("token is [redacted], done\n");
  // Values shorter than 4 characters are left alone (they would blank common words).
  const short = new Redactor(["abc"]);
  expect(short.push("abc") + short.flush()).toBe("abc");
  // Text that only looks like a value's start is written in the end.
  const r2 = new Redactor(["s3cr3t-token"]);
  expect(r2.push("s3cr") + r2.flush()).toBe("s3cr");
});
