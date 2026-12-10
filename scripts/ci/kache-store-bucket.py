#!/usr/bin/env python3
"""The kache compile cache store in the cmux Cloudflare account: R2 bucket cmux-kache, objects under kache/v1/.

One trusted writer host pushes compiled crates; the other build Macs read them with a read-only key. Same mechanics as
repo-archive-store-bucket.py (whose functions this reuses): `check` reads only; `create` creates the bucket when
missing, keeps it private (no r2.dev, no custom domain), sets one lifecycle rule (objects under kache/v1/ expire after
one day, so the store rotates with the refreshed cache supply; the writer pushes again what it still builds), and mints two account-owned
tokens scoped to this bucket: Object Write for the writer, Object Read for readers. Each S3 credential is written
sealed (RSA-OAEP-SHA256) to SEAL_PUBKEY, whose private half stays on the host that dispatched the run. Nothing secret
is printed or written unsealed. Re-running mints fresh tokens.
"""
import importlib.util
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("store", here / "repo-archive-store-bucket.py")
store = importlib.util.module_from_spec(spec)
spec.loader.exec_module(store)

store.BUCKET = "cmux-kache"
store.PREFIX = "kache/v1/"
store.EXPIRE_DAYS = 1
store.RULE_ID = "kache-expire-old"
store.SEALED = "kache"
store.NOTE = "kache store"
store.TOKENS = {
    "write": ("cmux-kache-writer", "Workers R2 Storage Bucket Item Write"),
    "read": ("cmux-kache-read", "Workers R2 Storage Bucket Item Read"),
}
store.RULE = {
    "id": store.RULE_ID,
    "enabled": True,
    "conditions": {"prefix": store.PREFIX},
    "deleteObjectsTransition": {"condition": {"type": "Age", "maxAge": store.EXPIRE_DAYS * 86400}},
}

if __name__ == "__main__":
    if sys.argv[1:2] == ["check"]:
        store.check()
    elif sys.argv[1:2] == ["create"] and len(sys.argv) == 3:
        store.create(sys.argv[2])
    else:
        raise SystemExit("usage: kache-store-bucket.py check | create OUT_DIR")
