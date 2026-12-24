#!/usr/bin/env bash
# Fleet entry for scripts/cmux-next/subagent-open-proof.py: whether a subagent's pane shows the subagent on its first
# open, after Escape and a reopen, a second subagent and after a relaunch (Leo, 2026-12-08: "whats the deal with me not
# being able to load in subagents in gui?" / "only parent chat"). Builds a tagged cmux-next app at this checkout (bench
# configuration: the debug.* control methods kept), runs the proof, and with --before=SHA does the same for that commit
# first (this checkout's proof for both), so one step shows before and after. A reload build takes about 20 min on a
# fleet mini, and the controller stops an exclusive step at 3x its class p90 (about 36 min): run --before as its own
# step. Screenshots and JSON go to
# artifacts/subagent-open-proof/ and artifacts/subagent-open-proof.tgz:
# --after=SHA builds that commit instead of this checkout (a pull request's head, with this checkout's proof), so the
# proof runs on a change before it lands:
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/subagent-open-proof.sh \
#     --ref <sha> --artifact artifacts/subagent-open-proof.tgz [--arg=--before=<base sha>] [--arg=--after=<head sha>]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
root="$(pwd)"
. scripts/measure/remove-scratch.sh
# shellcheck source=fetch-commit.sh
. scripts/measure/fetch-commit.sh
out="$(mktemp -d)"
cleanup_out() {
  git -C "$root" worktree remove --force "$out/before" 2>/dev/null || true
  git -C "$root" worktree remove --force "$out/after" 2>/dev/null || true
  measure_remove_scratch "$out"
}
trap cleanup_out EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
before="" after=""
for arg in "$@"; do
  case "$arg" in
    --before=*) before="${arg#--before=}" ;;
    --after=*) after="${arg#--after=}" ;;
    *) echo "subagent-open-proof: unknown argument $arg" >&2; exit 2 ;;
  esac
done

build_app() {
  local checkout="$1" build_tag="$2" log="$out/reload-$2.log" built
  git -C "$checkout" submodule update --init --depth 1 ghostty ghostty-next >/dev/null
  (cd "$checkout" && CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$build_tag" --config bench) >"$log" 2>&1 || true
  cat "$log" >&2
  built="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$log" | tail -n 1)"
  if [[ -z "$built" || ! -d "$built" ]]; then
    echo "subagent-open-proof: the tagged reload in $checkout printed no app path" >&2
    grep -E "error:|BUILD FAILED" "$log" | head -n 60 >&2 || true
    return 1
  fi
  printf '%s\n' "$built"
}

mkdir -p artifacts/subagent-open-proof
status=0
if [[ -n "$before" ]]; then
  [[ "$before" =~ ^[0-9a-f]{40}$ ]] || { echo "subagent-open-proof: --before takes a full SHA" >&2; exit 2; }
  measure_fetch_commit "$root" "$before" || { echo "subagent-open-proof: cannot fetch $before" >&2; exit 2; }
  git worktree add --detach "$out/before" "$before" >/dev/null
  before_app="$(build_app "$out/before" sapb)"
  CMUX_BENCH_LAUNCH=direct python3 scripts/cmux-next/subagent-open-proof.py --app "$before_app" --label before \
    --out artifacts/subagent-open-proof || status=1
fi
after_root="$root"
if [[ -n "$after" ]]; then
  [[ "$after" =~ ^[0-9a-f]{40}$ ]] || { echo "subagent-open-proof: --after takes a full SHA" >&2; exit 2; }
  measure_fetch_commit "$root" "$after" || { echo "subagent-open-proof: cannot fetch $after" >&2; exit 2; }
  git worktree add --detach "$out/after" "$after" >/dev/null
  after_root="$out/after"
fi
after_app="$(build_app "$after_root" sapa)"
CMUX_BENCH_LAUNCH=direct python3 scripts/cmux-next/subagent-open-proof.py --app "$after_app" --label after \
  --out artifacts/subagent-open-proof || status=1
tar -czf artifacts/subagent-open-proof.tgz -C artifacts subagent-open-proof
# Before is expected to fail (the bug); the step's verdict is the head's.
if [[ -n "$before" ]]; then
  python3 -c 'import json,sys; c=json.load(open("artifacts/subagent-open-proof/after.json"))["cases"]; sys.exit(0 if all(x.get("shows_subagent") for x in c if x["case"]!="escape") else 1)' || exit 1
  exit 0
fi
exit "$status"
