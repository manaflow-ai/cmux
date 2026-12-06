// The signed Linux release file (cmuxterm-hq docs/design/linux-signed-packages.md section 2),
// read the way cmux-tui's `cmux-signed-envelope` crate reads it (linux_release.rs): the
// envelope `{"schema":1,"payload":"<base64>","signatures":[{"key_id","sig"}]}`, Ed25519 over
// the exact payload bytes, opened with keys compiled in here before any field is read. The
// Cloud image bake (path C) takes the build it installs from this file, never from the
// unsigned `manifest.json`.
//
// A file is held to the place it was read from: `<commit>/release.json` must name that
// commit, `tree/<key>/release.json` that tree, `channels/linux-<channel>.json` that channel
// (and must not have expired); and a binary's URL must be exactly `<prefix><name>-<target>`
// under the file's own prefix (`cmux-tui/<commit>/`, or `cmux-tui/tree/<tree_key>/` when the
// payload names its tree), so a payload cannot send the bake to another host or build.

import { createHash, createPublicKey, timingSafeEqual, verify as verifySignature, type KeyObject } from "node:crypto";

export const LINUX_RELEASE_PURPOSE = "cmux-linux-release";
export const LINUX_RELEASE_FILES_PREFIX = "https://files.cmux.com/cmux-tui/";
/** A cmux-tui build is about 160 MB; nothing a release names is near this. */
export const LINUX_RELEASE_MAX_FILE_BYTES = 512 * 1024 * 1024;
/** A release file is a few kilobytes. */
export const LINUX_RELEASE_MAX_BYTES = 256 * 1024;
const MAX_SIGNATURES = 32;
const ED25519_SIG_LEN = 64;
const ML_DSA_87_ALG = "ml-dsa-87";
const ML_DSA_87_RAW_LEN = 2592;
const ML_DSA_87_SIG_LEN = 4627;

/**
 * The keys a Linux release file may be signed with: `[id, base64 raw Ed25519 key]`. Phase 1
 * of the design signs with the web update key, so this list equals
 * Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json and
 * cmux-tui's `linux_release::KEYS` (tests/vm-linux-release.test.ts and
 * cmux-tui/scripts/linux-release-verify-gen.py --check keep them equal). To
 * rotate, add the next key here and deploy it before CI signs with it.
 */
export const LINUX_RELEASE_KEYS: readonly (readonly [string, string])[] = [
  ["e5d7bbcacc70703d", "uroy2ajE6JWnMjkx3FNdn88SJN4DCMfLpqZjkwx45WY="],
];

/**
 * The ML-DSA-87 post-quantum partners of [`LINUX_RELEASE_KEYS`]:
 * `[classicalId, pqId, base64 raw 2592-byte ML-DSA-87 public key, required]`.
 * Kept in lockstep with `web-update-keys.json` and `cmux-signed-envelope/src/hybrid.rs`.
 */
export const LINUX_RELEASE_PQ_PARTNERS: readonly (readonly [string, string, string, boolean])[] = [];

export type LinuxReleaseKey = { readonly id: string; readonly key: KeyObject };
export type LinuxReleasePqPartner = {
  readonly classicalId: string;
  readonly id: string;
  readonly key: KeyObject;
  readonly required: boolean;
};

// DER SubjectPublicKeyInfo header of an Ed25519 key (RFC 8410); the raw 32 bytes follow it.
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
// DER SubjectPublicKeyInfo header of an ML-DSA-87 key (FIPS 204, OID 2.16.840.1.101.3.4.3.19); 2592 bytes follow.
const ML_DSA_87_SPKI_PREFIX = Buffer.from("30820a32300b060960864801650304031303820a2100", "hex");

function ctEq(left: string, right: string): boolean {
  const a = Buffer.from(left, "utf8");
  const b = Buffer.from(right, "utf8");
  return a.length === b.length && timingSafeEqual(a, b);
}

function strictBase64Decode(text: string): Buffer | null {
  if (!text || text.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(text)) return null;
  const decoded = Buffer.from(text, "base64");
  return decoded.toString("base64") === text ? decoded : null;
}

