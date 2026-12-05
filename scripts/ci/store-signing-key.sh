#!/usr/bin/env bash
# The App Store signing key for one build step (nightly.yml build-nightly-app "Build the web bundles
# (cmux-next)", release.yml build-sign-notarize "Provide the cmux-next web bundles").
#   start  write $STORE_SIGNING_KEY (secret CMUX_STORE_SIGNING_KEY, PEM ed25519) to
#          $RUNNER_TEMP/cmux-store-signing-key/key.pem, mode 0600, in a 0700 folder; no key, no file.
#   stop   delete that folder. The step runs it from an EXIT trap.
# The caller exports CMUX_STORE_SIGNING_KEY_FILE when the file is not empty; sync-app-runtime.sh --store
# then signs cmux's own store packages (store-package-sign.py). The key is never printed.
set -euo pipefail
dir="${RUNNER_TEMP:?RUNNER_TEMP is required}/cmux-store-signing-key"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
case "${1:-}" in
  start)
    rm -rf "$dir"
    if [ -z "${STORE_SIGNING_KEY:-}" ]; then
      echo "store signing key: not set for this job; the store packages ship unsigned (Unverified)"
      exit 0
    fi
    (
      umask 077
      mkdir -p "$dir"
      printf '%s\n' "$STORE_SIGNING_KEY" > "$dir/key.pem"
    )
    chmod 600 "$dir/key.pem"
    # A malformed, wrong-type, or rotated secret must take the same keyless path
    # as an unset secret. The build can still publish an unsigned package, while
    # the warning below makes the signing outage visible without leaking key data.
    if ! python3 - "$dir/key.pem" "$repo/cmux-tui/crates/cmux-tui-core/src/apps/store-keys.json" <<'PY'
import base64
import hashlib
import json
import subprocess
import sys

key_path, keys_path = sys.argv[1:]
try:
    result = subprocess.run(
        ["openssl", "pkey", "-in", key_path, "-pubout", "-outform", "DER"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    der = result.stdout
    prefix = bytes.fromhex("302a300506032b6570032100")
    if result.returncode or not der.startswith(prefix) or len(der) != len(prefix) + 32:
        raise ValueError("not Ed25519")
    raw = der[len(prefix):]
    key_id = hashlib.sha256(raw).hexdigest()[:16]
    keys = json.load(open(keys_path, encoding="utf-8"))
    if not any(
        entry.get("id") == key_id
        and base64.b64decode(entry.get("ed25519", ""), validate=True) == raw
        for entry in keys.get("keys", [])
    ):
        raise ValueError("key is not pinned")
except (OSError, ValueError, json.JSONDecodeError, KeyError, TypeError):
    raise SystemExit(1)
PY
    then
      echo "::warning title=Store signing key::CMUX_STORE_SIGNING_KEY is not an approved Ed25519 private key; the store packages ship unsigned (Unverified)"
      rm -rf "$dir"
      exit 0
    fi
    echo "store signing key: written for this step (0600)"
    ;;
  stop)
    rm -rf "$dir"
    ;;
  *)
    echo "usage: store-signing-key.sh start|stop" >&2
    exit 2
    ;;
esac
