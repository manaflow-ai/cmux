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
  local timeout_script execution_lib
  timeout_script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/timeout.sh"
  execution_lib="$(dirname "${BASH_SOURCE[0]}")/compile-output-execution.py"
  # Only a runner-managed local executable is accepted. No URL, shell expression or download.
  if [[ "$helper" != /* || ! -f "$helper" || ! -x "$helper" || ! "$timeout_seconds" =~ ^[1-9][0-9]{0,2}$ ]]; then
    "$@"
    return $?
  fi
  if [[ -n "${CMUX_COMPILE_CACHE_EXECUTION_SPEC:-}" ]]; then
    local capabilities capability_status=0
    capabilities="$(bash "$timeout_script" --kill-after=5 "$timeout_seconds" "$helper" capabilities --protocol 2)" || capability_status=$?
    case "$capability_status" in 130|143) return "$capability_status" ;; esac
    if (( capability_status != 0 )) || ! python3 "$execution_lib" capabilities "$capabilities"; then
      "$@"
      return $?
    fi
    local prepared invocation work_dir receipt_file producer_timeout decision helper_status=0
    producer_timeout="${CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS:-}"
    # Validate the bound and allocate fresh private files outside source/products before run.
    prepared="$(python3 "$execution_lib" prepare "$source_root" "$output_dir" "$producer_timeout")" || return 2
    invocation="${prepared%%$'\n'*}"
    work_dir="${prepared#*$'\n'}"
    state_file="$work_dir/ticket"
    receipt_file="$work_dir/receipt"
    trap 'rm -f -- "$state_file" "$receipt_file"; rmdir -- "$work_dir"' EXIT
    # This operation owns the producer; its producer deadline replaces the cache-only watchdog.
    "$helper" run --protocol 2 --execution-spec "$CMUX_COMPILE_CACHE_EXECUTION_SPEC" \
      --receipt-file "$receipt_file" --invocation-id "$invocation" --producer-timeout "$producer_timeout" \
      --recipe "$recipe" --source-root "$source_root" --output-dir "$output_dir" \
      --state-file "$state_file" --required-output "$required_output" -- "$@" || helper_status=$?
    decision="$(python3 "$execution_lib" receipt "$receipt_file" "$invocation" "$helper_status" "$output_dir" "$required_output")" || {
      case "$helper_status" in 130|143) return "$helper_status" ;; esac
      echo 'compile-output-cache: execution receipt inconclusive; producer will not be retried' >&2
      return 70
    }
    if [[ "$decision" == fallback ]]; then
      "$@"
      return $?
    fi
    return "$helper_status"
  fi
  state_file="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-compile-cache.XXXXXX")" || {
    "$@"
    return $?
  }
  trap 'rm -f -- "$state_file"' EXIT
  local args=(--protocol 1 --recipe "$recipe" --source-root "$source_root" --output-dir "$output_dir"
              --required-output "$required_output" --state-file "$state_file" -- "$@")
  local restore_status=0 output_before output_after
  # Before starting restore, inability to observe products can still use the ordinary producer.
  output_before="$(python3 "$execution_lib" output-identity "$output_dir")" || {
    "$@"
    return $?
  }
  bash "$timeout_script" --kill-after=5 "$timeout_seconds" "$helper" restore "${args[@]}" || restore_status=$?
  # An inconclusive restore stays terminal even when product metadata is unchanged.
  case "$restore_status" in 70|130|143) return "$restore_status" ;; esac
  if (( restore_status == 0 )); then
    # The adapter verifies identity and bytes before atomic restore. A missing product is still a miss.
    if [[ -e "$output_dir/$required_output" ]] &&
      [[ -n "$(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      echo "compile-output-cache: hit ($recipe)"
      return 0
    fi
  fi
  # A deadline/nonzero can arrive after atomic installation. Never compile into those
  # ambiguous products. Unchanged existing incremental products remain an ordinary miss.
  output_after="$(python3 "$execution_lib" output-identity "$output_dir")" || output_after=unknown
  if [[ "$output_after" == unknown || "$output_after" != "$output_before" ]]; then
    echo 'compile-output-cache: restore changed products without a valid hit; producer will not be retried' >&2
    return 70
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
