#!/usr/bin/env python3
"""Make, sign and check the signed pointer of a cmux-next web update channel (plans/cmux-next/web-ota.md).

A channel pointer (`cmux-next-web/ota/<channel>.json` on files.cmux.com) names the web bundle
archive the app should serve for that channel. It is an envelope around exact payload bytes, so
nothing is canonicalized twice:

  {"schema": 1, "payload": "<base64 payload JSON>", "signatures": [{"key_id": "...", "sig": "<base64>"}]}

The payload is compact JSON with sorted keys: schema, channel, key (web-bundle-key.py --source),
archive, sha256, size and outputs (from the key's published manifest.json), abi (webviews/src/web-abi.json),
commit and committed_at (the commit that published it, unix seconds) and published_at. The app
verifies a signature against Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json
before it reads any payload field, and refuses a payload older than the last one it took.

The same envelope and keys sign other files, told apart by the payload's `purpose` (web pointers
have none): the Cloud machine channel (`cmux-cloud-machine-update`, scripts/ci/cmux-machine-channel.py)
and the Linux release files (`cmux-linux-release`: cmux-tui/<commit>/release.json and
cmux-tui/channels/linux-<channel>.json). `verify --purpose` refuses a payload of any other purpose, and
for a Linux release file checks its shape: the version, every URL under
https://files.cmux.com/cmux-tui/<commit>/ (or, for a file that names a `tree_key`,
https://files.cmux.com/cmux-tui/tree/<tree_key>/: the tree's own release.json, a shared-tree commit's
alias of it, and a channel pointer at a tree), and `expires_at`. Every Linux release payload carries
`expires_at`, but only a channel pointer is held to it: the per-commit release.json is reached by an
explicit version and stays valid (`--allow-expired`).

Usage:
  web-ota-pointer.py payload --manifest M --abi-file F --channel C --commit SHA --committed-at T --out P [--cas CAS]
      --cas: cas-publish's {"manifest", "pack"}; the payload gains "cas": {prefix, manifest, pack}
  web-ota-pointer.py sign --payload P --key PEM [--extra-key PEM2]... [--pq-key PQPEM] --keys KEYS --out POINTER
      --extra-key: a rotation's next key; signs too when KEYS lists it, else skipped with a warning
      --pq-key (else $CMUX_PQ_SIGNING_KEY, the PEM text): the ML-DSA-87 partner of the ed25519 key, when KEYS
      names it (`ml_dsa_87` on the key's entry); a partner marked `required` signs nothing without it
  web-ota-pointer.py verify --pointer POINTER --keys KEYS [--channel C] [--purpose P [--allow-expired]]
      print the payload
  web-ota-pointer.py newer --pointer NEW --keys KEYS [--current CURRENT]  exit 0 when NEW moves forward
      [--tree-key K --current-tree-key K2]  exit 3 (keep) when K == K2: the same source tree
  web-ota-pointer.py same-build --pointer NEW --current CURRENT --keys KEYS
      exit 0 when CURRENT is a signed file of the same build (all but published_at and expires_at, and
      for a Linux release file sequence, version and the deb and rpm entries, equal), 1 otherwise: a write-once file someone
      published with other contents
      [--same-tree]  also ignore commit and committed_at, and require the same tree_key: the write-once
      tree/<key>/release.json, which any commit of the tree may find already written
  web-ota-pointer.py sequence --pointer CURRENT --keys KEYS --channel C
      print the Linux release file's sequence (the stamp in its version for a phase-1 file), 0 when none
      verifies; newer refuses a Linux release pointer that would not raise it

A keys file entry may name the key's ML-DSA-87 (FIPS 204) partner: {"id", "ed25519", "ml_dsa_87": {"id", "key",
"required"}}. Then `sign` adds {"key_id", "alg": "ml-dsa-87", "sig"} beside the ed25519 signature, and `verify`
holds the file to the Rust reader's rules (cmux-tui/crates/cmux-signed-envelope/src/hybrid.rs): a present
ML-DSA-87 signature must check, and a required partner's must be present. ML-DSA needs OpenSSL 3.5 or newer.

Signing and verifying run openssl 3.0 or newer (`pkeyutl -rawin` with ed25519): $CMUX_OPENSSL when set,
else the first OpenSSL 3 `openssl` on PATH, else Homebrew's keg-only openssl@3. A Mac's /usr/bin/openssl is
LibreSSL, which reads no ed25519 key; taking it signed nothing and refused every pointer.
"""
import argparse
import base64
import functools
import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import tempfile
import time

SCHEMA = 1
MAX_SIGNATURES = 32
MAX_SIG_B64_LEN = 8192
ED25519_SIG_LEN = 64
# Homebrew's openssl@3 is keg-only (not on PATH), at one of these on a Mac.
OPENSSL3_KEGS = ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl")
CHANNELS = ("every-merge", "nightly")
# The SubjectPublicKeyInfo DER prefix of an ed25519 key; the raw 32 bytes follow.
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")
# The SubjectPublicKeyInfo DER prefix of an ML-DSA-87 key (OID 2.16.840.1.101.3.4.3.19); the raw 2592 bytes follow.
ML_DSA_87_SPKI_PREFIX = bytes.fromhex("30820a32300b060960864801650304031303820a2100")
ML_DSA_87 = "ml-dsa-87"
ML_DSA_87_KEY_LEN = 2592
ML_DSA_87_SIG_LEN = 4627
# The exit status of "nothing to publish" (`newer`: the published pointer is current; `payload`: the
# manifest predates `outputs`), apart from 1 for an error.
SKIP = 3
# The Linux release files (scripts/ci/cmux-machine-channel.py payload --purpose linux-release).
LINUX_RELEASE = "cmux-linux-release"
# The Cloud machine channel's files (scripts/ci/cmux-machine-channel.py PURPOSE).
MACHINE_UPDATE = "cmux-cloud-machine-update"
FILES = "https://files.cmux.com/cmux-tui/"
# The fields a re-sign of one build changes; same-build ignores them.
SIGNING_TIME_FIELDS = ("published_at", "expires_at")
LINUX_RELEASE_SIGNING_FIELDS = ("sequence", "version")
# `same-build --same-tree`: the commit of a tree file is whichever commit of the tree signed it first.
TREE_COMMIT_FIELDS = ("commit", "committed_at")
# `newer`: a Cloud machine build that has not reached every customer keeps the channel until its share has stood
# still this long (waits_for).
FINISH_FIRST_SECONDS = 12 * 3600
# `newer --tree-key`: a published file of the same source tree is kept only while it has this long
# to live (the Cloud machine file lives 30 days, cmux-machine-channel.py LIFETIME).
TREE_KEEP_MIN_SECONDS = 7 * 24 * 3600


