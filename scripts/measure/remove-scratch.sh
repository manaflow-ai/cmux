#!/usr/bin/env bash
# Sourced (nothing runs at the top level).
#   measure_remove_scratch DIR...
# removes each DIR, a measure script's scratch folder or a build tree in it, in its EXIT trap
# (`trap 'measure_remove_scratch "$out"' EXIT`) or cleanup function. A build of a cmux checkout (scripts/reload.sh,
# build-acpmux.sh, measure_app_at_commit) leaves Go's module cache at .build/go-path, which Go writes read-only (0555
# directories): a bare rm -rf cannot unlink in it for any user but root. As a trap's last command its status became the
# step's (every --build-at bench ended exit 1, 2026-11-18), and the tree stayed: launch-tti.sh's app-at-commit
# workspace filled a fleet host's disk (ENOSPC, 2026-11-29). So: remove; when that fails, give the tree its owner's bits back
# (chmod -R follows no symlink in the tree) and remove again. The first try is the whole cost when nothing is read-only.
# An empty DIR is skipped. Returns non-zero when a DIR is still there; never changes the status of a step whose body
# failed (bash keeps an `exit N`'s status through the EXIT trap). Checked by scripts/measure/tests/build-tree-removal.test.py
# and measure-remove-scratch.test.sh; cmuxterm-hq docs/handbook/read-only-cache-blocks-its-removal.md has the class.
measure_remove_scratch() {
  local dir status=0
  for dir in "$@"; do
    [[ -n "$dir" ]] || continue
    rm -rf -- "$dir" 2>/dev/null && [[ ! -e "$dir" ]] && continue
    chmod -R u+rwX -- "$dir" 2>/dev/null || true
    rm -rf -- "$dir" || status=1
  done
  return "$status"
}
