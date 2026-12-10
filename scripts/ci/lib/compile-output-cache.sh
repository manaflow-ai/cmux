#!/usr/bin/env bash
# Optional installed compile-output adapter. The producer and its status remain the caller's.
# shellcheck shell=bash
cmux_compile_cache_run() (
  local recipe="$1" source_root="$2" output_dir="$3" required_output="$4"
  shift 4
  [[ "${1:-}" == -- ]] || return 2
  shift
  local helper="${CMUX_COMPILE_CACHE_HELPER:-}" state_file status=0
  local timeout_seconds="${CMUX_COMPILE_CACHE_TIMEOUT_SECONDS:-120}"
  local timeout_script
  timeout_script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/timeout.sh"
  # Only a runner-managed local executable is accepted. No URL, shell expression or download.
  if [[ "$helper" != /* || ! -f "$helper" || ! -x "$helper" || ! "$timeout_seconds" =~ ^[1-9][0-9]{0,2}$ ]]; then
    "$@"
    return $?
  fi
  state_file="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-compile-cache.XXXXXX")" || {
    "$@"
    return $?
  }
  trap 'rm -f -- "$state_file"' EXIT
  local args=(--protocol 1 --recipe "$recipe" --source-root "$source_root" --output-dir "$output_dir"
              --required-output "$required_output" --state-file "$state_file" -- "$@")
  local restore_status=0
  bash "$timeout_script" --kill-after=5 "$timeout_seconds" "$helper" restore "${args[@]}" || restore_status=$?
  case "$restore_status" in 130|143) return "$restore_status" ;; esac
  if (( restore_status == 0 )); then
    # The adapter verifies identity and bytes before atomic restore. A missing product is still a miss.
    if [[ -e "$output_dir/$required_output" ]] &&
      [[ -n "$(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      echo "compile-output-cache: hit ($recipe)"
      return 0
    fi
  fi
  echo "compile-output-cache: miss ($recipe); running producer"
  "$@" || status=$?
  if (( status == 0 )); then
    # The state ticket binds publication to the identity captured before the producer ran.
    local publish_status=0
    bash "$timeout_script" --kill-after=5 "$timeout_seconds" "$helper" publish "${args[@]}" || publish_status=$?
    case "$publish_status" in 130|143) return "$publish_status" ;; esac
    if (( publish_status != 0 )); then
      echo "compile-output-cache: publication unavailable ($recipe)" >&2
    fi
  fi
  return "$status"
)
