#!/usr/bin/env bash
# Moved out of .github/workflows/nightly.yml to keep its size budget (tests/test_ci_workflow_file_size.py).
ws="${GITHUB_WORKSPACE:-$PWD}"
if [ ! -d "$ws/.git" ] || ! git -C "$ws" rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1; then
  if [ -d "$ws/.git" ]; then
    echo "::warning title=runner workspace reset::incomplete .git without HEAD commit in ${ws}; clearing so warm checkout clones fresh"
    find "$ws" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
  else
    echo "runner workspace: no checkout yet (the warm checkout below fetches it)"
  fi
  exit 0
fi
why=""
if ! git -C "$ws" cat-file -e 'HEAD^{tree}' 2>/dev/null; then why="HEAD's tree is not readable (objects missing)"
elif [ ! -f "$ws/.git/index" ] && ! { git -C "$ws" read-tree HEAD && git -C "$ws" checkout-index -a -f; }; then
  why="no .git/index, and HEAD's tree could not be written back"
elif git -C "$ws" cat-file -e HEAD:scripts/ci 2>/dev/null && [ ! -d "$ws/scripts/ci" ]; then
  why="HEAD has scripts/ci and the working tree does not"
fi
if [ -n "$why" ]; then
  # Why: 2026-12-12-nightly-next-one.md
  if git -C "$ws" cat-file -e 'HEAD^{tree}' 2>/dev/null \
      && git -C "$ws" -c core.hooksPath=/dev/null reset -q --hard HEAD 2>/dev/null \
      && [ -f "$ws/.git/index" ] && { ! git -C "$ws" cat-file -e HEAD:scripts/ci 2>/dev/null || [ -d "$ws/scripts/ci" ]; }; then
    echo "::warning title=runner workspace recovered::recovered corrupt workspace on ${RUNNER_NAME%%-*} (${RUNNER_NAME}) (${why}) via git reset --hard HEAD"
    exit 0
  fi
  find "$ws" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
  if [ ! -e "$ws/.git" ]; then
    echo "::warning title=runner workspace reset::cleared corrupt workspace on ${RUNNER_NAME%%-*} (${RUNNER_NAME}) (${why}) so warm checkout clones fresh"
    exit 0
  fi
  echo "::error title=runner workspace corrupt::runner workspace corrupt on ${RUNNER_NAME%%-*} (${RUNNER_NAME}): ${why} in ${ws} (recovery failed); the next nightly-next pick skips this host"
  exit 1
fi
echo "runner workspace: whole (HEAD $(git -C "$ws" rev-parse --short HEAD), index present, scripts/ci present)"
