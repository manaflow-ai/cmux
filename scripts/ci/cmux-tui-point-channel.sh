#!/usr/bin/env bash
# Point cmux-tui/channels/<channel>.json at a published, daemon-tested tree:
# {"key", "commit", "binaries": {"cmux-tui-acpmux-<target>": sha256, and
# "cmux-tui-rd-<gnu target>": sha256 when the tree carries cmux-rd}}. Linux
# hosts read it to keep their daemon on the newest build by themselves
# (`acpmux host self-update`, run by their acpmux-update.timer). A tree without
# the daemon-tests.json marker is not pointed at.
#
# A windows-<name> channel names the tree's Windows acpmux instead, from the
# tree's completion-windows.json (only a dispatch with include_windows builds
# it): the Windows join line (cmux-tui/scripts/machine-join.ps1) installs from
# it.
#
# The pointer only moves forward, and fails closed: it moves when GitHub's
# compare says this commit is ahead of the one it names (or, when the API never
# answers, git finds that commit among this one's ancestors), or there is no file
# yet; behind, identical, diverged, a compare or read that fails, or a file that
# names no commit (not JSON, no or a malformed "commit") leaves it, exit 0. Every feat-cmux-next push runs this, several at
# once, so the write is a compare-and-swap on the bytes that were compared
# (upload-r2-object.py --replace-sha256, or --write-once for the first file):
# when another run wrote first, the pointer is read and compared again. No
# concurrency group serializes the runs: GitHub replaces a group's pending job
# with the next one to queue, which may be an older push's.
#
# Usage: cmux-tui-point-channel.sh <channel> <tree key>
# Env: R2_ENDPOINT and the R2 AWS_* credentials; GITHUB_SHA, GITHUB_RUN_ID,
# GITHUB_API_URL, GITHUB_REPOSITORY and GH_TOKEN (the compare).
# Caller: cmux-tui-artifacts.yml point-feat-channel and point-windows-channel.
set -euo pipefail

channel="${1:-}"
key="${2:-}"
[[ "$channel" =~ ^[a-z0-9-]+$ ]] || { echo "error: the channel is lowercase letters, digits and -" >&2; exit 2; }
[[ "$key" =~ ^[0-9a-f]{40}$ ]] || { echo "error: the tree key must be 40 lowercase hex characters" >&2; exit 2; }
script_dir="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
base="https://files.cmux.com/cmux-tui"
fetch() { # <url> <file>
  curl -fsSL --proto '=https' --connect-timeout 20 --max-time 60 -o "$2" "$1?channel=$GITHUB_RUN_ID"
}

if ! curl --head --fail --silent --proto '=https' --connect-timeout 20 --max-time 60 -o /dev/null \
    "$base/tree/$key/daemon-tests.json?channel=$GITHUB_RUN_ID"; then
  echo "Tree $key has no daemon-tests marker yet; the $channel channel stays where it is."
  exit 0
fi
if [[ "$channel" == windows-* ]]; then
  if ! fetch "$base/tree/$key/completion-windows.json" "$tmp/completion.json"; then
    echo "Tree $key has no completion-windows.json (no Windows build); the $channel channel stays where it is."
    exit 0
  fi
else
  # The marker records only that the key's daemon tests passed, and publish-tree-tested writes it on a pass
  # whether or not the tree is published yet (run 46255018654, 2026-11-29: a same-key run published 2.5 h
  # after this run's tests passed). So an unpublished tree (404) leaves the channel where it is and the job
  # green; the channel keeper points at it once it publishes. Any other failed read stays an error.
  code="$(curl -sS --proto '=https' --connect-timeout 20 --max-time 60 -o "$tmp/completion.json" -w '%{http_code}' \
    "$base/tree/$key/completion.json?channel=$GITHUB_RUN_ID" 2>/dev/null)" || code=000
  case "$code" in
    200) ;;
    404)
      echo "Tree $key is daemon-tested but not published yet (no completion.json); the $channel channel stays where it is."
      exit 0 ;;
    *)
      echo "error: could not read $base/tree/$key/completion.json (HTTP ${code:-000})" >&2
      exit 1 ;;
  esac
fi

