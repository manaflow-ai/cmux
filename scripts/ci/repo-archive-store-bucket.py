#!/usr/bin/env python3
"""The repo archive store (hq RFD 0065 pieces 1-2, decision d-d301c6c7ba) in the cmux Cloudflare account.

Leo, on d-d301c6c7ba: "cant you guys alr do this? i think another lane is workin on this"

`check` reads what the token can do and whether the bucket exists and is private, and sets the expiry rule to
EXPIRE_DAYS when the bucket's differs (config only: no bucket, token or domain change).
`create` creates cmux-repo-archive when missing, keeps it private (no r2.dev, no custom domain), sets one lifecycle
rule (objects under repo-archive/ expire after EXPIRE_DAYS; the publisher rewrites a live archive every 24 h, so
only superseded objects age out), and mints two account-owned tokens scoped to that bucket: Object Read and Write
for the controller's publisher, Object Read for VMs. Each S3 credential (access key = token id, secret = sha256 of
the token value) is written sealed (RSA-OAEP-SHA256) to SEAL_PUBKEY, a base64 DER public key whose private half
lives only on the fleet controller. Nothing secret is printed or written unsealed. Re-running mints fresh tokens.
"""
import atexit
import base64
from concurrent.futures import ThreadPoolExecutor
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

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
atexit.register(_HTTP_POOL.close)
_ORIG_DEADLINE_REQUEST = deadline_http.request


def _http_request(request, timeout):
    if deadline_http.request is not _ORIG_DEADLINE_REQUEST:
        return deadline_http.request(request, timeout, raise_errors=True)
    return _HTTP_POOL.request(request, timeout, raise_errors=True)

