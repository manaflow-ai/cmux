#!/usr/bin/env bash
# Bash 3.2-safe bounded parallel runner for independent inside-out codesign targets.
#
# Apple Developer ID signing with --timestamp waits ~2-4s per target on a
# synchronous round-trip to Apple's timestamp server. Independent sibling
# targets (helpers under Resources/bin, CEF helpers, remote browser host
# helpers, and sibling frameworks) can sign concurrently before their enclosing
# bundle is sealed, while failing closed if any target fails and printing
# per-target output in deterministic submission order.
#
# Usage (sourced):
#   source "$SCRIPT_DIR/codesign-parallel.sh"
#   cmux_codesign_parallel_init [max_jobs]
#   cmux_codesign_parallel_run <label> <command> [args...]
#   cmux_codesign_parallel_wait
#
# Env:
#   CMUX_CODESIGN_JOBS  positive integer max concurrency (default 6; 1 = serial).

_cmux_csp_dir=""
_cmux_csp_jobs=6
_cmux_csp_count=0
_cmux_csp_pids=()
_cmux_csp_logs=()
_cmux_csp_labels=()
_cmux_csp_active=()

cmux_codesign_parallel_init() {
  local requested="${1:-${CMUX_CODESIGN_JOBS:-6}}"
  case "$requested" in
    ""|*[!0-9]*) _cmux_csp_jobs=6 ;;
    0) _cmux_csp_jobs=1 ;;
    *) _cmux_csp_jobs="$requested" ;;
  esac
  _cmux_csp_count=0
  _cmux_csp_pids=()
  _cmux_csp_logs=()
  _cmux_csp_labels=()
  _cmux_csp_active=()
  if [[ "$_cmux_csp_jobs" -gt 1 ]]; then
    _cmux_csp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-codesign-parallel.XXXXXX")"
  else
    _cmux_csp_dir=""
  fi
}

cmux_codesign_parallel_cleanup() {
  local pid
  for pid in ${_cmux_csp_active[@]+"${_cmux_csp_active[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
  if [[ -n "$_cmux_csp_dir" && -d "$_cmux_csp_dir" ]]; then
    rm -rf "$_cmux_csp_dir"
  fi
  _cmux_csp_dir=""
  _cmux_csp_pids=()
  _cmux_csp_logs=()
  _cmux_csp_labels=()
  _cmux_csp_active=()
}

_cmux_csp_prune_active() {
  local next=() pid
  for pid in ${_cmux_csp_active[@]+"${_cmux_csp_active[@]}"}; do
    if kill -0 "$pid" 2>/dev/null; then
      next+=("$pid")
    fi
  done
  _cmux_csp_active=(${next[@]+"${next[@]}"})
}

cmux_codesign_parallel_run() {
  local label="$1" log pid
  shift
  if [[ "$_cmux_csp_jobs" -le 1 ]]; then
    "$@"
    return $?
  fi
  if [[ -z "$_cmux_csp_dir" ]]; then
    cmux_codesign_parallel_init "$_cmux_csp_jobs"
  fi
  while [[ "${#_cmux_csp_active[@]}" -ge "$_cmux_csp_jobs" ]]; do
    _cmux_csp_prune_active
    if [[ "${#_cmux_csp_active[@]}" -ge "$_cmux_csp_jobs" ]]; then
      sleep 0.05
    fi
  done
  _cmux_csp_count=$((_cmux_csp_count + 1))
  log="$_cmux_csp_dir/$_cmux_csp_count.log"
  (
    "$@"
  ) >"$log" 2>&1 &
  pid="$!"
  _cmux_csp_pids+=("$pid")
  _cmux_csp_logs+=("$log")
  _cmux_csp_labels+=("$label")
  _cmux_csp_active+=("$pid")
}

cmux_codesign_parallel_wait() {
  local failed=0 i rc
  if [[ "$_cmux_csp_jobs" -le 1 ]]; then
    return 0
  fi
  for i in ${_cmux_csp_pids[@]+"${!_cmux_csp_pids[@]}"}; do
    rc=0
    wait "${_cmux_csp_pids[$i]}" || rc=$?
    if [[ -s "${_cmux_csp_logs[$i]}" ]]; then
      if [[ "$rc" -ne 0 ]]; then
        cat "${_cmux_csp_logs[$i]}" >&2
      else
        cat "${_cmux_csp_logs[$i]}"
      fi
    fi
    if [[ "$rc" -ne 0 && "$failed" -eq 0 ]]; then
      failed="$rc"
    fi
  done
  _cmux_csp_active=()
  cmux_codesign_parallel_cleanup
  return "$failed"
}
