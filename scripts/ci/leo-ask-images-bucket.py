#!/usr/bin/env python3
"""The bucket for the images Leo pastes into his asks (ask c-ee18297812), in the cmux Cloudflare account.

Leo, 2026-11-30, on an ask whose two screenshots existed only on the Mac that heard it: "i dont know you guys have to
store pointers to these better"

leo-asks (leo-workspace tools/ask_image_store.py) uploads every image it captures to cmux-leo-ask-images,
content-addressed as sha256/<sha>.<ext>, and the ask record keeps that pointer, so a lane on any host can read it.

`check` reads only: what the token can do, and whether the bucket exists and is private.
`create` creates cmux-leo-ask-images when missing, keeps it private (no r2.dev, no custom domain) with no expiring
lifecycle rule, and mints two account-owned tokens scoped to that bucket only: a writer (Object Read and Write) for
the capture Macs and a reader (Object Read) for lane VMs and every other reader. Each S3 credential (access key =
token id, secret = sha256 of the token value) is written sealed (RSA-OAEP-SHA256) to SEAL_PUBKEY, a base64 DER public
key whose private half lives only where the credentials are installed. Nothing secret is printed or written unsealed:
each credential goes to openssl's stdin.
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

BUCKET = "cmux-leo-ask-images"
# (token name suffix, Cloudflare permission group, who installs it)
TOKENS = (
    ("writer", "Workers R2 Storage Bucket Item Write", "the Macs that capture Leo's asks"),
    ("reader", "Workers R2 Storage Bucket Item Read", "lane VMs and every other reader"),
)
# Minting the bucket-scoped token reads tokens/permission_groups and POSTs tokens: the workflow's
# CLOUDFLARE_API_TOKEN (environment billing-e2e) needs this account permission. Without it Cloudflare answers
# HTTP 403 [9109] ("Unauthorized to access requested resource").
MINT_SCOPE = "Account > Account API Tokens > Edit"
MINT_MISSING = (f"CLOUDFLARE_API_TOKEN (environment billing-e2e) cannot mint the {BUCKET} credentials: it lacks "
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


def assert_private():
    managed = api(f"r2/buckets/{BUCKET}/domains/managed")
    if managed.get("enabled"):
        api(f"r2/buckets/{BUCKET}/domains/managed", "PUT", {"enabled": False})
        print("r2.dev was on; turned it off")
    custom = api(f"r2/buckets/{BUCKET}/domains/custom").get("domains", [])
    if custom:
        raise RuntimeError(f"{BUCKET} has {len(custom)} custom domain(s); Leo's ask images must have none")
    rules = (api(f"r2/buckets/{BUCKET}/lifecycle") or {}).get("rules", [])
    keep = [r for r in rules if not r.get("deleteObjectsTransition")]
    if len(keep) != len(rules):
        api(f"r2/buckets/{BUCKET}/lifecycle", "PUT", {"rules": keep})
        print(f"removed {len(rules) - len(keep)} expiring lifecycle rule(s)")
    print(f"{BUCKET}: r2.dev off, no custom domain, no expiring lifecycle rule ({len(keep)} other rule(s))")


def can_mint():
    """True when the token can read permission groups and tokens, which `create` needs before it writes."""
    return can("tokens/permission_groups") == "yes" and can("tokens?per_page=1") == "yes"


def check():
    print(f"bucket list: {can('r2/buckets?per_page=1')}")
    groups, tokens = can("tokens/permission_groups"), can("tokens?per_page=1")
    print(f"token permission groups: {groups}")
    print(f"account tokens: {tokens}")
    if groups != "yes" or tokens != "yes":
        print(f"::warning::{MINT_MISSING}")
    if bucket_exists():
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


def create(out_dir):
    pubkey = os.environ.get("SEAL_PUBKEY", "")
    if not pubkey:
        raise RuntimeError("SEAL_PUBKEY (base64 DER RSA public key) is required to mint the credentials")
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
    for role, permission, holder in TOKENS:
        group = next((g for g in groups if g.get("name") == permission), None)
        if not group:
            raise RuntimeError(f"no permission group named {permission!r}")
        name = f"{BUCKET}-{role}"
        token = api("tokens", "POST", {
            "name": name,
            "policies": [{"effect": "allow", "permission_groups": [{"id": group["id"]}],
                          "resources": {f"com.cloudflare.edge.r2.bucket.{acct}_default_{BUCKET}": "*"}}]})
        credential = json.dumps({
            "endpoint": f"https://{acct}.r2.cloudflarestorage.com",
            "bucket": BUCKET,
            "access_key_id": token["id"],
            "secret_access_key": hashlib.sha256(token["value"].encode()).hexdigest(),
            "note": f"ask c-ee18297812: {permission} on {BUCKET} only (account token {name}), for {holder}",
        }).encode()
        out = Path(out_dir) / f"leo-ask-images-{role}.sealed"
        with open(out, "wb") as f:
            f.write(seal(credential, pubkey))
        print(f"minted token id {token['id']} ({permission} on {BUCKET}); sealed credential: {out}")


if __name__ == "__main__":
    if sys.argv[1] == "check":
        check()
    elif sys.argv[1] == "create":
        create(sys.argv[2])
    else:
        raise SystemExit("usage: leo-ask-images-bucket.py check | create OUT_DIR")
