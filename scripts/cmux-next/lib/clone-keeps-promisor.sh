# shellcheck shell=bash
# Sourced, not run. clone_keeps_promisor FROM TO: TO, a local clone of FROM (plain, --shared or --bare), lazy-fetches
# the objects FROM never had.
#
# A fleet step's checkout is a partial (blob:none) clone. `git clone FROM TO` copies or borrows FROM's objects but not
# its promisor, so TO has commits whose blobs it can reach nowhere. Its checkout then dies with "unable to read sha1
# file of PATH" and "invalid object 100644 SHA for PATH". cmux#64610's ui-proof look, on
# 2026-11-30, failed this way in swap-binary's warm src after hours in the queue. And a warm TO stays broken for
# every later look on that host. This gives TO a promisor of its own. FROM's promisor URL is kept when it is a real
# remote (scheme://). Otherwise (a bundle the step removed, or a local path, whose upload-pack never lazy-fetches)
# the public repository is used. A no-op when FROM is no partial clone or TO already has a promisor.
# Every caller sources this under `set -euo pipefail` (swap-binary.sh, the measure scripts), so no command here may
# end non-zero on the no-op path: a FROM with no promisor key made `git config --get-regexp` exit 1, pipefail made the
# lookup exit 1, and errexit ended swap-binary.sh with no message. That happened on 2026-12-02 whenever a nightly
# runner's checkout came from github.com instead of the fleet git mirror (a plain shallow fetch, no partial clone):
# nightly.yml's build-live-code-variant failed for fbee8f92 and 2a0d743a.
# Detector: scripts/cmux-next/tests/test_clone_keeps_promisor.py.
clone_keeps_promisor() {
  local from="$1" to="$2" name url filter
  [[ -n "$(git -C "$to" config --get extensions.partialclone 2>/dev/null)" ]] && return 0
  name="$(git -C "$from" config --get extensions.partialclone 2>/dev/null || true)"
  # git 2.5x's own partial clones may set only remote.NAME.promisor.
  [[ -n "$name" ]] || name="$( { git -C "$from" config --get-regexp '^remote\..*\.promisor$' 2>/dev/null || true; } \
    | awk '$2 == "true" { sub(/^remote\./, "", $1); sub(/\.promisor$/, "", $1); print $1; exit }')"
  [[ -n "$name" ]] || return 0
  url="$(git -C "$from" config --get "remote.$name.url" 2>/dev/null || true)"
  [[ "$url" == *://* ]] || url="${CMUX_PROMISOR_URL:-https://github.com/manaflow-ai/cmux.git}"
  filter="$(git -C "$from" config --get "remote.$name.partialclonefilter" 2>/dev/null || echo blob:none)"
  git -C "$to" config remote.cmux-promisor.url "$url"
  git -C "$to" config remote.cmux-promisor.promisor true
  git -C "$to" config remote.cmux-promisor.partialclonefilter "$filter"
  git -C "$to" config extensions.partialclone cmux-promisor
}
