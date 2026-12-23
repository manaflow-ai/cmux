#!/usr/bin/env bash
# The Metal transcript's differential check (webviews/src/agent-session/acpmux/sim/metal/README.md): the same
# chats drive React's transcript and the Metal one, their rows are compared after every record, and the Metal
# frames are checked for overlap, overflow and blank bands.
#
#   scripts/cmux-next/metal-transcript-diff.sh fleet [SHA]   the whole check on the fleet: the React half on
#                                                            Linux (bun) and the comparison on a Mac (Swift)
#   scripts/cmux-next/metal-transcript-diff.sh driver ARGS   the bun driver; AgentPaneMetalDiffTests runs it
#                                                            and answers its replays (never run by hand)
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mode="${1:-}"
shift || true

case "$mode" in
  driver)
    # The Swift test's child: find the pinned bun as ensure-web-bundles.sh installs it, else any bun on the host.
    pin="$(python3 -I "$root/scripts/webviews_bun_version.py" "$root/webviews/package.json")"
    cache="${CMUX_CI_CACHE_DIR:-$HOME/Library/Caches/cmux-ci}"
    for dir in /usr/local/bin /opt/homebrew/bin "$HOME/.bun/bin" "$cache/tools/bun-$pin/bin"; do
      [ -x "$dir/bun" ] && PATH="$dir:$PATH"
    done
    export PATH
    command -v bun > /dev/null || { echo "metal-transcript-diff: no bun on this host" >&2; exit 3; }
    # The suites' cases start drivers at once: one installs, the others wait for its lock (perl's flock: macOS
    # ships no flock(1)), then find node_modules current.
    perl -MFcntl=:flock -e 'open(my $f, ">>", shift) or die $!; flock($f, LOCK_EX) or die $!; exec @ARGV or die $!' \
      "${TMPDIR:-/tmp}/metal-transcript-diff-$(printf %s "$root" | cksum | cut -d" " -f1).lock" /bin/bash -c ". '$root/scripts/cmux-next/lib/webviews-install.sh' && webviews_install '$root/webviews'" >&2
    cd "$root/webviews"
    exec bun scripts/metal-diff.ts "$@"
    ;;
  fleet)
    sha="${1:-$(git -C "$root" rev-parse HEAD)}"
    [ "${#sha}" -eq 40 ] || sha="$(git -C "$root" rev-parse "$sha")"
    cd "$root"
    # Each Swift suite is its own fleet step, all submitted at once with the React half, so a slow one holds up
    # no other.
    jobs=()
    for suite in AgentPaneMetalDiffFixtureTests AgentPaneMetalDiffSeedTestsA AgentPaneMetalDiffSeedTestsB \
      AgentPaneMetalDiffSeedTestsC AgentPaneMetalDiffSeedTestsD AgentPaneMetalDiffStretchTests; do
      submitted="$(cmux-ci run --class light --script scripts/ci/run-swift-testing-suites.sh --ref "$sha" \
        --key "metal-diff-${sha:0:12}-${suite#AgentPaneMetalDiff}" --arg=Packages/macOS/CmuxNext \
        --env "CMUX_SWIFT_TEST_SUITES=$suite" --submit-only | tail -1)"
      job="$(printf '%s' "$submitted" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["id"])')"
      echo "metal-transcript-diff: $suite at $sha is fleet job $job" >&2
      jobs+=("$suite=$job")
    done
    cmux-ci test --ref "$sha" --timeout 1800 -- 'cd webviews && bun test test/metal-diff.test.ts' > "${TMPDIR:-/tmp}/metal-diff-react-${sha:0:12}.log" 2>&1 &
    react=$!
    status=0
    for entry in "${jobs[@]}"; do
      suite="${entry%%=*}" job="${entry#*=}"
      # A failed step makes `cmux-ci wait` exit non-zero; its verdict is still the line it printed.
      verdict="$(cmux-ci wait "$job" --deadline 2h --json | tail -1)" || true
      state="$(printf '%s' "$verdict" | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("state", ""))' 2> /dev/null)" || true
      error="$(printf '%s' "$verdict" | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("error", ""))' 2> /dev/null)" || true
      echo "== $suite ($job): $state${error:+ ($error)}"
      # The drivers' reports and minimal chats, from the job's log (a step's artifacts come back only on a pass).
      cmux-ci log "$job" | sed 's/^↳ //' | grep -E '^ *(metal-diff:|METALDIFF-MIN|DIVERGENCE|first|minimal|React|Metal|overflow|gap|blank|foot|spill|placement)|^Swift test suites:|^  (PASS|FAIL)' || true
      case "$state" in succeeded | passed | success) ;; *) status=1 ;; esac
    done
    react_status=0
    wait "$react" || react_status=$?
    echo "== React half (bun, Linux): exit $react_status"
    tail -20 "${TMPDIR:-/tmp}/metal-diff-react-${sha:0:12}.log"
    [ "$react_status" -eq 0 ] || status=1
    exit "$status"
    ;;
  *)
    sed -n '2,10p' "$0" >&2
    exit 2
    ;;
esac