# The commit's committer time (strict ISO 8601), or empty when git cannot read
# the commit (fetched without trees when the checkout lacks it). Lane hosts read it as "committed_at" to take the newer of this
# file and the controller's marker: feat-cmux-next lands by squash merge, so a
# later committer time is a later commit on the branch. An empty answer leaves the
# field out and hosts keep the marker-first pick.
committed_at() {
  local git_dir="${POINT_GIT_DIR:-${GITHUB_WORKSPACE:-.}}" at
  at="$(git -C "$git_dir" show -s --format=%cI "$GITHUB_SHA" 2>/dev/null)" || at=""
  # --depth=1 only in a shallow checkout: in a full clone it would write .git/shallow.
  local depth=()
  [[ "$(git -C "$git_dir" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
  if [[ -z "$at" ]] && "$script_dir/timeout.sh" 60 git -C "$git_dir" fetch --no-recurse-submodules -q --no-tags ${depth[@]+"${depth[@]}"} --filter=tree:0 origin "$GITHUB_SHA" >/dev/null 2>&1; then
    at="$(git -C "$git_dir" show -s --format=%cI "$GITHUB_SHA" 2>/dev/null)" || at=""
  fi
  echo "$at"
}
COMMITTED_AT="$(committed_at)"
export COMMITTED_AT

# Exit 10 from the reader: a windows-* tree with no acpmux (its companion build is optional).
status=0
python3 - "$key" "$tmp/completion.json" "$channel" "$tmp/signed-payload.json" > "$tmp/channel.json" <<'PY' || status=$?
import json, os, re, sys, time
from datetime import datetime
key, path, channel, signed_out = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
completion = json.load(open(path))
if completion.get("key") != key or not isinstance(completion.get("binaries"), dict):
    raise SystemExit(f"error: the completion.json of tree {key} names another key or no binaries")
binaries = {
    name: digest
    for name, digest in completion["binaries"].items()
    if (name.startswith("cmux-tui-acpmux-") or re.fullmatch(r"cmux-tui-rd-(x86_64|aarch64)-unknown-linux-gnu", name))
    and isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)
}
signed_binaries = dict(binaries)
for name, digest in completion["binaries"].items():
    if (re.fullmatch(r"cmux-tui-(x86_64|aarch64)-unknown-linux-(musl|gnu)", name)
            or name == "cmux-tui-x86_64-pc-windows-gnu.exe") and isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest):
        signed_binaries[name] = digest
if not any(name.startswith("cmux-tui-acpmux-") for name in binaries) and channel.startswith("windows-"):
    sys.exit(10)
if not any(name.startswith("cmux-tui-acpmux-") for name in binaries):
    raise SystemExit(f"error: tree {key} lists no acpmux binaries")
doc = {"key": key, "commit": os.environ["GITHUB_SHA"], "binaries": binaries}
now = int(time.time())
signed_doc = {
    "schema": 1,
    "purpose": "cmux-acpmux-channel",
    "channel": channel,
    "published_at": now,
    "expires_at": now + 7 * 86400,
    "key": key,
    "commit": os.environ["GITHUB_SHA"],
    "binaries": signed_binaries,
}
at = os.environ.get("COMMITTED_AT", "").strip()
try:
    if datetime.fromisoformat(at.replace("Z", "+00:00")).tzinfo is not None:
        doc["committed_at"] = at
        signed_doc["committed_at"] = at
except ValueError:
    pass
with open(signed_out, "w") as f:
    json.dump(signed_doc, f, sort_keys=True, separators=(",", ":"))
print(json.dumps(doc, indent=2, sort_keys=True))
PY
if [[ "$status" == 10 ]]; then
  echo "Tree $key's Windows build has no acpmux (an optional companion); the $channel channel stays where it is."
  exit 0
fi
[[ "$status" == 0 ]] || exit "$status"

# The channel's current file, read again on every attempt (a new query, so no
# cache answers it): "absent", "ok" with $tmp/current.json, or "unreadable".
read_current() { # <attempt>
  local code
  rm -f "$tmp/current.json"
  code="$(curl -sSL --proto '=https' --connect-timeout 20 --max-time 60 -o "$tmp/current.json" -w '%{http_code}' \
    "$base/channels/$channel.json?channel=$GITHUB_RUN_ID-$1" 2>/dev/null)" || code=000
  case "$code" in
    200) echo ok ;;
    404) echo absent ;;
    *) echo "unreadable ($code)" ;;
  esac
}

