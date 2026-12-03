#!/usr/bin/env python3
"""The cmux-vmd cold snapshot store (cmux#67467) in the cmux Cloudflare account.

Leo (ask-22cfb33691): "we have r2 for now". Leo (ask-ce6fad4084), on keeping running programs intact across a host
loss: "but how can we do that. we need to be doing that ourselves".

`check` reads only: what the token can do, and whether the bucket exists, is private and has its expiry rule.
`create` creates cmux-vmd-snapshots when missing, keeps it private (no r2.dev, no custom domain), sets one
lifecycle rule (objects under vmd/ expire after EXPIRE_DAYS, cmux-vmd's --r2-lifecycle-days default: the daemon
rewrites a chunk a live manifest still names before it ages past lifecycle - ttl days, so only dead ones expire),
and mints one account-owned token scoped to that bucket: Object Read and Write (Workers R2 Storage Bucket Item
Write), for cmux-vmd hosts. The S3 credential (access key = token id, secret = sha256 of the token value) is written
sealed (RSA-OAEP-SHA256) to SEAL_PUBKEY as the exact body of cmux-vmd's --r2-env file (/etc/cmux-vmd/r2.env).
Nothing secret is printed or written unsealed. Re-running mints a fresh token. Same pattern as
repo-archive-store-bucket.py.
"""
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402  (scripts/ci: every call ends by its deadline)

BUCKET = "cmux-vmd-snapshots"
PREFIX = "vmd"  # cmux-vmd's R2_PREFIX: every key sits under vmd/
EXPIRE_DAYS = 30
RULE_ID = "vmd-snapshots-expire-unreferenced"
TOKEN_NAME = f"{BUCKET}-host"
PERMISSION = "Workers R2 Storage Bucket Item Write"  # object read and write on the one bucket
SEALED = "vmd-r2-env.sealed"

RULE = {
    "id": RULE_ID,
    "enabled": True,
    "conditions": {"prefix": PREFIX + "/"},
    "deleteObjectsTransition": {"condition": {"type": "Age", "maxAge": EXPIRE_DAYS * 86400}},
}


class CloudflareError(RuntimeError):
    def __init__(self, method, path, status, codes=()):
        self.status = status
        super().__init__(f"Cloudflare {method} {path}: HTTP {status} {list(codes)}")


def account():
    value = os.environ.get("CLOUDFLARE_ACCOUNT_ID", "")
    if not re.fullmatch(r"[a-f0-9]{32}", value):
        raise RuntimeError("invalid CLOUDFLARE_ACCOUNT_ID")
    return value


def api(path, method="GET", value=None):
    if not os.environ.get("CLOUDFLARE_API_TOKEN"):
        raise RuntimeError("missing CLOUDFLARE_API_TOKEN")
    request = urllib.request.Request(
        f"https://api.cloudflare.com/client/v4/accounts/{account()}/{path}",
        data=json.dumps(value).encode() if value is not None else None,
        headers={"Authorization": f"Bearer {os.environ['CLOUDFLARE_API_TOKEN']}", "Content-Type": "application/json"},
        method=method)
    try:
        _, raw, _ = deadline_http.request(request, 30, raise_errors=True)
        body = json.loads(raw)
    except urllib.error.HTTPError as error:
        try:
            codes = [e.get("code") for e in json.load(error).get("errors", [])]
        except Exception:
            codes = []
        raise CloudflareError(method, path, error.code, codes) from None  # never the body: it may hold a value
    if body.get("success") is not True:
        raise CloudflareError(method, path, 200, [e.get("code") for e in body.get("errors", [])])
    return body.get("result")


def can(path):
    try:
        api(path)
        return "yes"
    except CloudflareError as error:
        return f"no (HTTP {error.status})"


def bucket_exists():
    try:
        api(f"r2/buckets/{BUCKET}")
        return True
    except CloudflareError as error:
        if error.status == 404:
            return False
        raise


def rule_ok(rule):
    """True when a lifecycle rule is exactly ours: enabled, our prefix, our age."""
    return rule.get("id") == RULE_ID and rule.get("enabled") is True \
        and (rule.get("conditions") or {}).get("prefix") == RULE["conditions"]["prefix"] \
        and ((rule.get("deleteObjectsTransition") or {}).get("condition") or {}).get("maxAge") == EXPIRE_DAYS * 86400


def merged_rules(rules):
    """The bucket's rules with ours in place, others kept. None when ours is already exactly right."""
    others = [r for r in rules if r.get("id") != RULE_ID]
    ours = [r for r in rules if r.get("id") == RULE_ID]
    if len(ours) == 1 and rule_ok(ours[0]):
        return None
    return others + [RULE]


