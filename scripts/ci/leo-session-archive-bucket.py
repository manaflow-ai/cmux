#!/usr/bin/env python3
"""Leo's session archive bucket (ask-a7a0aa9b7b) in the cmux Cloudflare account.

Leo: "let's go ahead we already have access to the keys and such. it... should probably be under the cmux
cloudflare account. just isolate it to me and we can compress stuff so we can read it later"

`check` reads only: what the token can do, and whether the bucket exists and is private.
`create` creates cmux-leo-session-archive when missing, keeps it private (no r2.dev, no custom domain) with no
expiring lifecycle rule, mints an account-owned token with Object Read and Write on that bucket only, derives its
S3 credential (access key = token id, secret = sha256 of the token value) and writes it sealed (RSA-OAEP-SHA256)
to SEAL_PUBKEY, a base64 DER public key whose private half lives only on the fleet controller. Nothing secret is
printed or written unsealed: the credential goes to openssl's stdin.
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

BUCKET = "cmux-leo-session-archive"
TOKEN_NAME = f"{BUCKET}-controller"
PERMISSION = "Workers R2 Storage Bucket Item Write"
# Minting the bucket-scoped token reads tokens/permission_groups and POSTs tokens: the workflow's
# CLOUDFLARE_API_TOKEN (environment billing-e2e) needs this account permission. Without it Cloudflare answers
# HTTP 403 [9109] ("Unauthorized to access requested resource").
MINT_SCOPE = "Account > Account API Tokens > Edit"
MINT_MISSING = (f"CLOUDFLARE_API_TOKEN (environment billing-e2e) cannot mint the {BUCKET} credential: it lacks "
                f"{MINT_SCOPE!r} (Cloudflare 403 [9109] on tokens/permission_groups). Add that permission to the "
                "token in the Cloudflare dashboard (or store a token that has it), then dispatch again; the bucket "
                "step needs nothing else.")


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


def assert_private():
    with ThreadPoolExecutor(max_workers=3) as pool:
        managed_fut = pool.submit(api, f"r2/buckets/{BUCKET}/domains/managed")
        custom_fut = pool.submit(api, f"r2/buckets/{BUCKET}/domains/custom")
        lifecycle_fut = pool.submit(api, f"r2/buckets/{BUCKET}/lifecycle")
        managed = managed_fut.result()
        custom = custom_fut.result().get("domains", [])
        rules = (lifecycle_fut.result() or {}).get("rules", [])
    if managed.get("enabled"):
        api(f"r2/buckets/{BUCKET}/domains/managed", "PUT", {"enabled": False})
        print("r2.dev was on; turned it off")
    if custom:
        raise RuntimeError(f"{BUCKET} has {len(custom)} custom domain(s); Leo's archive must have none")
    keep = [r for r in rules if not r.get("deleteObjectsTransition")]
    if len(keep) != len(rules):
        api(f"r2/buckets/{BUCKET}/lifecycle", "PUT", {"rules": keep})
        print(f"removed {len(rules) - len(keep)} expiring lifecycle rule(s)")
    print(f"{BUCKET}: r2.dev off, no custom domain, no expiring lifecycle rule ({len(keep)} other rule(s))")


def can_mint():
    """True when the token can read permission groups and tokens, which `create` needs before it writes."""
    with ThreadPoolExecutor(max_workers=2) as pool:
        groups_fut = pool.submit(can, "tokens/permission_groups")
        tokens_fut = pool.submit(can, "tokens?per_page=1")
        return groups_fut.result() == "yes" and tokens_fut.result() == "yes"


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
    if groups != "yes" or tokens != "yes":
        print(f"::warning::{MINT_MISSING}")
    if exists:
        assert_private()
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


def create(out):
    pubkey = os.environ.get("SEAL_PUBKEY", "")
    if not pubkey:
        raise RuntimeError("SEAL_PUBKEY (base64 DER RSA public key) is required to mint the credential")
    acct = account()
    if not can_mint():  # before any write: say what is missing instead of a bare 403 halfway through
        print(f"::error::{MINT_MISSING}")
        raise SystemExit(1)
    if bucket_exists():
        print(f"{BUCKET}: exists")
    else:
        api("r2/buckets", "POST", {"name": BUCKET})
        print(f"{BUCKET}: created")
    assert_private()
    groups = api("tokens/permission_groups")
    group = next((g for g in groups if g.get("name") == PERMISSION), None)
    if not group:
        raise RuntimeError(f"no permission group named {PERMISSION!r}")
    token = api("tokens", "POST", {
        "name": TOKEN_NAME,
        "policies": [{"effect": "allow", "permission_groups": [{"id": group["id"]}],
                      "resources": {f"com.cloudflare.edge.r2.bucket.{acct}_default_{BUCKET}": "*"}}]})
    credential = json.dumps({
        "endpoint": f"https://{acct}.r2.cloudflarestorage.com",
        "bucket": BUCKET,
        "access_key_id": token["id"],
        "secret_access_key": hashlib.sha256(token["value"].encode()).hexdigest(),
        "note": f"ask-a7a0aa9b7b: Object Read and Write on {BUCKET} only (account token {TOKEN_NAME})",
    }).encode()
    with open(out, "wb") as f:
        f.write(seal(credential, pubkey))
    print(f"minted token id {token['id']} ({PERMISSION} on {BUCKET}); sealed credential: {out}")


if __name__ == "__main__":
    if sys.argv[1] == "check":
        check()
    elif sys.argv[1] == "create":
        create(sys.argv[2])
    else:
        raise SystemExit("usage: leo-session-archive-bucket.py check | create OUT")