# What GitHub's compare says of this commit against <commit>: ahead, behind,
# identical, diverged, or empty when it could not be asked. The API is asked
# three times; when it never answers, git answers "ahead" when <commit> is an
# ancestor of this commit in the branch's history (fetched commits only, no
# trees). The 2026-11-24 feat-cmux-next channel stood 11 hours on one
# daemon-tested tree whose point found the compare unavailable: the API's
# answer is not the only proof of ancestry. A shallow fetch can only hide an
# ancestor, never invent one, so the fallback still fails closed.
api_compare_status() { # <commit>
  curl -fsSL --proto '=https' --connect-timeout 20 --max-time 30 -H "Authorization: Bearer $GH_TOKEN" \
      -H 'Accept: application/vnd.github+json' \
      "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/compare/$1...$GITHUB_SHA" 2>/dev/null |
    python3 -c 'import json,sys; print(json.load(sys.stdin).get("status", ""))' 2>/dev/null || true
}
compare_status() { # <commit>
  local answer try git_dir="${POINT_GIT_DIR:-${GITHUB_WORKSPACE:-.}}"
  for try in 1 2 3; do
    answer="$(api_compare_status "$1")"
    case "$answer" in ahead | behind | identical | diverged) echo "$answer"; return ;; esac
    [[ "$try" == 3 ]] || sleep "${POINT_COMPARE_RETRY_SLEEP:-10}"
  done
  echo "GitHub's compare of $1...$GITHUB_SHA did not answer; asking git." >&2
  depth=()
  [[ "$(git -C "$git_dir" rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=5000)
  if "$script_dir/timeout.sh" 120 git -C "$git_dir" fetch --no-recurse-submodules -q --no-tags --filter=tree:0 ${depth[@]+"${depth[@]}"} origin "$GITHUB_SHA" >/dev/null 2>&1 &&
    git -C "$git_dir" merge-base --is-ancestor "$1" "$GITHUB_SHA" 2>/dev/null; then
    echo ahead
  fi
}

if [[ -n "${SIGNING_KEY:-}" ]]; then
  repo_root="${CMUX_POINT_REPO_ROOT:-$(cd "$script_dir/../.." && pwd)}"
  ptr="${CMUX_WEB_OTA_POINTER:-$repo_root/scripts/cmux-next/web-ota-pointer.py}"
  keys_file="${CMUX_CHANNEL_KEYS:-$repo_root/Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json}"
  (umask 077; printf '%s\n' "$SIGNING_KEY" > "$tmp/signing-key.pem")
  python3 "$ptr" sign --payload "$tmp/signed-payload.json" --key "$tmp/signing-key.pem" --keys "$keys_file" --out "$tmp/channel.signed.json"
  rm -f "$tmp/signing-key.pem"
  python3 "$ptr" verify --pointer "$tmp/channel.signed.json" --keys "$keys_file" --channel "$channel" --purpose cmux-acpmux-channel >/dev/null
fi

read_current_signed() { # <attempt>
  local code
  rm -f "$tmp/current-signed.json"
  code="$(curl -sSL --proto '=https' --connect-timeout 20 --max-time 60 -o "$tmp/current-signed.json" -w '%{http_code}' \
    "$base/channels/$channel.signed.json?channel=$GITHUB_RUN_ID-signed-$1" 2>/dev/null)" || code=000
  case "$code" in
    200) echo ok ;;
    404) echo absent ;;
    *) echo "unreadable ($code)" ;;
  esac
}

publish_signed_channel() {
  [[ -f "$tmp/channel.signed.json" ]] || return 0
  local upload_signed=(python3 "$script_dir/upload-r2-object.py" --file "$tmp/channel.signed.json" --endpoint-url "$R2_ENDPOINT"
    --bucket cmux-binaries --key "cmux-tui/channels/$channel.signed.json"
    --cache-control "no-cache, no-store, must-revalidate" --content-type application/json --conflict-exit-code 3)
  local new_hybrid attempt state info current_signed current_hybrid status rc
  new_hybrid="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("1" if any(s.get("alg")=="ml-dsa-87" for s in d.get("signatures",[])) else "0")' "$tmp/channel.signed.json" 2>/dev/null || echo 0)"
  for attempt in 1 2 3 4 5; do
    state="$(read_current_signed "$attempt")"
    local mode=()
    case "$state" in
      absent) mode=(--write-once) ;;
      ok)
        info="$(python3 -c '
