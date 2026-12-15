#!/usr/bin/env bash
# codesign-retry.sh ARGS...: codesign ARGS, run again when only Apple's timestamp service failed.
#
# A Developer ID signature with --timestamp asks Apple's timestamp server for a secure timestamp. When that
# server does not answer, codesign exits 1 with "The timestamp service is not available." or "A timestamp
# was expected but was not found." and the whole signing step fails: nightly-next runs 43587666320 (the
# app), 43595656749 (WebRTC.framework) and 43649298848 (libvk_swiftshader.dylib, sign-cef.sh), 2026-11-14,
# each a red nightly and up to 63 min more until the next one published. Every caller passes --force, so
# signing again is the same signature; any other failure exits at once with codesign's own status.
#
# A lossy line is not an outage: on 2026-12-14 the office line dropped about one request in three for an hour, the
# timestamp server missed one helper's signature four times in a row, and every NIGHTLY publish path failed Codesign
# apps three runs in a row at the old 4 tries. Eight tries ride that out; the cap keeps them from waiting minutes apart.
#
# A signing Mac whose own line is lossy runs a loopback relay (cmuxterm-hq build-fleet/github-egress/
# apple-timestamp-relay.py) that sends the timestamp request through the egress exits. codesign has no proxy setting,
# so the wrapper points --timestamp at the relay on odd tries and at Apple directly on even ones: a dead relay or a
# dead exit costs one try, never the signature.
#
# Env: CMUX_CODESIGN_TOOL (default /usr/bin/codesign; tests), CMUX_CODESIGN_TIMESTAMP_TRIES (default 8),
# CMUX_CODESIGN_RETRY_DELAY seconds before the first retry, doubled each time (default 15) up to
# CMUX_CODESIGN_RETRY_MAX_DELAY (default 60), CMUX_CODESIGN_TIMESTAMP_URL (the relay's URL; default: the local relay
# when its /health answers, "none" to always ask Apple directly).
set -uo pipefail

tool="${CMUX_CODESIGN_TOOL:-/usr/bin/codesign}"
tries="${CMUX_CODESIGN_TIMESTAMP_TRIES:-8}"
delay="${CMUX_CODESIGN_RETRY_DELAY:-15}"
max_delay="${CMUX_CODESIGN_RETRY_MAX_DELAY:-60}"
relay="${CMUX_CODESIGN_TIMESTAMP_URL:-}"
if [[ -z "$relay" ]] && curl -fsS -m 2 http://127.0.0.1:18451/health >/dev/null 2>&1; then
  relay=http://127.0.0.1:18451/ts01
fi
[[ "$relay" != none ]] || relay=""
# Under concurrent signing on one host, each signing job imports the same Developer ID identity
# into its own per-job keychain in the shared user search list. Pin codesign to this job's own
# active CI signing keychain when the caller did not pass --keychain and is not ad-hoc signing
# (--sign -), so a sibling job creating or deleting its keychain never hijacks or invalidates
# this job's signatures.
has_keychain=0
adhoc_sign=0
prev=""
for a in "$@"; do
  case "$a" in
    --keychain|--keychain=*) has_keychain=1 ;;
    --sign=-|-s-) adhoc_sign=1 ;;
  esac
  if [[ "$prev" == "--sign" || "$prev" == "-s" ]] && [[ "$a" == "-" ]]; then
    adhoc_sign=1
  fi
  prev="$a"
done
pin_keychain=()
if (( ! has_keychain && ! adhoc_sign )); then
  kc_state="${CMUX_SIGNING_KEYCHAIN_STATE_DIR:-${RUNNER_TEMP:+$RUNNER_TEMP/cmux-signing-keychain}}"
  if [[ -n "$kc_state" && -d "$kc_state" ]]; then
    kc_found=()
    for pf in "$kc_state"/*.password; do
      [[ -f "$pf" ]] || continue
      kc_found+=("${pf##*/}")
    done
    if (( ${#kc_found[@]} == 1 )); then
      kc_name="${kc_found[0]%.password}"
      kc_dir="${CMUX_KEYCHAIN_DIR:-$HOME/Library/Keychains}"
      if [[ -e "$kc_dir/$kc_name-db" ]]; then
        pin_keychain=(--keychain "$kc_dir/$kc_name-db")
      elif [[ -e "$kc_dir/$kc_name" ]]; then
        pin_keychain=(--keychain "$kc_dir/$kc_name")
      else
        pin_keychain=(--keychain "$kc_name")
      fi
    fi
  fi
fi

err="$(mktemp "${TMPDIR:-/tmp}/codesign-retry.XXXXXX")" || exit 1
trap 'rm -f "$err"' EXIT

for ((attempt = 1; ; attempt++)); do
  args=(${pin_keychain[@]+"${pin_keychain[@]}"} "$@")
  if [[ -n "$relay" ]] && (( attempt % 2 == 1 )); then
    for i in "${!args[@]}"; do [[ "${args[$i]}" != --timestamp ]] || args[$i]="--timestamp=$relay"; done
  fi
  "$tool" "${args[@]}" 2>"$err"
  status=$?
  cat "$err" >&2
  [[ $status -ne 0 ]] || exit 0
  if (( attempt < tries )) \
    && grep -qE 'The timestamp service is not available|A timestamp was expected but was not found' "$err"; then
    echo "warning: codesign: Apple's timestamp service failed (try $attempt of $tries); signing again in ${delay}s" >&2
    sleep "$delay"
    delay=$((delay * 2 > max_delay ? max_delay : delay * 2))
    continue
  fi
  exit "$status"
done