/** A raw 32-byte Ed25519 public key as a node:crypto key. */
export function linuxReleaseKey(id: string, raw: Uint8Array): LinuxReleaseKey {
  if (raw.length !== 32) throw new Error(`key ${id} is not a 32-byte Ed25519 key`);
  return { id, key: createPublicKey({ key: Buffer.concat([ED25519_SPKI_PREFIX, raw]), format: "der", type: "spki" }) };
}

/** A raw 2592-byte ML-DSA-87 public key paired with `classicalId`. */
export function linuxReleasePqPartner(
  classicalId: string,
  id: string,
  raw: Uint8Array,
  required: boolean,
): LinuxReleasePqPartner {
  if (raw.length !== ML_DSA_87_RAW_LEN) {
    throw new Error(`ML-DSA-87 key ${id} is ${raw.length} bytes, not ${ML_DSA_87_RAW_LEN}`);
  }
  const digest = createHash("sha256").update(raw).digest("hex").slice(0, 16);
  if (!ctEq(digest, id)) {
    throw new Error(`ML-DSA-87 key id ${id} does not match its public key digest`);
  }
  return {
    classicalId,
    id,
    key: createPublicKey({ key: Buffer.concat([ML_DSA_87_SPKI_PREFIX, raw]), format: "der", type: "spki" }),
    required,
  };
}

/** [`LINUX_RELEASE_KEYS`], decoded. */
export function linuxReleaseTrustedKeys(): LinuxReleaseKey[] {
  return LINUX_RELEASE_KEYS.map(([id, b64]) => linuxReleaseKey(id, Buffer.from(b64, "base64")));
}

/** [`LINUX_RELEASE_PQ_PARTNERS`], decoded. */
export function linuxReleaseTrustedPqPartners(): LinuxReleasePqPartner[] {
  return LINUX_RELEASE_PQ_PARTNERS.map(([classicalId, id, b64, required]) => {
    const raw = strictBase64Decode(b64);
    if (!raw) throw new Error(`ML-DSA-87 partner ${id} is not canonical base64`);
    return linuxReleasePqPartner(classicalId, id, raw, required);
  });
}

/** Where a release file was read from, and so what it must name. */
export type LinuxReleasePlace =
  /** `cmux-tui/<commit>/release.json`: the build's own file, or (phase 1b) a signed alias of its tree. */
  | { readonly commit: string }
  /** `cmux-tui/tree/<key>/release.json`: the tree's own file. */
  | { readonly tree: string }
  /** `cmux-tui/channels/linux-<channel>.json`: the channel's moving pointer. */
  | { readonly channel: string; readonly now?: Date };

export type LinuxReleaseFile = { readonly url: string; readonly sha256: string; readonly size: number };

export type LinuxRelease = {
  /** The commit that built it (for a tree's file, the commit that published the tree). */
  readonly commit: string;
  readonly treeKey: string | null;
  readonly version: string;
  /**
   * File `name` (`cmux-tui`, `cmux-tui-hook`, …) for Rust `target`, checked: its URL is
   * exactly `<prefix><name>-<target>`, its sha256 lowercase hex and its size in range. Null
   * when the release does not list it; a listed file that fails a check throws.
   */
  file(target: string, name: string): LinuxReleaseFile | null;
};

const HEX40 = /^[0-9a-f]{40}$/;
const HEX64 = /^[0-9a-f]{64}$/;

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
}

