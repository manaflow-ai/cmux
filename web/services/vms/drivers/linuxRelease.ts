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
export const LINUX_RELEASE_PQ_PARTNERS: readonly (readonly [string, string, string, boolean])[] = [
  [
    "e5d7bbcacc70703d",
    "09a7c4b112228a78",
    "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",
    false,
  ],
];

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
  const digest = createHash("sha256").update(raw).digest("hex").slice(0, 16);
  if (!ctEq(digest, id)) {
    throw new Error(`Ed25519 key id ${id} does not match its public key digest`);
  }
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

type EnvelopeEntry = { keyId: string; alg: unknown; sig: string };

/** The envelope's payload bytes and signature entries, checked for shape (not yet for any signature). */
function readLinuxReleaseEnvelope(body: string | Uint8Array): { payload: Buffer; entries: EnvelopeEntry[] } {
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
  return { payload, entries: envelopeEntries(envelope.signatures) };
}

function envelopeEntries(signatures: readonly unknown[]): EnvelopeEntry[] {
  const entries: EnvelopeEntry[] = [];
  const seenKeyIds = new Set<string>();
  for (const rawEntry of signatures) {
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
  return entries;
}

/**
 * Every present ML-DSA-87 signature matching an active partner must verify (fail closed, no fall-through). Returns
 * the classical key ids whose partner signature verified.
 */
function verifyPqPartnerEntries(
  entries: readonly EnvelopeEntry[],
  payload: Buffer,
  activePartners: readonly LinuxReleasePqPartner[],
): Set<string> {
  const verifiedPqClassical = new Set<string>();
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
  return verifiedPqClassical;
}

/** The trusted classical key ids whose Ed25519 signature verifies; a bad entry is skipped, not fatal. */
function verifyClassicalEntries(
  entries: readonly EnvelopeEntry[],
  payload: Buffer,
  keys: readonly LinuxReleaseKey[],
): string[] {
  const verifiedClassical: string[] = [];
  for (const entry of entries) {
    if (entry.alg !== undefined && entry.alg !== null) continue;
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
  return verifiedClassical;
}

/** The payload bytes, when a `keys` signature covers them (cmux-signed-envelope `open`). */
export function openLinuxReleaseEnvelope(
  body: string | Uint8Array,
  keys: readonly LinuxReleaseKey[],
  partners: readonly LinuxReleasePqPartner[] = linuxReleaseTrustedPqPartners(),
): Buffer {
  const { payload, entries } = readLinuxReleaseEnvelope(body);
  // Filter partners to those belonging to this call's trusted keyring.
  const activePartners = partners.filter((partner) => keys.some((k) => ctEq(k.id, partner.classicalId)));
  const verifiedPqClassical = verifyPqPartnerEntries(entries, payload, activePartners);
  const verifiedClassical = verifyClassicalEntries(entries, payload, keys);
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