def fail(message):
    print(f"web-ota-pointer: {message}", file=sys.stderr)
    sys.exit(1)


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def strict_json_loads(raw):
    """Parse JSON while refusing duplicate keys in any object (prevents parser differentials)."""
    def no_dups(pairs):
        out = {}
        for k, v in pairs:
            if k in out:
                raise ValueError(f"duplicate JSON key {k!r}")
            out[k] = v
        return out
    return json.loads(raw, object_pairs_hook=no_dups)


def strict_b64decode(text):
    """Canonical standard base64 decode: rejects non-base64 chars, whitespace and non-zero trailing bits."""
    if not isinstance(text, str):
        raise ValueError("not a base64 string")
    raw = base64.b64decode(text, validate=True)
    if base64.b64encode(raw).decode() != text:
        raise ValueError("non-canonical base64")
    return raw


PEM_PRIVATE_RE = re.compile(
    r"-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----",
    re.S,
)


def split_pem_blocks(text):
    """Split one or more concatenated PEM private key blocks (supports multi-slot PQ key rotation)."""
    blocks = [m.group(0) + "\n" for m in PEM_PRIVATE_RE.finditer(text)]
    if blocks:
        return blocks
    return [text] if text.strip() else []


def _parse_partner_entry(path, classical_id, pq):
    if not isinstance(pq, dict):
        fail(f"{path}: ML-DSA-87 entry for key {classical_id} must be an object")
    pq_id = pq.get("id")
    key_b64 = pq.get("key")
    if not isinstance(pq_id, str) or not isinstance(key_b64, str):
        fail(f"{path}: ML-DSA-87 entry for key {classical_id} needs string id and key")
    try:
        raw = strict_b64decode(key_b64)
    except ValueError as error:
        fail(f"{path}: ML-DSA-87 key {pq_id} is not canonical base64 ({error})")
    if len(raw) != ML_DSA_87_KEY_LEN:
        fail(f"{path}: ML-DSA-87 key {pq_id} is not {ML_DSA_87_KEY_LEN} bytes")
    if not hmac.compare_digest(hashlib.sha256(raw).hexdigest()[:16], pq_id):
        fail(f"{path}: ML-DSA-87 key {pq_id} does not match its id")
    required = pq.get("required", False)
    if not isinstance(required, bool):
        fail(f"{path}: ML-DSA-87 key {pq_id} required must be a bool")
    return (pq_id, raw, required)


def load_partners(path):
    """{ed25519 key id: [(ML-DSA-87 id, raw key, required), ...]} of the keys file's `ml_dsa_87` entries."""
    try:
        doc = strict_json_loads(open(path, "rb").read())
    except (OSError, ValueError) as error:
        fail(f"{path}: invalid keys file ({error})")
    partners = {}
    for entry in doc.get("keys", []):
        pq = entry.get("ml_dsa_87")
        if pq is None:
            continue
        cid = entry.get("id")
        if not isinstance(cid, str):
            fail(f"{path}: key entry with ml_dsa_87 has no string id")
        if isinstance(pq, list):
            if not pq:
                fail(f"{path}: ml_dsa_87 list for key {cid} must not be empty")
            partners[cid] = [_parse_partner_entry(path, cid, item) for item in pq]
        else:
            partners[cid] = [_parse_partner_entry(path, cid, pq)]
    return partners


class Keys(dict):
    """The ed25519 keys {id: raw}, and in `partners` their ML-DSA-87 partners (load_partners)."""
    partners = {}


def load_keys(path):
    keys = Keys()
    keys.partners = load_partners(path)
    try:
        doc = strict_json_loads(open(path, "rb").read())
    except (OSError, ValueError) as error:
        fail(f"{path}: invalid keys file ({error})")
    for entry in doc.get("keys", []):
        cid = entry.get("id")
        ed_b64 = entry.get("ed25519")
        if not isinstance(cid, str) or not isinstance(ed_b64, str):
            fail(f"{path}: key entry needs string id and ed25519")
        try:
            raw = strict_b64decode(ed_b64)
        except ValueError as error:
            fail(f"{path}: key {cid} is not canonical base64 ({error})")
        if len(raw) != 32:
            fail(f"{path}: key {cid} is not 32 bytes")
        if not hmac.compare_digest(hashlib.sha256(raw).hexdigest()[:16], cid):
            fail(f"{path}: key {cid} does not match its id")
        keys[cid] = raw
    if not keys:
        fail(f"{path} holds no keys")
    return keys


# Where `cas-publish`'s objects live on files.cmux.com: m/<manifest>, p/<pack>.pack, p/<pack>.idx.
CAS_PREFIX = "cmux-next-web/cas/"


def make_payload(args):
    manifest = json.load(open(args.manifest))
    abi = json.load(open(args.abi_file))["abi"]
    if args.channel not in CHANNELS:
        fail(f"unknown channel {args.channel}")
    if manifest.get("outputs") is None:
        print(f"web-ota-pointer: {args.manifest} has no outputs digest (published before pointers)", file=sys.stderr)
        sys.exit(SKIP)
    for field, pattern in (("key", r"[0-9a-f]{64}"), ("sha256", r"[0-9a-f]{64}"), ("outputs", r"[0-9a-f]{64}"),
                           ("archive", r"web-bundles-[0-9a-f]{64}\.tar\.gz")):
        if not re.fullmatch(pattern, str(manifest.get(field) or "")):
            fail(f"{args.manifest}: bad {field} {manifest.get(field)!r}")
    if manifest["archive"] != f"web-bundles-{manifest['sha256']}.tar.gz":
        fail(f"{args.manifest}: the archive name does not carry its sha256")
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        fail(f"bad commit {args.commit!r}")
    if not isinstance(abi, int) or abi < 1:
        fail(f"{args.abi_file}: abi must be a positive integer")
    now = int(time.time())
    payload = {
        "schema": SCHEMA, "channel": args.channel, "key": manifest["key"], "archive": manifest["archive"],
        "sha256": manifest["sha256"], "size": int(manifest["size"]), "outputs": manifest["outputs"], "abi": abi,
        "commit": args.commit, "committed_at": int(args.committed_at), "published_at": now,
    }
    if args.expires_days > 0:
        payload["expires_at"] = now + args.expires_days * 86400
    if args.cas:
        payload["cas"] = cas_field(args.cas)
    # RFD 0224's staged rollout: the share of apps that take this pointer, bucketed by the Mac and
    # the commit (cmux-rollout). Left out, the payload names no `rollout` and every app takes it.
    if args.rollout_pct is not None:
        if not 0 <= args.rollout_pct <= 100:
            fail(f"--rollout-pct {args.rollout_pct} is not 0..100")
        payload["rollout"] = {"pct": args.rollout_pct}
    with open(args.out, "wb") as out:
        out.write(compact(payload))


