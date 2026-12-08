#!/usr/bin/env python3
"""Mint Prism's private, write-only R2 source cache credential.

This is the shared sealed-mint implementation used by the cmux store workflows.
The dispatching host supplies a base64 DER RSA public key; only the sealed S3
credential is uploaded, and the private key never leaves that host.
"""
import importlib.util
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("store", here / "repo-archive-store-bucket.py")
store = importlib.util.module_from_spec(spec)
spec.loader.exec_module(store)

store.BUCKET = "prism-ci-cache-next"
store.PREFIX = "source-cas/v1/"
store.EXPIRE_DAYS = 30
store.RULE_ID = "prism-ci-cache-expire-old"
store.SEALED = "prism-ci-cache"
store.NOTE = "Prism CI source cache"
store.TOKENS = {
    "write": ("prism-ci-cache-writer", "Workers R2 Storage Bucket Item Write"),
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
        raise SystemExit("usage: prism-ci-cache-bucket.py check | create OUT_DIR")