BUCKET = "cmux-repo-archive"
PREFIX = "repo-archive/"
EXPIRE_DAYS = 7
RULE_ID = "repo-archive-expire-superseded"
SEALED = "repo-archive"  # sealed file names: SEALED-write.sealed, SEALED-read.sealed
NOTE = "d-d301c6c7ba"  # (kache-store-bucket.py sets its own bucket, rule, tokens, SEALED and NOTE)
TOKENS = {
    # sealed file suffix: (token name, permission group)
    "write": (f"{BUCKET}-publisher", "Workers R2 Storage Bucket Item Write"),
    "read": (f"{BUCKET}-vm-read", "Workers R2 Storage Bucket Item Read"),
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
        _, raw, _ = _http_request(request, 30)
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


RULE = {
    "id": RULE_ID,
    "enabled": True,
    "conditions": {"prefix": PREFIX},
    "deleteObjectsTransition": {"condition": {"type": "Age", "maxAge": EXPIRE_DAYS * 86400}},
}


def assert_private(fix, fix_rule=None):
    """fix: turn r2.dev off and set the expiry rule. fix_rule (default: fix): set only the expiry rule, so the
    bucket's rule follows EXPIRE_DAYS as configured here (kache: 30 -> 1 day, cmux-infra#3914) on a plain check,
    with no token minted; a public bucket still fails the check."""
    if fix_rule is None:
        fix_rule = fix
    with ThreadPoolExecutor(max_workers=3) as pool:
        managed_fut = pool.submit(api, f"r2/buckets/{BUCKET}/domains/managed")
        custom_fut = pool.submit(api, f"r2/buckets/{BUCKET}/domains/custom")
        lifecycle_fut = pool.submit(api, f"r2/buckets/{BUCKET}/lifecycle")
        managed = managed_fut.result()
        custom = custom_fut.result().get("domains", [])
        rules = (lifecycle_fut.result() or {}).get("rules", [])
    if managed.get("enabled"):
        if not fix:
            raise RuntimeError(f"{BUCKET} has r2.dev on")
        api(f"r2/buckets/{BUCKET}/domains/managed", "PUT", {"enabled": False})
        print("r2.dev was on; turned it off")
    if custom:
        raise RuntimeError(f"{BUCKET} has {len(custom)} custom domain(s); this store must have none")
    others = [r for r in rules if r.get("id") != RULE_ID]
    ours = [r for r in rules if r.get("id") == RULE_ID]
    good = len(ours) == 1 and ours[0].get("enabled") is True \
        and (ours[0].get("conditions") or {}).get("prefix") == PREFIX \
        and ((ours[0].get("deleteObjectsTransition") or {}).get("condition") or {}).get("maxAge") == EXPIRE_DAYS * 86400
    if not good:
        if not fix_rule:
            raise RuntimeError(f"{BUCKET} lacks its expiry rule {RULE_ID}")
        api(f"r2/buckets/{BUCKET}/lifecycle", "PUT", {"rules": others + [RULE]})
        print(f"set lifecycle rule {RULE_ID}: {PREFIX} expires after {EXPIRE_DAYS} days")
    print(f"{BUCKET}: r2.dev off, no custom domain, {RULE_ID} set ({len(others)} other rule(s))")


MINT_PERMISSION = "Account API Tokens Write (Account > API Tokens > Edit)"


def can_mint():
    """create mints two account tokens, so the token it runs with must read permission groups and create tokens.

    Asked before create changes anything: a token without that right used to create the bucket and set its rule, then
    stop at the mint (HTTP 403 [9109]), a half-done store and a red run whose cause read as Cloudflare's, not ours.
    """
    try:
        return api("tokens/permission_groups")
    except CloudflareError as error:
        if error.status not in (401, 403):
            raise
        raise SystemExit(
            f"::error title=cannot mint {BUCKET} credentials::CLOUDFLARE_API_TOKEN cannot mint account tokens "
            f"(tokens/permission_groups: HTTP {error.status}); it needs {MINT_PERMISSION}. Nothing was changed. "
            "Give the secret that permission (or mint the two bucket tokens in the dashboard), then dispatch again.")


def check():
    with ThreadPoolExecutor(max_workers=4) as pool:
        buckets_fut = pool.submit(can, "r2/buckets?per_page=1")
        groups_fut = pool.submit(can, "tokens/permission_groups")
        tokens_fut = pool.submit(can, "tokens?per_page=1")
        exists_fut = pool.submit(bucket_exists)
        buckets = buckets_fut.result()
        groups = groups_fut.result()
        tokens = tokens_fut.result()
        exists = exists_fut.result()
    print(f"bucket list: {buckets}")
    print(f"token permission groups: {groups}")
    print(f"account tokens: {tokens}")
    if groups != "yes":
        print(f"::warning title=create cannot mint::a dispatch of create would stop before changing anything: "
              f"CLOUDFLARE_API_TOKEN lacks {MINT_PERMISSION}")
    if exists:
        # The rule is config, not a secret: a check sets it to EXPIRE_DAYS when it differs, so a changed expiry takes
        # effect on the next check run instead of failing every check until someone dispatches create (which mints
        # fresh tokens). r2.dev and custom domains are still only reported here.
        assert_private(fix=False, fix_rule=True)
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
        raise RuntimeError("SEAL_PUBKEY (base64 DER RSA public key) is required to mint the credentials")
    acct = account()
    groups = can_mint()  # before any change: no half-created store when the token cannot mint
    if bucket_exists():
        print(f"{BUCKET}: exists")
    else:
        api("r2/buckets", "POST", {"name": BUCKET})
        print(f"{BUCKET}: created")
    assert_private(fix=True)
    os.makedirs(out_dir, exist_ok=True)
    plans = []
    for kind, (name, permission) in TOKENS.items():
        group = next((g for g in groups if g.get("name") == permission), None)
        if not group:
            raise RuntimeError(f"no permission group named {permission!r}")
        plans.append((kind, name, permission, group))

    def _mint_and_seal(plan):
        kind, name, permission, group = plan
        token = api("tokens", "POST", {
            "name": name,
            "policies": [{"effect": "allow", "permission_groups": [{"id": group["id"]}],
                          "resources": {f"com.cloudflare.edge.r2.bucket.{acct}_default_{BUCKET}": "*"}}]})
        credential = json.dumps({
            "store": f"https://{acct}.r2.cloudflarestorage.com/{BUCKET}",
            "access_key_id": token["id"],
            "secret_access_key": hashlib.sha256(token["value"].encode()).hexdigest(),
            "note": f"{NOTE}: {permission} on {BUCKET} only ({name})",
        }).encode()
        path = os.path.join(out_dir, f"{SEALED}-{kind}.sealed")
        with open(path, "wb") as f:
            f.write(seal(credential, pubkey))
        return f"minted token id {token['id']} ({permission} on {BUCKET}); sealed: {path}"

    if len(plans) > 1:
        with ThreadPoolExecutor(max_workers=len(plans)) as pool:
            messages = list(pool.map(_mint_and_seal, plans))
    else:
        messages = [_mint_and_seal(plan) for plan in plans]
    for message in messages:
        print(message)


if __name__ == "__main__":
    if sys.argv[1] == "check":
        check()
    elif sys.argv[1] == "create":
        create(sys.argv[2])
    else:
        raise SystemExit("usage: repo-archive-store-bucket.py check | create OUT_DIR")