def env_body(acct, access_key_id, secret_access_key):
    """The --r2-env file cmux-vmd reads (cmux-vmd store.rs): KEY=value lines."""
    for name, value in (("access key id", access_key_id), ("secret", secret_access_key)):
        if not re.fullmatch(r"[A-Za-z0-9]+", value or ""):
            raise RuntimeError(f"unexpected {name} shape")
    return (f"R2_ACCOUNT_ID={acct}\nR2_BUCKET={BUCKET}\nR2_ACCESS_KEY_ID={access_key_id}\n"
            f"R2_SECRET_ACCESS_KEY={secret_access_key}\nR2_PREFIX={PREFIX}\n")


def assert_private(fix):
    managed = api(f"r2/buckets/{BUCKET}/domains/managed")
    if managed.get("enabled"):
        if not fix:
            raise RuntimeError(f"{BUCKET} has r2.dev on")
        api(f"r2/buckets/{BUCKET}/domains/managed", "PUT", {"enabled": False})
        print("r2.dev was on; turned it off")
    custom = api(f"r2/buckets/{BUCKET}/domains/custom").get("domains", [])
    if custom:
        raise RuntimeError(f"{BUCKET} has {len(custom)} custom domain(s); the snapshot store must have none")
    rules = (api(f"r2/buckets/{BUCKET}/lifecycle") or {}).get("rules", [])
    new = merged_rules(rules)
    if new is not None:
        if not fix:
            raise RuntimeError(f"{BUCKET} lacks its expiry rule {RULE_ID}")
        api(f"r2/buckets/{BUCKET}/lifecycle", "PUT", {"rules": new})
        print(f"set lifecycle rule {RULE_ID}: {PREFIX}/ expires after {EXPIRE_DAYS} days")
    print(f"{BUCKET}: r2.dev off, no custom domain, {RULE_ID} set")


def check():
    print(f"bucket list: {can('r2/buckets?per_page=1')}")
    print(f"token permission groups: {can('tokens/permission_groups')}")
    print(f"account tokens: {can('tokens?per_page=1')}")
    if bucket_exists():
        assert_private(fix=False)
    else:
        print(f"{BUCKET}: absent (a dispatch creates it)")


def seal(plaintext, pubkey_b64):
    der = base64.b64decode(pubkey_b64.strip(), validate=True)
    with tempfile.TemporaryDirectory() as tmp:
        key = os.path.join(tmp, "seal.der")
        with open(key, "wb") as f:
            f.write(der)
        return subprocess.run(
            ["openssl", "pkeyutl", "-encrypt", "-pubin", "-keyform", "DER", "-inkey", key,
             "-pkeyopt", "rsa_padding_mode:oaep", "-pkeyopt", "rsa_oaep_md:sha256", "-pkeyopt", "rsa_mgf1_md:sha256"],
            input=plaintext, capture_output=True, check=True).stdout


def create(out_dir):
    pubkey = os.environ.get("SEAL_PUBKEY", "")
    if not pubkey:
        raise RuntimeError("SEAL_PUBKEY (base64 DER RSA public key) is required to mint the credential")
    acct = account()
    if bucket_exists():
        print(f"{BUCKET}: exists")
    else:
        api("r2/buckets", "POST", {"name": BUCKET})
        print(f"{BUCKET}: created")
    assert_private(fix=True)
    groups = api("tokens/permission_groups")
    group = next((g for g in groups if g.get("name") == PERMISSION), None)
    if not group:
        raise RuntimeError(f"no permission group named {PERMISSION!r}")
    token = api("tokens", "POST", {
        "name": TOKEN_NAME,
        "policies": [{"effect": "allow", "permission_groups": [{"id": group["id"]}],
                      "resources": {f"com.cloudflare.edge.r2.bucket.{acct}_default_{BUCKET}": "*"}}]})
    body = env_body(acct, token["id"], hashlib.sha256(token["value"].encode()).hexdigest())
    os.makedirs(out_dir, exist_ok=True)
    path = os.path.join(out_dir, SEALED)
    with open(path, "wb") as f:
        f.write(seal(body.encode(), pubkey))
    print(f"minted token id {token['id']} ({PERMISSION} on {BUCKET}); sealed: {path}")


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "check":
        check()
    elif len(sys.argv) == 3 and sys.argv[1] == "create":
        create(sys.argv[2])
    else:
        raise SystemExit("usage: vmd-snapshot-store-bucket.py check | create OUT_DIR")