/** The payload bytes, when a `keys` signature covers them (cmux-signed-envelope `open`). */
export function openLinuxReleaseEnvelope(
  body: string | Uint8Array,
  keys: readonly LinuxReleaseKey[],
  partners: readonly LinuxReleasePqPartner[] = linuxReleaseTrustedPqPartners(),
): Buffer {
  const length = typeof body === "string" ? Buffer.byteLength(body) : body.length;
  if (length > LINUX_RELEASE_MAX_BYTES) throw new Error(`the release file is ${length} bytes, over the limit`);
  const text = typeof body === "string" ? body : Buffer.from(body).toString("utf8");
  let envelope: Record<string, unknown> | null;
  try {
    envelope = record(JSON.parse(text));
  } catch {
    envelope = null;
  }
  if (!envelope || typeof envelope.payload !== "string" || !Array.isArray(envelope.signatures)) {
    throw new Error("the release file is not an envelope");
  }
  if (envelope.schema !== 1) throw new Error(`unknown envelope schema ${String(envelope.schema)}`);
  if (envelope.signatures.length > MAX_SIGNATURES) {
    throw new Error(`the release envelope carries ${envelope.signatures.length} signatures, over ${MAX_SIGNATURES}`);
  }
  const payload = strictBase64Decode(envelope.payload);
  if (!payload) throw new Error("the release payload is not canonical base64");

  const entries: { keyId: string; alg: unknown; sig: string }[] = [];
  const seenKeyIds = new Set<string>();
  for (const rawEntry of envelope.signatures) {
    const signature = record(rawEntry);
    if (!signature || typeof signature.key_id !== "string" || typeof signature.sig !== "string") {
      throw new Error("the release envelope contains a malformed signature entry");
    }
    if (seenKeyIds.has(signature.key_id)) {
      throw new Error(`duplicate signature entry for key ${signature.key_id}`);
    }
    seenKeyIds.add(signature.key_id);
    entries.push({ keyId: signature.key_id, alg: signature.alg, sig: signature.sig });
  }

  // Filter partners to those belonging to this call's trusted keyring.
  const activePartners = partners.filter((partner) => keys.some((k) => ctEq(k.id, partner.classicalId)));
  const verifiedPqClassical = new Set<string>();
  // Upfront pass: every present ML-DSA-87 signature matching any active partner must verify (fail closed, no fall-through).
  for (const entry of entries) {
    const partner = activePartners.find((candidate) => ctEq(candidate.id, entry.keyId));
    if (!partner) continue;
    if (entry.alg !== ML_DSA_87_ALG) {
      throw new Error(`ML-DSA-87 partner ${partner.id} signature has wrong alg ${String(entry.alg)}`);
    }
    const sigBytes = strictBase64Decode(entry.sig);
    if (!sigBytes || sigBytes.length !== ML_DSA_87_SIG_LEN) {
      throw new Error(`ML-DSA-87 signature for ${partner.id} has invalid encoding or length`);
    }
    let ok = false;
    try {
      ok = verifySignature(null, payload, partner.key, sigBytes);
    } catch {
      ok = false;
    }
    if (!ok) {
      throw new Error(`ML-DSA-87 signature for ${partner.id} did not verify`);
    }
    verifiedPqClassical.add(partner.classicalId);
  }

  const verifiedClassical: string[] = [];
  for (const entry of entries) {
    if (entry.alg !== undefined) continue;
    const key = keys.find((candidate) => ctEq(candidate.id, entry.keyId));
    if (!key) continue;
    const sigBytes = strictBase64Decode(entry.sig);
    if (!sigBytes || sigBytes.length !== ED25519_SIG_LEN) continue;
    try {
      if (verifySignature(null, payload, key.key, sigBytes)) {
        verifiedClassical.push(key.id);
      }
    } catch {
      // Verification failure; keep checking remaining entries.
    }
  }
  if (verifiedClassical.length === 0) throw new Error("no valid signature by a trusted key");

  // Trust-domain-wide requirement: if any partner in this keyring is required, no classical-only key may open the file.
  const anyRequired = activePartners.some((partner) => partner.required);
  if (anyRequired && !verifiedClassical.some((id) => verifiedPqClassical.has(id))) {
    throw new Error("a required ML-DSA-87 post-quantum signature is missing");
  }
  return payload;
}