import base64, json, sys
try:
    env = json.load(open(sys.argv[1]))
    payload = json.loads(base64.b64decode(env["payload"]))
    commit = payload.get("commit", "")
    hybrid = "1" if any(s.get("alg") == "ml-dsa-87" for s in env.get("signatures", [])) else "0"
    print(f"{commit} {hybrid}")
except Exception:
    print(" 0")
' "$tmp/current-signed.json" 2>/dev/null || echo " 0")"
        current_signed="${info%% *}"
        current_hybrid="${info##* }"
        if [[ ! "$current_signed" =~ ^[0-9a-f]{40}$ ]]; then
          echo "The signed $channel channel names no commit this run can compare with; left as it is."
          return 0
        fi
        if [[ "$current_hybrid" == "1" && "$new_hybrid" != "1" ]]; then
          echo "The signed $channel channel already carries an ML-DSA-87 signature and this run has none; refusing downgrade."
          return 0
        fi
        if [[ "$current_signed" == "$GITHUB_SHA" ]]; then
          if [[ "$current_hybrid" == "1" || "$new_hybrid" != "1" ]]; then
            echo "The signed $channel channel already names $GITHUB_SHA."
            return 0
          fi
        else
          status="$(compare_status "$current_signed")"
          if [[ "$status" != ahead ]]; then
            echo "The signed $channel channel names $current_signed, and $GITHUB_SHA is not ahead of it (compare: ${status:-unavailable}); left as it is."
            return 0
          fi
        fi
        mode=(--replace-sha256 "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$tmp/current-signed.json")")
        ;;
      *)
        echo "The signed $channel channel could not be read ($state); left as it is."
        return 0
        ;;
    esac
    rc=0
    "${upload_signed[@]}" "${mode[@]}" || rc=$?
    if [[ "$rc" == 0 ]]; then
      return 0
    fi
    [[ "$rc" == 3 ]] || return "$rc"
    echo "Another run moved the signed $channel channel first; reading it again."
  done
  echo "The signed $channel channel kept changing under this run; left as it is (the next push moves it)."
}

upload=(python3 "$script_dir/upload-r2-object.py" --file "$tmp/channel.json" --endpoint-url "$R2_ENDPOINT"
  --bucket cmux-binaries --key "cmux-tui/channels/$channel.json"
  --cache-control "no-cache, no-store, must-revalidate" --content-type application/json --conflict-exit-code 3)
for attempt in 1 2 3 4 5; do
  state="$(read_current "$attempt")"
  case "$state" in
    absent) mode=(--write-once) ;;
    ok)
      current="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("commit", ""))' "$tmp/current.json" 2>/dev/null || true)"
      if [[ ! "$current" =~ ^[0-9a-f]{40}$ ]]; then
        echo "The $channel channel names no commit this run can compare with; left as it is."
        exit 0
      fi
      if [[ "$current" == "$GITHUB_SHA" ]]; then
        publish_signed_channel
        echo "The $channel channel already names $GITHUB_SHA."
        exit 0
      fi
      status="$(compare_status "$current")"
      if [[ "$status" != ahead ]]; then
        echo "The $channel channel names $current, and $GITHUB_SHA is not ahead of it (compare: ${status:-unavailable}); left as it is."
        exit 0
      fi
      mode=(--replace-sha256 "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$tmp/current.json")")
      ;;
    *)
      echo "The $channel channel could not be read ($state); left as it is."
      exit 0
      ;;
  esac
  rc=0
  "${upload[@]}" "${mode[@]}" || rc=$?
  if [[ "$rc" == 0 ]]; then
    publish_signed_channel
    echo "The $channel channel now names tree $key (commit $GITHUB_SHA)."
    exit 0
  fi
  [[ "$rc" == 3 ]] || exit "$rc"
  echo "Another run moved the $channel channel first; reading it again."
done
echo "The $channel channel kept changing under this run; left as it is (the next push moves it)."