def cas_field(path):
    """The pointer's `cas` field (RFD 0166, cas/1): the manifest and pack `cas-publish` wrote for this
    key's tree, under CAS_PREFIX on files.cmux.com. An app that reads it fetches only the chunks it
    lacks; one that does not reads `archive` as before."""
    cas = json.load(open(path))
    for field in ("manifest", "pack"):
        if not re.fullmatch(r"[0-9a-f]{64}", str(cas.get(field) or "")):
            fail(f"{path}: bad cas {field} {cas.get(field)!r}")
    return {"prefix": CAS_PREFIX, "manifest": cas["manifest"], "pack": cas["pack"]}


def openssl_version(path):
    """The name and version `openssl version` prints for the binary at `path` ("OpenSSL 3.5.1",
    "LibreSSL 3.3.6"), "" when it does not run."""
    try:
        result = subprocess.run([path, "version"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return ""
    return " ".join(result.stdout.split()[:2]) if result.returncode == 0 else ""


def is_openssl3(version):
    match = re.match(r"OpenSSL (\d+)\.", version)
    return bool(match) and int(match.group(1)) >= 3


@functools.lru_cache(maxsize=None)
def openssl_binary():
    """(path, version) of the OpenSSL 3 `openssl` signing and verifying run (the module docstring says
    which); exits 1 naming each binary it tried, and its version, when there is none."""
    explicit = os.environ.get("CMUX_OPENSSL")
    if explicit:
        version = openssl_version(explicit)
        if not is_openssl3(version):
            fail(f"CMUX_OPENSSL={explicit} is {version or 'not a working openssl'}; signing and verifying "
                 "need OpenSSL 3.0 or newer (ed25519)")
        return explicit, version
    candidates = [os.path.join(folder, "openssl") for folder in os.environ.get("PATH", os.defpath).split(os.pathsep)
                  if folder]
    tried, seen = [], set()
    for path in [*candidates, *OPENSSL3_KEGS]:
        if not (os.path.isfile(path) and os.access(path, os.X_OK)) or os.path.realpath(path) in seen:
            continue
        seen.add(os.path.realpath(path))
        version = openssl_version(path)
        if is_openssl3(version):
            return path, version
        tried.append((path, version or "does not run"))
    found = "; ".join(f"{path} is {version}" for path, version in tried) or "no openssl on PATH"
    fail(f"signing and verifying need OpenSSL 3.0 or newer (ed25519), and none was found ({found}); "
         "install openssl@3 or set CMUX_OPENSSL")


def openssl(*argv):
    result = subprocess.run([openssl_binary()[0], *argv], capture_output=True)
    return result.returncode == 0, result.stdout


def signature_of(payload, pem, keys, keys_path):
    """(key_id, signature) of `payload` by the ed25519 private key `pem`; Refused unless `keys` lists it.
    No message names more of the key than the key list's id."""
    ok, der = openssl("pkey", "-in", pem, "-pubout", "-outform", "DER")
    if not ok or not der.startswith(ED25519_SPKI_PREFIX) or len(der) != 44:
        binary, version = openssl_binary()
        raise Refused(f"the signing key is not an ed25519 private key {binary} ({version}) can read")
    raw = der[len(ED25519_SPKI_PREFIX):]
    key_id = hashlib.sha256(raw).hexdigest()[:16]
    expected = keys.get(key_id)
    if expected is None or not hmac.compare_digest(expected, raw):
        raise Refused(f"the signing key {key_id} is not in {keys_path}; the app would refuse its pointers")
    with tempfile.TemporaryDirectory() as tmp:
        data = os.path.join(tmp, "payload")
        open(data, "wb").write(payload)
        ok, sig = openssl("pkeyutl", "-sign", "-inkey", pem, "-rawin", "-in", data)
    if not ok or len(sig) != 64:
        raise Refused("openssl could not sign the payload")
    return key_id, sig


def sign(args):
    """Sign with --key, and with each --extra-key the key list already names (a key rotation's next
    key: verifiers take any one listed signature, so a dual-signed file verifies on hosts that know
    only the old key and on hosts that know only the new one). An --extra-key the list does not name
    yet (its public half has not shipped) is skipped with a warning, never a failure."""
    keys = load_keys(args.keys)
    payload = open(args.payload, "rb").read()
    json.loads(payload)
    signed = [signature_of(payload, args.key, keys, args.keys)]
    for pem in args.extra_key or []:
        try:
            key_id, sig = signature_of(payload, pem, keys, args.keys)
        except Refused as error:
            print(f"::warning::web-ota-pointer: extra signing key skipped: {error}", file=sys.stderr)
            continue
        if key_id not in [k for k, _ in signed]:
            signed.append((key_id, sig))
    pq_signed = pq_signatures(payload, args, load_partners(args.keys), [k for k, _ in signed])
    envelope = {"schema": SCHEMA, "payload": base64.b64encode(payload).decode(),
                "signatures": [{"key_id": k, "sig": base64.b64encode(sig).decode()} for k, sig in signed]
                + [{"key_id": k, "alg": ML_DSA_87, "sig": base64.b64encode(sig).decode()} for k, sig in pq_signed]}
    with open(args.out, "w") as out:
        json.dump(envelope, out, indent=1, sort_keys=True)
        out.write("\n")


class Refused(Exception):
    pass


def is_openssl_with_ml_dsa(version):
    match = re.match(r"OpenSSL (\d+)\.(\d+)", version)
    return bool(match) and (int(match.group(1)), int(match.group(2))) >= (3, 5)


def pq_signatures(payload, args, partners, classical_ids):
    """[(ML-DSA-87 key id, signature)] of `payload` by each --pq-key (and $CMUX_PQ_SIGNING_KEY, one or more
    concatenated PEM blocks) that the keys file names as a partner of a key that signed (--key and every
    --extra-key). Once the keys file names partner(s) for a classical key, every signer must sign with at least
    one partner slot of each such key (and signs with every provided matching slot for zero-downtime PQ key
    rotation). A key the file does not name is skipped with a warning (its public half has not shipped)."""
    wanted_by_cid = {cid: list(partners[cid]) for cid in classical_ids if cid in partners}
    wanted = {pq_id: raw for plist in wanted_by_cid.values() for pq_id, raw, _ in plist}
    pems = []
    for path in args.pq_key or []:
        pems.extend(split_pem_blocks(open(path).read()))
    env_pem = os.environ.get("CMUX_PQ_SIGNING_KEY", "")
    if env_pem.strip():
        pems.extend(split_pem_blocks(env_pem))
    if not pems and not wanted:
        return []
    signed = {}
    if pems:
        binary, version = openssl_binary()
        if not is_openssl_with_ml_dsa(version):
            fail(f"ML-DSA-87 signing needs OpenSSL 3.5 or newer; {binary} is {version}")
    with tempfile.TemporaryDirectory() as tmp:
        data = os.path.join(tmp, "payload")
        open(data, "wb").write(payload)
        for index, pem_text in enumerate(pems):
            pem = os.path.join(tmp, f"pq{index}.pem")
            fd = os.open(pem, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as handle:
                handle.write(pem_text)
            ok, der = openssl("pkey", "-in", pem, "-pubout", "-outform", "DER")
            if not ok or not der.startswith(ML_DSA_87_SPKI_PREFIX) or len(der) != len(ML_DSA_87_SPKI_PREFIX) + ML_DSA_87_KEY_LEN:
                binary, version = openssl_binary()
                fail(f"an ML-DSA-87 signing key is not an ML-DSA-87 private key {binary} ({version}) can read")
            raw = der[len(ML_DSA_87_SPKI_PREFIX):]
            pq_id = hashlib.sha256(raw).hexdigest()[:16]
            expected = wanted.get(pq_id)
            if expected is None or not hmac.compare_digest(expected, raw):
                print(f"::warning::web-ota-pointer: ML-DSA-87 signing key {pq_id} skipped: the keys file does not name "
                      "it as a signing key's partner", file=sys.stderr)
                continue
            if pq_id in signed:
                continue
            ok, sig = openssl("pkeyutl", "-sign", "-inkey", pem, "-rawin", "-in", data)
            if not ok or len(sig) != ML_DSA_87_SIG_LEN:
                fail("openssl could not sign the payload with ML-DSA-87")
            signed[pq_id] = sig
    missing = []
    for cid, plist in wanted_by_cid.items():
        if not any(pq_id in signed for pq_id, _, _ in plist):
            missing.extend(pq_id for pq_id, _, _ in plist)
    if missing:
        fail(f"the keys file names the ML-DSA-87 partner {', '.join(sorted(set(missing)))}, and no ML-DSA-87 key for it was given "
             "(--pq-key or CMUX_PQ_SIGNING_KEY): readers whose ratchet armed would refuse a classical-only file")
    return list(signed.items())


def _normalize_partners(partners, keys):
    """Normalize partners to {classical_id: [(pq_id, raw, required), ...]} restricted to keys in `keys`."""
    out = {}
    for cid, value in partners.items():
        if cid not in keys:
            continue
        if isinstance(value, list):
            out[cid] = list(value)
        elif isinstance(value, tuple):
            out[cid] = [value]
    return out


def _verify_domain_pq(tmp, data, payload_path, effective_partners, signatures):
    """Verify every signature entry matching any trusted partner in `effective_partners`.
    Fails closed immediately on any bad/wrong-alg/wrong-length ML-DSA-87 entry (no fall-through).
    Returns the set of classical key ids whose partner signature verified."""
    by_pq_id = {}
    for cid, plist in effective_partners.items():
        for pq_id, raw, required in plist:
            by_pq_id.setdefault(pq_id, []).append((cid, raw, required))
    pq_good_for = set()
    for entry in signatures:
        key_id = entry.get("key_id")
        if not isinstance(key_id, str):
            continue
        matched_pq_id = next((pid for pid in by_pq_id if hmac.compare_digest(pid, key_id)), None)
        if matched_pq_id is None:
            continue
        if entry.get("alg") != ML_DSA_87:
            raise Refused(f"{payload_path}: the ML-DSA-87 signature by {matched_pq_id} does not check")
        try:
            sig_bytes = strict_b64decode(entry.get("sig"))
        except ValueError:
            raise Refused(f"{payload_path}: the ML-DSA-87 signature by {matched_pq_id} does not check")
        if len(sig_bytes) != ML_DSA_87_SIG_LEN:
            raise Refused(f"{payload_path}: the ML-DSA-87 signature by {matched_pq_id} does not check")
        binary, version = openssl_binary()
        if not is_openssl_with_ml_dsa(version):
            raise Refused(f"{payload_path}: checking ML-DSA-87 needs OpenSSL 3.5 or newer; {binary} is {version}")
        sig_path = os.path.join(tmp, "pq.sig")
        open(sig_path, "wb").write(sig_bytes)
        for cid, raw, _ in by_pq_id[matched_pq_id]:
            pub = os.path.join(tmp, "pq.der")
            open(pub, "wb").write(ML_DSA_87_SPKI_PREFIX + raw)
            ok, _ = openssl("pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", pub, "-rawin", "-in", data,
                            "-sigfile", sig_path)
            if not ok:
                raise Refused(f"{payload_path}: the ML-DSA-87 signature by {matched_pq_id} does not check")
            pq_good_for.add(cid)
    return pq_good_for


def verified_payload(path, keys, channel=None, purpose=None, check_expiry=True, partners=None,
                     require_pq=True, return_pq_status=False):
    """The payload of the pointer at `path` when a signature by one of `keys` covers it; else Refused.

    With `purpose`, also the payload's purpose, the shape of its kind and (unless not `check_expiry`)
    its expires_at; without one (the web update pointers) none of these."""
    try:
        envelope = strict_json_loads(open(path, "rb").read())
        if not isinstance(envelope, dict):
            raise ValueError("envelope is not an object")
        payload = strict_b64decode(envelope["payload"])
        signatures = envelope["signatures"]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise Refused(f"{path} is not a pointer envelope: {error}")
    if envelope.get("schema") != SCHEMA:
        raise Refused(f"{path}: unknown schema {envelope.get('schema')!r}")
    if not isinstance(signatures, list):
        raise Refused(f"{path}: signatures is not a list")
    if len(signatures) > MAX_SIGNATURES:
        raise Refused(f"{path}: envelope carries {len(signatures)} signatures, over {MAX_SIGNATURES}")
    seen_ids = set()
    for signature in signatures:
        if not isinstance(signature, dict):
            raise Refused(f"{path}: malformed signature entry")
        key_id = signature.get("key_id")
        sig_text = signature.get("sig")
        if not isinstance(key_id, str) or not isinstance(sig_text, str):
            raise Refused(f"{path}: signature entry needs string key_id and sig")
        if key_id in seen_ids:
            raise Refused(f"{path}: duplicate signature entry for key {key_id}")
        seen_ids.add(key_id)
        if len(sig_text) > MAX_SIG_B64_LEN:
            raise Refused(f"{path}: signature entry for key {key_id} is oversized")
    raw_partners = partners if partners is not None else getattr(keys, "partners", {})
    effective_partners = _normalize_partners(raw_partners, keys)
    verified_classical = []
    with tempfile.TemporaryDirectory() as tmp:
        data = os.path.join(tmp, "payload")
        open(data, "wb").write(payload)
        # Validate every present ML-DSA-87 signature for this keyring upfront: never fall through on a bad one.
        pq_good_for = _verify_domain_pq(tmp, data, path, effective_partners, signatures)
        for signature in signatures:
            if signature.get("alg") is not None:
                continue
            key_id = signature["key_id"]
            matched_cid = next((cid for cid in keys if hmac.compare_digest(cid, key_id)), None)
            if matched_cid is None:
                continue
            raw = keys[matched_cid]
            try:
                sig_bytes = strict_b64decode(signature["sig"])
            except ValueError:
                continue
            if len(sig_bytes) != ED25519_SIG_LEN:
                continue
            pub = os.path.join(tmp, "pub.der")
            sig = os.path.join(tmp, "sig")
            open(pub, "wb").write(ED25519_SPKI_PREFIX + raw)
            open(sig, "wb").write(sig_bytes)
            ok, _ = openssl("pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", pub, "-rawin",
                            "-in", data, "-sigfile", sig)
            if ok:
                verified_classical.append(matched_cid)
    if not verified_classical:
        raise Refused(f"{path}: no valid signature by a trusted key")
    hybrid_ok = any(cid in pq_good_for for cid in verified_classical)
    any_required = require_pq and any(req for plist in effective_partners.values() for _, _, req in plist)
    if any_required and not hybrid_ok:
        raise Refused(f"{path}: key {verified_classical[0]} needs its ML-DSA-87 signature too, and the file has none")
    try:
        value = strict_json_loads(payload.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        raise Refused(f"{path}: payload is not valid JSON: {error}")
    if not isinstance(value, dict):
        raise Refused(f"{path}: payload is not a JSON object")
    if value.get("schema") != SCHEMA:
        raise Refused(f"{path}: unknown payload schema {value.get('schema')!r}")
    if channel is not None and value.get("channel") != channel:
        raise Refused(f"{path}: the payload is for channel {value.get('channel')!r}, not {channel!r}")
    if purpose is not None:
        if value.get("purpose") != purpose:
            raise Refused(f"{path}: the payload's purpose is {value.get('purpose')!r}, not {purpose!r}")
        if purpose == LINUX_RELEASE:
            check_linux_release(path, value)
        if check_expiry:
            expires_at = value.get("expires_at")
            if not isinstance(expires_at, int) or isinstance(expires_at, bool):
                raise Refused(f"{path}: the payload has no expires_at")
            if expires_at <= int(time.time()):
                raise Refused(f"{path}: the payload expired at {expires_at}")
    return (value, hybrid_ok) if return_pq_status else value


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


# scripts/ci/cmux-machine-channel.py LINUX_RELEASE_TARGETS: the targets every release file carries.
LINUX_RELEASE_TARGETS = ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu",
                         "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")


# scripts/ci/cmux-machine-channel.py LINUX_RELEASE_NAMES: the binaries a release file may carry, each at its
# own published name. cmux-tui and cmux-tui-hook are in every file (phase 1); the rest since phase 1b.
LINUX_RELEASE_NAMES = ("cmux-tui", "cmux-tui-hook", "cmux-tui-acpmux", "cmux-tui-app-host",
                       "cmux-tui-agent-screen-detection")
# scripts/ci/linux-archive.py PACKAGES: the .deb and .rpm a release file names beside the binaries (design
# section 2), built at signing time from the signing run's sequence (scripts/ci/linux-packages.sh), so like
# `sequence` and `version` they are the signing run's: same-build ignores them.
LINUX_RELEASE_PACKAGES = ("deb", "rpm")


def without_packages(value):
    """A Linux release payload without its package entries (same-build compares the rest)."""
    targets = value.get("targets")
    if not isinstance(targets, dict):
        return value
    return {**value, "targets": {target: ({n: e for n, e in files.items() if n not in LINUX_RELEASE_PACKAGES}
                                          if isinstance(files, dict) else files)
                                 for target, files in targets.items()}}


def rollout_pct(value):
    """The payload's staged rollout share (`rollout.pct`, cmuxterm-hq RFD 0224): a missing field is every host."""
    rollout = value.get("rollout")
    pct = rollout.get("pct") if isinstance(rollout, dict) else None
    return pct if is_int(pct) and 0 <= pct <= 100 else 100


def internal_pct(value):
    """The internal ring's share (`rollout.rings.internal.pct`, RFD 0224's internal-first ring), never below the
    customer share; a file with one ring is the customer share for both."""
    rollout = value.get("rollout")
    rings = rollout.get("rings") if isinstance(rollout, dict) else None
    internal = rings.get("internal") if isinstance(rings, dict) else None
    pct = internal.get("pct") if isinstance(internal, dict) else None
    customer = rollout_pct(value)
    return max(pct, customer) if is_int(pct) and 0 <= pct <= 100 else customer


def ring_shares(value):
    return rollout_pct(value), internal_pct(value)


def widens(new, current):
    """True when NEW is CURRENT's Cloud machine build (same commit, key and bytes for every target) with a larger
    `rollout.pct`: the ring gate's next step (cmux-machine-channel.py step). A machine already on the build has
    nothing to download; a machine outside the old share takes it once the new share covers its bucket."""
    if new.get("purpose") != MACHINE_UPDATE or current.get("purpose") != MACHINE_UPDATE:
        return False
    if (new.get("commit"), new.get("key"), new.get("committed_at")) != \
            (current.get("commit"), current.get("key"), current.get("committed_at")):
        return False
    if new.get("targets") != current.get("targets"):
        return False
    # Either ring wider, neither narrower: the ring gate steps the internal ring first, then the customer one.
    pairs = list(zip(ring_shares(new), ring_shares(current)))
    return all(n >= c for n, c in pairs) and any(n > c for n, c in pairs)


def taken_back(new, current):
    """The entry of CURRENT's `revoked` list NEW is: its commit, or a cmux-tui's bytes (a later commit of the same
    source tree takes the build an earlier one made). None when it is not on the list, or says why it goes ahead."""
    if new.get("purpose") != MACHINE_UPDATE or new.get("urgent"):
        return None
    listed = set(current.get("revoked") or [])
    names = [new["commit"], *(files["cmux-tui"]["sha256"] for files in new["targets"].values())]
    return next((name for name in names if name in listed), None)


def held(value):
    """True for a Cloud machine file a person holds the channel at (cloud-machine-revoke.py revoke, until lift)."""
    return value.get("purpose") == MACHINE_UPDATE and value.get("held") is True


def waits_for(new, current, now):
    """Why the Cloud machine build NEW waits for CURRENT, or None when it may replace it: finish first. Every merge
    publishes a build, and a new one starts again at the first share, so with a merge every few minutes no build ever
    reached the customers. A build keeps the channel until it is at every customer, or until its share has stood still
    for FINISH_FIRST_SECONDS (the ring gate holds it, or nothing steps). These do not wait: a file that says why it is
    `urgent` (cloud-machine-revoke.py ahead), the first build after a lift, a file with no shares (the staged rollout is
    turned off), and a rollback, which is the build before it retold one second past the current one
    (cmux-machine-channel.py rollback). A take-back never gets here."""
    if new.get("purpose") != MACHINE_UPDATE or new.get("commit") == current.get("commit"):
        return None
    if "rollout" not in new or new.get("urgent") or current.get("held") is False or new["committed_at"] == current["committed_at"] + 1:
        return None
    share, still = rollout_pct(current), int(now - current["published_at"])
    if share >= 100 or still >= FINISH_FIRST_SECONDS:
        return None
    return (f"{new['commit'][:12]} waits: {current['commit'][:12]} is at {share}% of customers (internal "
            f"{internal_pct(current)}%) and moved {still // 60} min ago. A later build takes over once it is at 100%, or "
            f"after {FINISH_FIRST_SECONDS // 3600} h at one share. To put a build ahead: docs/cloud-guest-upgrades.md")


def completes(new, current):
    """True when NEW is CURRENT's commit with more targets and the same bytes (sha256) for every
    binary of every target CURRENT names: a Cloud machine file that adds the aarch64 build to the
    x86_64-only one of the same commit. Only the bytes count, never the URL: an x86_64 machine on the
    published file finds nothing new to download."""
    if new.get("purpose") != MACHINE_UPDATE or current.get("purpose") != MACHINE_UPDATE:
        return False
    if new.get("commit") != current.get("commit"):
        return False
    new_targets, current_targets = new.get("targets"), current.get("targets")
    if not isinstance(new_targets, dict) or not isinstance(current_targets, dict):
        return False
    if not set(current_targets) < set(new_targets):
        return False
    def shas(entry):
        if not isinstance(entry, dict):
            return None
        return {name: binary.get("sha256") if isinstance(binary, dict) else None for name, binary in entry.items()}
    # The ring gate may have widened the x86_64 file already: a completion never narrows it back.
    if any(n < c for n, c in zip(ring_shares(new), ring_shares(current))):
        return False
    return all(shas(current_targets[target]) is not None and shas(new_targets[target]) == shas(current_targets[target])
               for target in current_targets)


def release_sequence(value):
    """A verified Linux release payload's publish order: its `sequence`, or for a phase-1 file the stamp
    in its version (check_linux_release holds the two to that form)."""
    if "sequence" in value:
        return value["sequence"]
    return int(value["version"].split("+", 1)[1].split(".", 1)[0])


def check_linux_release(path, value):
    """The shape of a Linux release payload; Refused on anything an installer must not act on."""
    commit = value.get("commit")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise Refused(f"{path}: bad commit {commit!r}")
    for field in ("committed_at", "published_at", "expires_at"):
        if not is_int(value.get(field)) or value[field] <= 0:
            raise Refused(f"{path}: bad {field} {value.get(field)!r}")
    if not isinstance(value.get("channel"), str) or not value["channel"]:
        raise Refused(f"{path}: no channel")
    stamp = time.strftime("%Y%m%d%H%M%S", time.gmtime(value["committed_at"]))
    # Phase 1b: `sequence` orders the files (the publish time, YYYYMMDDHHMMSS, raised above the channel's
    # current one) and the version carries it. A phase-1 file has none: its version carries the commit
    # time's stamp, which is never above a later file's sequence (a publish never precedes its commit).
    if "sequence" in value:
        sequence = value["sequence"]
        if not is_int(sequence) or not 10**13 <= sequence < 10**14 or sequence < int(stamp):
            raise Refused(f"{path}: bad sequence {sequence!r} (YYYYMMDDHHMMSS, not before the commit's {stamp})")
        stamp = str(sequence)
    version = value.get("version")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+\+" + stamp + r"\." + commit[:12],
                                                         version):
        raise Refused(f"{path}: version {version!r} is not <cargo version>+{stamp}.{commit[:12]}")
    targets = value.get("targets")
    if not isinstance(targets, dict) or not targets:
        raise Refused(f"{path}: no targets")
    # Every Linux target an installer may ask for, each with both binaries; other entries (packages,
    # later) may sit beside them.
    for target in LINUX_RELEASE_TARGETS:
        files = targets.get(target)
        missing = [name for name in ("cmux-tui", "cmux-tui-hook") if not isinstance(files, dict) or name not in files]
        if missing:
            raise Refused(f"{path}: target {target} has no {' or '.join(missing)}")
    # A tree file (tree/<key>/release.json), an alias of it (a commit that shares the tree) and a channel
    # pointer at a tree name the tree's key; their URLs are the tree's copies. A per-commit file of a commit
    # that built its own publication has none, and its URLs are under its commit.
    if "tree_key" in value:
        tree_key = value["tree_key"]
        if not isinstance(tree_key, str) or not re.fullmatch(r"[0-9a-f]{40}", tree_key):
            raise Refused(f"{path}: bad tree_key {tree_key!r}")
        prefix = f"{FILES}tree/{tree_key}/"
    else:
        prefix = f"{FILES}{commit}/"
    for target, files in targets.items():
        if not isinstance(files, dict) or not files:
            raise Refused(f"{path}: target {target!r} names no files")
        for name, entry in files.items():
            url = entry.get("url") if isinstance(entry, dict) else None
            # A URL under the commit's own publication (or the tree's it names), one plain file name below
            # it (as check_binary in cmux-tui/crates/cmux-host/src/updater/channel.rs): never another host,
            # commit or tree.
            rest = url[len(prefix):] if isinstance(url, str) and url.startswith(prefix) else ""
            if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", rest):
                raise Refused(f"{path}: {target} {name}: the url {url!r} is not under {prefix}")
            if name in LINUX_RELEASE_NAMES and rest != f"{name}-{target}":
                raise Refused(f"{path}: {target} {name}: the url is not {prefix}{name}-{target}")
            if name in LINUX_RELEASE_PACKAGES and not rest.endswith(f".{name}"):
                raise Refused(f"{path}: {target} {name}: the url {url!r} is not a .{name}")
            if not re.fullmatch(r"[0-9a-f]{64}", str(entry.get("sha256") or "")):
                raise Refused(f"{path}: {target} {name}: bad sha256 {entry.get('sha256')!r}")
            if not is_int(entry.get("size")) or entry["size"] <= 0:
                raise Refused(f"{path}: {target} {name}: bad size {entry.get('size')!r}")


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("payload")
    for name in ("--manifest", "--abi-file", "--channel", "--commit", "--committed-at", "--out"):
        p.add_argument(name, required=True)
    p.add_argument("--cas", help="cas.json from cas-publish: add the cas/1 manifest and pack (RFD 0166)")
    p.add_argument("--rollout-pct", type=int, help="staged rollout: the share of apps, 0..100, that take it (RFD 0224)")
    p.add_argument("--expires-days", type=int, default=30,
                   help="days until expires_at on the pointer payload (default 30; 0 omits expires_at)")
    s = sub.add_parser("sign")
    for name in ("--payload", "--key", "--keys", "--out"):
        s.add_argument(name, required=True)
    s.add_argument("--extra-key", action="append", help="also sign with this key when KEYS lists it (rotation)")
    s.add_argument("--pq-key", action="append",
                   help="an ML-DSA-87 partner's private key (repeatable; $CMUX_PQ_SIGNING_KEY, PEM text, adds one)")
    v = sub.add_parser("verify")
    v.add_argument("--pointer", required=True)
    v.add_argument("--keys", required=True)
    v.add_argument("--channel")
    v.add_argument("--purpose", help="refuse a payload of any other purpose; check its kind's shape and expiry")
    v.add_argument("--allow-expired", action="store_true", help="with --purpose: a per-commit file, no expiry")
    n = sub.add_parser("newer")
    n.add_argument("--pointer", required=True)
    n.add_argument("--keys", required=True)
    n.add_argument("--current")
    n.add_argument("--tree-key", help="the source tree key of NEW's commit (cmux_tui_tree_key.py)")
    n.add_argument("--current-tree-key", help="the source tree key of CURRENT's commit; equal to --tree-key: keep")
    n.add_argument("--follow", action="store_true",
                   help="move to any other commit (an older one too); keep the same commit while it has "
                        "TREE_KEEP_MIN_SECONDS to live. The sequence still only rises")
    q = sub.add_parser("sequence", help="print the sequence of the Linux release file at --pointer, 0 when none "
                                        "verifies (missing, unsigned, another purpose): the next signer's floor - 1")
    q.add_argument("--pointer", required=True)
    q.add_argument("--keys", required=True)
    q.add_argument("--channel", required=True)
    b = sub.add_parser("same-build")
    for name in ("--pointer", "--current", "--keys"):
        b.add_argument(name, required=True)
    b.add_argument("--same-tree", action="store_true",
                   help="CURRENT is tree/<key>/release.json: any commit of NEW's tree_key with the same files")
    args = parser.parse_args(argv[1:])
    try:
        return run(args)
    except Refused as error:
        fail(str(error))


def run(args):
    if args.command == "payload":
        make_payload(args)
    elif args.command == "sign":
        sign(args)
    elif args.command == "verify":
        if args.allow_expired and not args.purpose:
            fail("--allow-expired needs --purpose")
        value = verified_payload(args.pointer, load_keys(args.keys), args.channel, args.purpose,
                                 check_expiry=not args.allow_expired)
        print(json.dumps(value, indent=1, sort_keys=True))
    elif args.command == "newer":
        keys = load_keys(args.keys)
        new, new_hybrid = verified_payload(args.pointer, keys, return_pq_status=True)
        purpose = new.get("purpose")
        if purpose is not None:
            # A file of another purpose never stands in for this one, in either place.
            verified_payload(args.pointer, keys, purpose=purpose, check_expiry=False)
        if not args.current or not os.path.exists(args.current):
            return 0
        try:
            # Check any present ML-DSA-87 signature on current (so tampered PQ sigs are replaced),
            # while allowing a classical-only current file that predates the partner to still order.
            current, current_hybrid = verified_payload(
                args.current, keys, new["channel"], purpose, check_expiry=False, require_pq=False,
                return_pq_status=True,
            )
        except Refused as error:
            # A pointer no trusted key covers (a rotated key, a broken upload, a tampered PQ sig) is replaced.
            print(f"replacing the published pointer: {error}", file=sys.stderr)
            return 0
        # A person took a build back (cloud-machine-revoke.py): the channel stays at that file, its `revoked` list
        # with it, until the next file that names `held` itself, a wider list or the lift. A new build or the ring
        # gate's next share would drop the list minutes later.
        if purpose == MACHINE_UPDATE and ("held" in new or held(current)):
            if not isinstance(new.get("held"), bool) or new["committed_at"] <= current["committed_at"]:
                print(f"the published pointer ({current['commit'][:12]}) is held; keeping it until "
                      "cloud-machine-revoke.py lift", file=sys.stderr)
                return SKIP
            return 0
        # After the lift too: a person decides that a build taken back comes back, never a push or a heal.
        listed = taken_back(new, current)
        if listed:
            print(f"{new['commit'][:12]} was taken back ({listed[:12]} is on the published pointer's list); keeping "
                  f"{current['commit'][:12]}", file=sys.stderr)
            return SKIP
        # The same commit's file with more targets completes the published one: the Cloud machine channel
        # is pointed first from the x86_64 leg alone (point-machine-channel-early), then from both Linux
        # legs (point-machine-channel-early-linux). It moves only when every target the published file
        # names keeps its bytes, so an aarch64 machine gets its build and no x86_64 machine updates twice.
        if completes(new, current):
            print(f"the published pointer ({current['commit'][:12]}) names {sorted(current['targets'])}; "
                  f"this file adds {sorted(set(new['targets']) - set(current['targets']))}", file=sys.stderr)
            return 0
        # The ring gate's next step of the published build: the same build at a larger `rollout.pct`.
        if widens(new, current):
            print(f"the published pointer ({current['commit'][:12]}) is at rollout {rollout_pct(current)}% "
                  f"(internal {internal_pct(current)}%); this file widens it to {rollout_pct(new)}% "
                  f"(internal {internal_pct(new)}%)", file=sys.stderr)
            return 0
        # Same key: nothing to move. An older commit never replaces a newer one (two runs that
        # finish out of order). However, re-signing the exact same published build with a hybrid
        # ML-DSA-87 signature upgrades a classical-only pointer without waiting for a new commit.
        # A Linux release payload has no key: its commit time alone orders it.
        same_key = "key" in new and new["key"] == current.get("key")
        same_build_upgrade = (
            new_hybrid and not current_hybrid
            and new.get("commit") == current.get("commit")
            and new.get("committed_at") == current.get("committed_at")
            and ("key" not in new or same_key)
        )
        if same_build_upgrade and purpose == MACHINE_UPDATE:
            cur_targets = current.get("targets")
            new_targets = new.get("targets")
            def target_shas(entry):
                if not isinstance(entry, dict):
                    return None
                return {bname: binary.get("sha256") if isinstance(binary, dict) else None
                        for bname, binary in entry.items()}
            targets_preserved = (
                isinstance(cur_targets, dict) and isinstance(new_targets, dict)
                and set(cur_targets) <= set(new_targets)
                and all(
                    target_shas(cur_targets[t]) is not None
                    and target_shas(new_targets.get(t)) == target_shas(cur_targets[t])
                    for t in cur_targets
                )
            )
            rollout_preserved = all(n >= c for n, c in zip(ring_shares(new), ring_shares(current)))
            same_build_upgrade = targets_preserved and rollout_preserved
        if same_build_upgrade:
            if purpose == LINUX_RELEASE and release_sequence(new) <= release_sequence(current):
                print(f"the published pointer ({current['commit'][:12]}) has sequence {release_sequence(current)}, "
                      f"not below this file's {release_sequence(new)}; keeping it", file=sys.stderr)
                return SKIP
            print(f"the published pointer ({current['commit'][:12]}) lacks ML-DSA-87; upgrading it to hybrid",
                  file=sys.stderr)
            return 0
        if args.follow:
            # A channel that follows another one's build (linux-nightly follows the NEXT NIGHTLY's commit):
            # it moves to whatever commit that one names, an older one too (a NIGHTLY rollback), and keeps
            # the same commit until the published file nears expiry. The sequence still only rises.
            if new["commit"] == current["commit"]:
                left = current.get("expires_at", float("inf")) - time.time()
                if left > TREE_KEEP_MIN_SECONDS:
                    print(f"the published pointer names {current['commit'][:12]} already; keeping it", file=sys.stderr)
                    return SKIP
                print(f"the published pointer names this commit but expires in {int(left)} s; re-signing it",
                      file=sys.stderr)
        elif same_key or new["committed_at"] <= current["committed_at"]:
            print(f"the published pointer ({current['commit'][:12]}) is current; keeping it", file=sys.stderr)
            return SKIP
        # A Linux release pointer never moves to a lower or equal sequence: an installer refuses a lower one
        # than it installed, so the channel would freeze for it. The signer asks for the current one + 1
        # (--min-sequence); a run that lost the race to a newer sequence leaves the channel to the next push.
        if purpose == LINUX_RELEASE and release_sequence(new) <= release_sequence(current):
            print(f"the published pointer ({current['commit'][:12]}) has sequence {release_sequence(current)}, "
                  f"not below this file's {release_sequence(new)}; keeping it", file=sys.stderr)
            return SKIP
        # The same source tree (cmux_tui_tree_key.py, a hash of every build input) is the same code:
        # a newer commit that changed nothing the build reads (a push that adopts an earlier commit's
        # published tree), or the fat build of the commit whose thin build the channel names, keeps the
        # published pointer, so no machine updates to identical code. Only while
        # the published file has more than TREE_KEEP_MIN_SECONDS to live: a machine refuses an
        # expired file, so a channel that sat on one tree that long is re-signed by the next push.
        if args.tree_key and args.tree_key == args.current_tree_key:
            left = current.get("expires_at", float("inf")) - time.time()
            if left > TREE_KEEP_MIN_SECONDS:
                print(f"the published pointer ({current['commit'][:12]}) has the same tree {args.tree_key[:12]}; "
                      "keeping it", file=sys.stderr)
                return SKIP
            print(f"the published pointer has the same tree but expires in {int(left)} s; re-signing it",
                  file=sys.stderr)
        waiting = waits_for(new, current, time.time())
        if waiting:
            print(waiting, file=sys.stderr)
            if os.environ.get("GITHUB_STEP_SUMMARY"):
                with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
                    summary.write(f"{waiting}\n")
            return SKIP
    elif args.command == "sequence":
        try:
            # Check any present ML-DSA-87 signature while permitting a pre-PQ classical published file.
            value = verified_payload(args.pointer, load_keys(args.keys), args.channel, LINUX_RELEASE,
                                     check_expiry=False, require_pq=False)
            print(release_sequence(value))
        except (Refused, OSError) as error:
            print(f"no current sequence: {error}", file=sys.stderr)
            print(0)
    elif args.command == "same-build":
        keys = load_keys(args.keys)
        new = verified_payload(args.pointer, keys)
        purpose = new.get("purpose")
        current = verified_payload(args.current, keys, purpose=purpose, check_expiry=False, require_pq=False)
        # A Linux release file's sequence and the version that carries it are the signing run's too.
        skip = SIGNING_TIME_FIELDS + (LINUX_RELEASE_SIGNING_FIELDS if purpose == LINUX_RELEASE else ())
        if args.same_tree:
            # tree/<key>/release.json: written once by the first commit of the tree to sign it. A later
            # commit of the same tree (its alias) keeps it when it names the same files.
            if purpose != LINUX_RELEASE or not new.get("tree_key") or new.get("tree_key") != current.get("tree_key"):
                fail(f"{args.current} is not a release file of tree {new.get('tree_key')!r}")
            skip += TREE_COMMIT_FIELDS
        if purpose == LINUX_RELEASE:
            # Packages carry the signing run's version: a re-sign of one build builds others, and the file
            # already written keeps the ones it names (also when it names none).
            new, current = without_packages(new), without_packages(current)
        build = lambda value: {k: v for k, v in value.items() if k not in skip}
        if build(new) != build(current):
            changed = sorted(k for k in set(new) | set(current)
                             if k not in skip and new.get(k) != current.get(k))
            fail(f"{args.current} is a different build than {args.pointer} (fields {', '.join(changed)})")
        print(f"{args.current} already holds this build ({current.get('commit', '')[:12]})", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
