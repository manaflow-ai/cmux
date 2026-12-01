#!/usr/bin/env python3
"""An expiring, bucket-scoped R2 credential for one CI run, minted with the account's Cloudflare API token.

Leo, 2026-11-29: "i hope we dogfood the autocloud on the new dedicated servers hard so we can swap our backend off
freestyle if they get outages"

None of the repo's long-lived CF_R2_* keys can write cmux-fleet-artifacts (environment `artifacts` reads it,
`cmux-next-vm-image-dev` gets 403 AccessDenied on every PUT), so every roll's qcow2/rootfs export and every
cmux-vmd host bundle publish has failed since 2026-11-25. Rather than a new long-lived write key, a job in the
billing-e2e environment (the one repo-archive-store.yml and leo-session-archive-bucket.yml mint tokens from) mints
an account-owned token with Object Read and Write on that one bucket that expires by itself after --ttl-minutes,
and revokes it when the job ends.

  mint   --bucket B --name N [--ttl-minutes 120] [--probe-key K]
         Appends AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION and R2_ENDPOINT to $GITHUB_ENV (the
         secret masked first) and token_id to $GITHUB_OUTPUT. With --probe-key, waits until a PUT of that key
         succeeds (a new token takes seconds to reach R2); the 5-byte probe object is left, overwritten each run.
  revoke --id TOKEN_ID      Deletes the token (absent is fine: it may have expired).

S3 credential: access key = token id, secret = sha256 of the token value (Cloudflare's R2 rule). The token value is
never printed. Needs CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import deadline_http  # noqa: E402  (scripts/ci: every call ends by its deadline)

PERMISSIONS = ("Workers R2 Storage Bucket Item Write", "Workers R2 Storage Bucket Item Read")
BUCKET_RE = re.compile(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]")


class CloudflareError(RuntimeError):
    def __init__(self, method, path, status, codes=()):
        self.status = status
        super().__init__(f"Cloudflare {method} {path}: HTTP {status} {list(codes)}")


def account() -> str:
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


def token_request(*, acct: str, bucket: str, name: str, group_ids: list[str], now: dt.datetime, ttl_minutes: int):
    """The POST tokens body: the given permission groups on one bucket only, expiring after ttl_minutes."""
    if not BUCKET_RE.fullmatch(bucket):
        raise RuntimeError(f"bad bucket name {bucket!r}")
    if not 5 <= ttl_minutes <= 360:
        raise RuntimeError("--ttl-minutes must be 5..360")
    expires = (now + dt.timedelta(minutes=ttl_minutes)).replace(microsecond=0)
    return {
        "name": name,
        "expires_on": expires.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "policies": [{"effect": "allow", "permission_groups": [{"id": g} for g in group_ids],
                      "resources": {f"com.cloudflare.edge.r2.bucket.{acct}_default_{bucket}": "*"}}],
    }


def s3_secret(token_value: str) -> str:
    return hashlib.sha256(token_value.encode()).hexdigest()


def append(path_var: str, lines: list[str]) -> None:
    path = os.environ.get(path_var)
    if not path:
        raise RuntimeError(f"{path_var} is not set (run this in a GitHub Actions step)")
    with open(path, "a", encoding="utf-8") as f:
        for line in lines:
            if "\n" in line:
                raise RuntimeError("refusing a multi-line value")
            f.write(line + "\n")


def probe(endpoint: str, bucket: str, key: str, access_key: str, secret_key: str, deadline_s: int = 90) -> None:
    env = dict(os.environ, AWS_ACCESS_KEY_ID=access_key, AWS_SECRET_ACCESS_KEY=secret_key)
    presign = [sys.executable, str(HERE / "r2-presign.py"), "--endpoint-url", endpoint, "--bucket", bucket,
               "--key", key, "--expires", "600"]
    end = time.monotonic() + deadline_s
    code = ""
    while True:
        url = subprocess.run(presign + ["--method", "PUT"], env=env, check=True, capture_output=True, text=True).stdout.strip()
        code = subprocess.run(["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", "-X", "PUT",
                               "--data-binary", "probe", url], capture_output=True, text=True).stdout.strip()
        if code.startswith("2"):
            break
        if time.monotonic() > end:
            raise RuntimeError(f"the new token still cannot PUT {bucket}/{key} after {deadline_s}s (last HTTP {code})")
        time.sleep(5)
    print(f"probe PUT {bucket}/{key}: HTTP {code}")


def mint(args) -> None:
    acct = account()
    try:
        api(f"r2/buckets/{args.bucket}")
    except CloudflareError as error:
        raise RuntimeError(f"bucket {args.bucket} is not readable in this account (HTTP {error.status})") from None
    groups = api("tokens/permission_groups")
    ids = []
    for permission in PERMISSIONS:
        group = next((g for g in groups if g.get("name") == permission), None)
        if not group:
            raise RuntimeError(f"no permission group named {permission!r}")
        ids.append(group["id"])
    body = token_request(acct=acct, bucket=args.bucket, name=args.name, group_ids=ids,
                         now=dt.datetime.now(dt.timezone.utc), ttl_minutes=args.ttl_minutes)
    token = api("tokens", "POST", body)
    secret = s3_secret(token["value"])
    print(f"::add-mask::{token['value']}")
    print(f"::add-mask::{secret}")
    endpoint = f"https://{acct}.r2.cloudflarestorage.com"
    append("GITHUB_OUTPUT", [f"token_id={token['id']}"])
    append("GITHUB_ENV", [f"AWS_ACCESS_KEY_ID={token['id']}", f"AWS_SECRET_ACCESS_KEY={secret}",
                          "AWS_DEFAULT_REGION=auto", f"R2_ENDPOINT={endpoint}"])
    print(f"minted token id {token['id']} (Object Read and Write on {args.bucket} only, expires {body['expires_on']})")
    if args.probe_key:
        probe(endpoint, args.bucket, args.probe_key, token["id"], secret)


def revoke(args) -> None:
    if not re.fullmatch(r"[a-f0-9]{32}", args.id or ""):
        print(f"no token id to revoke ({args.id!r})")
        return
    try:
        api(f"tokens/{args.id}", "DELETE")
        print(f"revoked token {args.id}")
    except CloudflareError as error:
        if error.status != 404:
            raise
        print(f"token {args.id} already gone")


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("mint")
    m.add_argument("--bucket", required=True)
    m.add_argument("--name", required=True)
    m.add_argument("--ttl-minutes", type=int, default=120)
    m.add_argument("--probe-key", default="")
    r = sub.add_parser("revoke")
    r.add_argument("--id", default="")
    args = parser.parse_args(argv)
    try:
        (mint if args.cmd == "mint" else revoke)(args)
    except (RuntimeError, CloudflareError) as error:
        print(f"::error title=r2 ephemeral token::{error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