function parsePayload(
  body: string | Uint8Array,
  keys: readonly LinuxReleaseKey[],
  partners: readonly LinuxReleasePqPartner[],
): Record<string, unknown> {
  const length = typeof body === "string" ? Buffer.byteLength(body) : body.length;
  if (length > LINUX_RELEASE_MAX_BYTES) throw new Error(`the release file is ${length} bytes, over the limit`);
  const bytes = openLinuxReleaseEnvelope(body, keys, partners);
  let payload: Record<string, unknown> | null = null;
  try {
    payload = record(JSON.parse(bytes.toString("utf8")));
  } catch {
    payload = null;
  }
  if (!payload) throw new Error("the release payload does not parse");
  if (payload.schema !== 1) throw new Error(`unknown release payload schema ${String(payload.schema)}`);
  if (payload.purpose !== LINUX_RELEASE_PURPOSE) {
    throw new Error(`the payload is a ${String(payload.purpose)} file, not a Linux release`);
  }
  return payload;
}

function treeKeyOf(payload: Record<string, unknown>): string | null {
  const treeKey = payload.tree_key;
  if (treeKey === undefined || treeKey === null) return null;
  if (typeof treeKey !== "string" || !HEX40.test(treeKey)) throw new Error("the release names a malformed tree key");
  return treeKey;
}

/** Throws unless the payload is the file of `place`. */
function checkPlace(payload: Record<string, unknown>, commit: string, treeKey: string | null, place: LinuxReleasePlace): void {
  if ("commit" in place) {
    if (commit !== place.commit) throw new Error(`the release file of ${place.commit} is for commit ${commit}`);
    return;
  }
  if ("tree" in place) {
    if (treeKey !== place.tree) throw new Error(`the release file of tree ${place.tree} is not that tree's`);
    return;
  }
  if (payload.channel !== place.channel) {
    throw new Error(`the ${place.channel} channel file is for channel ${String(payload.channel)}`);
  }
  const now = Math.floor((place.now ?? new Date()).getTime() / 1000);
  if (typeof payload.expires_at !== "number" || payload.expires_at <= now) {
    throw new Error(`the ${place.channel} channel file has expired`);
  }
}

function checkedFile(entry: Record<string, unknown>, url: string, label: string): LinuxReleaseFile {
  if (entry.url !== url) throw new Error(`${label}: the url is not ${url}`);
  if (typeof entry.sha256 !== "string" || !HEX64.test(entry.sha256)) throw new Error(`${label}: the sha256 is not a sha256`);
  const size = entry.size;
  if (typeof size !== "number" || !Number.isSafeInteger(size) || size <= 0 || size > LINUX_RELEASE_MAX_FILE_BYTES) {
    throw new Error(`${label}: size ${String(size)} is out of range`);
  }
  return { url, sha256: entry.sha256, size };
}

/** The release in `body`, read from `place`, when a `keys` signature covers it and it is a Linux release file of that place; throws why not. */
export function verifyLinuxRelease(
  body: string | Uint8Array,
  place: LinuxReleasePlace,
  keys: readonly LinuxReleaseKey[] = linuxReleaseTrustedKeys(),
  partners: readonly LinuxReleasePqPartner[] = linuxReleaseTrustedPqPartners(),
): LinuxRelease {
  const payload = parsePayload(body, keys, partners);
  const commit = typeof payload.commit === "string" ? payload.commit : "";
  if (!HEX40.test(commit)) throw new Error("the release names no commit");
  const treeKey = treeKeyOf(payload);
  const targets = record(payload.targets);
  if (!targets) throw new Error("the release lists no targets");
  checkPlace(payload, commit, treeKey, place);
  // A file that names its tree serves the tree's URLs; else the commit's own.
  const prefix = treeKey ? `${LINUX_RELEASE_FILES_PREFIX}tree/${treeKey}/` : `${LINUX_RELEASE_FILES_PREFIX}${commit}/`;
  return {
    commit,
    treeKey,
    version: typeof payload.version === "string" ? payload.version : "",
    file(target, name) {
      const entry = record(record(targets[target])?.[name]);
      return entry ? checkedFile(entry, `${prefix}${name}-${target}`, `${name}-${target}`) : null;
    },
  };
}
