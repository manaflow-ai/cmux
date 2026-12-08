#!/usr/bin/env bash
# pin-cmux-tui.sh resolve-newest-published: the nightly takes the newest
# commit on its branch whose cmux-tui tree IS published, verified by the
# publishing commit's manifest sha256. It never waits for the tip's tree:
# under steady pushes the artifacts workflow supersedes the tip's queued run,
# so the tip's tree may never publish (nightly-next run 37464320457 failed
# after 45 min waiting for tree 23f87460a409). The search is bounded and a
# miss fails with a clear message. No network: a stub curl serves the CDN.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# git_q, and no background git maintenance in the scratch repositories.
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"
fail() { printf '%s\n' "$@" >&2; exit 1; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }
bin=cmux-tui-aarch64-apple-darwin

src="$TMP/src"
git_q init "$src"
mkdir -p "$src/cmux-tui" "$src/scripts/cmux-next" "$src/scripts/ci/nightly-steps"
cp "$ROOT/scripts/cmux-next/pin-cmux-tui.sh" "$src/scripts/cmux-next/"
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$src/scripts/ci/"
cp "$ROOT/scripts/ci/nightly-steps/"{resolve-tree-pending,resolve-cmux-tui-client-commit}.sh "$src/scripts/ci/nightly-steps/"
cp "$ROOT/scripts/cmux-next/cmux-tui-tree-inputs.txt" "$src/scripts/cmux-next/"
echo reducer > "$src/scripts/cmux-next/build-layout-reducer-ffi.sh"
"$ROOT/scripts/cmux-next/tests/lib/tree-inputs-fixture.sh" "$src"
echo one > "$src/cmux-tui/a"
git_q -C "$src" add -A
git_q -C "$src" commit -m one
git_q -C "$src" update-index --add --cacheinfo 160000,"$(git -C "$src" rev-parse HEAD)",ghostty
git_q -C "$src" commit -m gitlink
change() { # <cmux-tui/a content> <message> -> commit sha
  echo "$1" > "$src/cmux-tui/a"; git_q -C "$src" add -A; git_q -C "$src" commit -m "$2"; git -C "$src" rev-parse HEAD; }
old=$(git -C "$src" rev-parse HEAD)
published=$(change two "tui two (published)")
mismatch=$(change three "tui three (manifest disagrees)")
echo app > "$src/App.swift"; git_q -C "$src" add -A; git_q -C "$src" commit -m "app only"
tip=$(change four "tui four (superseded, never published)")
key() { (cd "$src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$1" 2>/dev/null); }

cdn="$TMP/cdn"
publish() { # <commit> <manifest sha override or empty>
  local k; k=$(key "$1")
  mkdir -p "$cdn/tree/$k" "$cdn/$1"
  echo "build of $1" > "$cdn/tree/$k/$bin"
  sha "$cdn/tree/$k/$bin" > "$cdn/tree/$k/$bin.sha256"
  printf '{"key": "%s", "commit": "%s"}\n' "$k" "$1" > "$cdn/tree/$k/source.json"
  printf '{"commit": "%s", "binaries": {"%s": "%s"}}\n' "$1" "$bin" "${2:-$(sha "$cdn/tree/$k/$bin")}" > "$cdn/$1/manifest.json"
}
publish "$published" ""
publish "$mismatch" "$(printf '0%.0s' {1..64})"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
out="" url=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    --proto|--retry|--retry-delay|--connect-timeout|--max-time|-w) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
echo "\$url" >> "$TMP/curl.log"
# GitHub's Actions API: runs by head_sha, jobs by run id (logged; the resolver must not call it).
case "\$url" in
  https://api.github.com/*/actions/workflows/cmux-next.yml/runs\?*)
    sha="\${url##*head_sha=}"; sha="\${sha%%&*}"
    cat "$TMP/api/runs-\$sha.json" 2>/dev/null || echo '{"workflow_runs": []}'; exit 0 ;;
  https://api.github.com/*/actions/runs/*/jobs\?*)
    id="\${url%%/jobs\?*}"; id="\${id##*/}"
    cat "$TMP/api/jobs-\$id.json" 2>/dev/null || exit 22; exit 0 ;;
esac
path="\${url#https://files.cmux.com/cmux-tui/}"; path="\${path%%\?*}"
[[ "\$path" != "\$url" && -f "$cdn/\$path" ]] || exit 22
if [[ -n "\$out" ]]; then cp "$cdn/\$path" "\$out"; else cat "$cdn/\$path"; fi
STUB
chmod +x "$TMP/bin/curl"

resolve() { # [env...] -> stdout+stderr in $out, exit in $status
  status=0
  out=$(cd "$src" && env -u GITHUB_STEP_SUMMARY -u GITHUB_OUTPUT PATH="$TMP/bin:$PATH" CMUX_TUI_TREE_WAIT_SECONDS=2700 "$@" \
    bash scripts/cmux-next/pin-cmux-tui.sh resolve-newest-published 2>"$TMP/err") || status=$?
  err=$(cat "$TMP/err")
}

# The tip and the next cmux-tui commit are unusable; the published tree wins at once.
# A wait would sleep a whole 600 s poll; a loaded Mac takes about 21 s to resolve without one.
started=$SECONDS
resolve CMUX_TUI_TREE_POLL_SECONDS=600
[[ "$status" == 0 ]] || fail "resolve-newest-published failed (exit $status):" "$out" "$err"
(( SECONDS - started < 300 )) || fail "the resolver waited $((SECONDS - started))s; it must not wait for the tip's tree"
grep -qx "commit=$published" < <(printf '%s\n' "$out") || fail "expected commit=$published (newest published tree), got:" "$out" "$err"
grep -qx "key=$(key "$published")" < <(printf '%s\n' "$out") || fail "expected the published tree's key, got:" "$out"
grep -qx "source_commit=$published" < <(printf '%s\n' "$out") || fail "expected source_commit=$published, got:" "$out"
grep -qx "tip_key=$(key "$tip")" < <(printf '%s\n' "$out") || fail "expected tip_key of the checkout, got:" "$out"
grep -Eqx "behind=[0-9]+" < <(printf '%s\n' "$out") && grep -Eqx "behind_hours=[0-9]+" < <(printf '%s\n' "$out") \
  || fail "expected behind= (commits) and behind_hours= lines, got:" "$out"
grep -q "manifest" < <(printf '%s\n' "$err") && grep -q "${mismatch:0:12}" < <(printf '%s\n' "$err") \
  || fail "the manifest sha256 mismatch of ${mismatch:0:12} must be reported:" "$err"

# The step summary records the tree and the commit.
summary="$TMP/summary.md"
resolve GITHUB_STEP_SUMMARY="$summary"
[[ "$status" == 0 ]] || fail "resolve with a step summary failed:" "$err"
grep -q "$(key "$published")" "$summary" && grep -q "$published" "$summary" \
  || fail "the step summary must name the tree and the commit:" "$(cat "$summary" 2>/dev/null)"

# The search is bounded: with a window of 2 commits nothing is published.
resolve CMUX_TUI_TREE_SEARCH_COMMITS=2
[[ "$status" != 0 ]] || fail "a bounded search with no published tree must fail, got:" "$out"
grep -q 'no published cmux-tui tree in the last 2 commits' < <(printf '%s\n' "$err") || fail "the miss needs a clear message:" "$err"

# The window counts commits, not hours (nightly 46157002388: the newest published tree was 384
# commits back, past the 300-commit look, under 24 h). CMUX_TUI_TREE_CHANNEL_LOOK=1 ends a miss
# with the channel's tree, verified like any candidate; without a channel file it still fails.
resolve CMUX_TUI_TREE_SEARCH_COMMITS=2 CMUX_TUI_TREE_CHANNEL_LOOK=1
[[ "$status" != 0 ]] || fail "no channel file: the channel look must miss, got:" "$out"
mkdir -p "$cdn/channels"
printf '{"commit": "%s", "key": "%s"}\n' "$published" "$(key "$published")" > "$cdn/channels/feat-cmux-next.json"
resolve CMUX_TUI_TREE_SEARCH_COMMITS=2
[[ "$status" != 0 ]] || fail "the channel look is off by default, got:" "$out"
resolve CMUX_TUI_TREE_SEARCH_COMMITS=2 CMUX_TUI_TREE_CHANNEL_LOOK=1
if ! { [[ "$status" == 0 ]] && grep -qx "key=$(key "$published")" < <(printf '%s\n' "$out") && grep -qx "commit=$published" < <(printf '%s\n' "$out") \
  && grep -qx "source_commit=$published" < <(printf '%s\n' "$out"); }; then
  fail "a window miss must take the channel's verified tree (exit $status):" "$out" "$err"
fi
printf '{"commit": "%s", "key": "%s"}\n' "$mismatch" "$(key "$mismatch")" > "$cdn/channels/feat-cmux-next.json"
resolve CMUX_TUI_TREE_SEARCH_COMMITS=2 CMUX_TUI_TREE_CHANNEL_LOOK=1
[[ "$status" != 0 ]] || fail "a channel tree whose manifest disagrees must not resolve, got:" "$out"
rm -f "$cdn/channels/feat-cmux-next.json"

# A bad bound is a usage error.
resolve CMUX_TUI_TREE_SEARCH_COMMITS=x
[[ "$status" == 2 ]] || fail "CMUX_TUI_TREE_SEARCH_COMMITS=x must exit 2, got $status:" "$err"

# A shallow (depth 1) checkout deepens to find the published tree.
git_q clone --depth 1 "file://$src" "$TMP/shallow"
status=0
out=$(cd "$TMP/shallow" && env -u GITHUB_STEP_SUMMARY PATH="$TMP/bin:$PATH" bash scripts/cmux-next/pin-cmux-tui.sh resolve-newest-published 2>"$TMP/err") || status=$?
[[ "$status" == 0 ]] && grep -qx "commit=$published" < <(printf '%s\n' "$out") || fail "a shallow checkout must deepen and resolve $published (exit $status):" "$out" "$(cat "$TMP/err")"
# Never ship a stale build: a newest published tree more than
# CMUX_TUI_TREE_MAX_AGE_HOURS (default 24) behind the tip fails the nightly.
echo app2 > "$src/App.swift"; git_q -C "$src" add -A
future=$(( $(git -C "$src" log -1 --format=%ct) + 30 * 3600 ))
GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "app 30 h later"
resolve
[[ "$status" != 0 ]] || fail "a published tree 30 h behind the tip must fail the 24 h bound, got:" "$out"
grep -q 'h behind the tip' < <(printf '%s\n' "$err") && grep -q 'bound 24 h' < <(printf '%s\n' "$err") \
  || fail "the stale refusal needs a clear message:" "$err"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48
[[ "$status" == 0 ]] && grep -qx "commit=$published" < <(printf '%s\n' "$out") && grep -qx "behind_hours=30" < <(printf '%s\n' "$out") \
  || fail "with a 48 h bound the 30 h old tree resolves with behind_hours=30 (exit $status):" "$out" "$err"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=x
[[ "$status" == 2 ]] || fail "CMUX_TUI_TREE_MAX_AGE_HOURS=x must exit 2, got $status:" "$err"
# The workflow that builds a commit is the workflow AT that commit. The
# nightly runs nightly.yml from the tip but checks out the resolved commit, so
# a commit whose nightly.yml differs from the tip's cannot be built by it
# (nightly-next run 37568319518: the tip's workflow called
# scripts/upload-sentry-dsyms.sh, absent from the resolved 969eaa22).
# CMUX_TUI_TREE_SAME_PATHS skips such commits; a miss fails clearly.
mkdir -p "$src/.github/workflows"
echo "steps: new" > "$src/.github/workflows/nightly.yml"
git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "workflow change"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48
[[ "$status" == 0 ]] && grep -qx "commit=$published" < <(printf '%s\n' "$out") \
  || fail "without CMUX_TUI_TREE_SAME_PATHS the old tree still resolves (exit $status):" "$out" "$err"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 CMUX_TUI_TREE_SAME_PATHS=.github/workflows/nightly.yml
[[ "$status" != 0 ]] || fail "a published tree whose nightly.yml differs from the tip must not resolve, got:" "$out"
grep -q '.github/workflows/nightly.yml differs from the tip' < <(printf '%s\n' "$err") \
  || fail "the workflow skew needs a clear message:" "$err"
# Once a commit with the tip's workflow has a published tree, it resolves.
publish "$(git -C "$src" rev-parse HEAD)" ""
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 CMUX_TUI_TREE_SAME_PATHS=.github/workflows/nightly.yml
[[ "$status" == 0 ]] && grep -qx "source_commit=$(git -C "$src" rev-parse HEAD)" < <(printf '%s\n' "$out") \
  || fail "the tip with the same workflow and a published tree must resolve (exit $status):" "$out" "$err"

# Run the workflow's actual path policy against a repaired Chief lockfile.
# Nightly-next run 37724899486 selected a published revision that predated
# the lock repair on its tip, then failed the Chief's cargo build --locked.
nightly_same_paths=$(sed -n 's/^ *CMUX_TUI_TREE_SAME_PATHS: *//p' "$ROOT/.github/workflows/nightly.yml")
[[ -n "$nightly_same_paths" ]] || fail "nightly.yml must configure the resolver's same-path policy"
chief_lock=Native/OptChat/optchat-chief/Cargo.lock
mkdir -p "$src/$(dirname "$chief_lock")"
echo stale > "$src/$chief_lock"
git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "Chief before lock repair"
publish "$(git -C "$src" rev-parse HEAD)" ""
echo repaired > "$src/$chief_lock"
echo five > "$src/cmux-tui/a"
git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "repair Chief lock and update tui"
repaired=$(git -C "$src" rev-parse HEAD)
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 "CMUX_TUI_TREE_SAME_PATHS=$nightly_same_paths"
[[ "$status" != 0 ]] || fail "nightly must not resolve a published revision with the stale Chief lockfile, got:" "$out"
grep -q "$chief_lock differs from the tip" < <(printf '%s\n' "$err") \
  || fail "the stale Chief lockfile refusal needs a clear message:" "$err"

# Once the repaired revision's tree publishes, the same policy accepts it.
publish "$repaired" ""
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 "CMUX_TUI_TREE_SAME_PATHS=$nightly_same_paths"
[[ "$status" == 0 ]] && grep -qx "source_commit=$repaired" < <(printf '%s\n' "$out") \
  || fail "nightly must resolve the published revision with the repaired Chief lockfile (exit $status):" "$out" "$err"

# The nightly's step scripts (#30912, #31013) run from the resolved commit's checkout under the
# tip's workflow: a published commit whose scripts/ci/nightly-steps differ from the tip's would run
# an older copy of a step the tip's workflow names. The workflow's own policy refuses it.
step=scripts/ci/nightly-steps/example-step.sh
mkdir -p "$src/$(dirname "$step")"
echo "echo old step" > "$src/$step"
git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "old step script"
publish "$(git -C "$src" rev-parse HEAD)" ""
echo "echo new step" > "$src/$step"
echo five-b > "$src/cmux-tui/a"
git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "new step script and tui"
new_step=$(git -C "$src" rev-parse HEAD)
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 "CMUX_TUI_TREE_SAME_PATHS=$nightly_same_paths"
[[ "$status" != 0 ]] || fail "nightly must not resolve a published revision with an older nightly step script, got:" "$out"
grep -q "scripts/ci/nightly-steps differs from the tip" < <(printf '%s\n' "$err") \
  || fail "the stale step script refusal needs a clear message:" "$err"
publish "$new_step" ""
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 "CMUX_TUI_TREE_SAME_PATHS=$nightly_same_paths"
[[ "$status" == 0 ]] && grep -qx "source_commit=$new_step" < <(printf '%s\n' "$out") \
  || fail "nightly must resolve the published revision with the tip's step scripts (exit $status):" "$out" "$err"

# No Mac Release compile is required (#25786): nightly-next run 40427307041
# failed here because fb384d011b85, the only commit in its window with a
# published tree, had no green "cmux-next Release compile (Xcode 26)". With
# the nightly's CMUX_TUI_TREE_REQUIRE_RELEASE_GREEN=1 still set, a published
# commit whose push has a red Release compile (or none at all) resolves, and
# the resolver asks GitHub nothing.
mkdir -p "$TMP/api"
printf '{"workflow_runs": [{"id": 11, "head_sha": "%s", "head_branch": "feat-cmux-next", "event": "push", "path": ".github/workflows/cmux-next.yml"}]}\n' "$repaired" > "$TMP/api/runs-$repaired.json"
printf '{"jobs": [{"name": "cmux-next Release compile (Xcode 26)", "status": "completed", "conclusion": "failure"}]}\n' > "$TMP/api/jobs-11.json"
echo app3 > "$src/App.swift"; git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "app only, no Release compile"
app_only=$(git -C "$src" rev-parse HEAD)
echo six > "$src/cmux-tui/a"; git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "tui six, unpublished tip"
: > "$TMP/curl.log"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 CMUX_TUI_TREE_REQUIRE_RELEASE_GREEN=1 GH_TOKEN=test "CMUX_TUI_TREE_SAME_PATHS=$nightly_same_paths"
[[ "$status" == 0 ]] && grep -qx "source_commit=$app_only" < <(printf '%s\n' "$out") \
  || fail "the newest published commit must resolve without a Mac Release compile (exit $status):" "$out" "$err"
grep -q "CMUX_TUI_TREE_REQUIRE_RELEASE_GREEN is ignored" < <(printf '%s\n' "$err") \
  || fail "the ignored Release-compile flag needs a notice:" "$err"
if grep -q "api.github.com" "$TMP/curl.log"; then
  fail "the resolver must not read the Release compile from GitHub:" "$(cat "$TMP/curl.log")"
fi
# A tree published before docs-only filtering exists only under its
# v2-legacy key (#28214 review): the resolver falls back to that key and
# reports it, instead of missing every older publication.
legacy_key() { (cd "$src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2-legacy "$1" 2>/dev/null); }
mkdir -p "$src/cmux-tui/docs"; echo guide > "$src/cmux-tui/docs/guide.md"
echo seven > "$src/cmux-tui/a"; git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "tui seven with docs, published under v2-legacy"
legacy_commit=$(git -C "$src" rev-parse HEAD)
lk=$(legacy_key "$legacy_commit")
[[ -n "$lk" && "$lk" != "$(key "$legacy_commit")" ]] || fail "the fixture's v2-legacy key must differ from its v2 key"
mkdir -p "$cdn/tree/$lk" "$cdn/$legacy_commit"
echo "build of $legacy_commit" > "$cdn/tree/$lk/$bin"
sha "$cdn/tree/$lk/$bin" > "$cdn/tree/$lk/$bin.sha256"
printf '{"key": "%s", "commit": "%s"}\n' "$lk" "$legacy_commit" > "$cdn/tree/$lk/source.json"
printf '{"commit": "%s", "binaries": {"%s": "%s"}}\n' "$legacy_commit" "$bin" "$(sha "$cdn/tree/$lk/$bin")" > "$cdn/$legacy_commit/manifest.json"
echo app4 > "$src/App.swift"; git_q -C "$src" add -A; GIT_COMMITTER_DATE="@$future +0000" git_q -C "$src" commit -m "app only after the legacy publication"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48
[[ "$status" == 0 ]] && grep -qx "key=$lk" < <(printf '%s\n' "$out") \
  && grep -qx "commit=$legacy_commit" < <(printf '%s\n' "$out") \
  || fail "a tree published only under its v2-legacy key must resolve with that key (exit $status):" "$out" "$err"
# macOS curl 8.7.1 over HTTP/2 exits 56, not 22, on a --fail 404. download() took that for a dropped
# connection and fetched every unpublished key 4 times with 12 s of backoff: the nightly's fallback search
# spent 6 to 12 min of each build in it (nightly-next runs 44990363506, 44992267457, 44993740115). With a
# curl that answers a miss that way, each unpublished tree is read once and the search still resolves.
mkdir -p "$TMP/bin56"
cat > "$TMP/bin56/curl" <<STUB
#!/usr/bin/env bash
out="" url="" fail_flag="" write_out=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -w) write_out="\$2"; shift 2 ;;
    --proto|--retry|--retry-delay|--connect-timeout|--max-time) shift 2 ;;
    -*f*) fail_flag=1; shift ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
echo "\$url" >> "$TMP/curl56.log"
path="\${url#https://files.cmux.com/cmux-tui/}"; path="\${path%%\?*}"
if [[ "\$path" == "\$url" || ! -f "$cdn/\$path" ]]; then
  [[ -n "\$write_out" ]] && printf 404
  [[ -n "\$fail_flag" ]] && { echo "curl: (56) The requested URL returned error: 404" >&2; exit 56; }
  exit 0
fi
if [[ -n "\$out" ]]; then cp "$cdn/\$path" "\$out"; else cat "$cdn/\$path"; fi
[[ -n "\$write_out" ]] && printf 200
exit 0
STUB
chmod +x "$TMP/bin56/curl"
: > "$TMP/curl56.log"
resolve CMUX_TUI_TREE_MAX_AGE_HOURS=48 CMUX_TUI_DOWNLOAD_BACKOFF_SECONDS=0 PATH="$TMP/bin56:$PATH"
[[ "$status" == 0 ]] && grep -qx "key=$lk" < <(printf '%s\n' "$out") \
  || fail "with a curl that exits 56 on a 404 the search must still resolve (exit $status):" "$out" "$err"
repeated=$(sed 's/?.*//' "$TMP/curl56.log" | sort | uniq -d)
[[ -z "$repeated" ]] || fail "a 404 that curl reports as exit 56 must not be retried; read more than once:" "$repeated"
if grep -q "retrying" < <(printf '%s\n' "$err"); then fail "a 404 is not a failed transfer:" "$err"; fi

# A published tip and a verified older match both feed the resolve step without another CDN read.
check_nightly_handoff() { # <attested publisher> <app source> <behind> <reuse yes/no>
  local publisher="$1" source="$2" behind="$3" reuse="$4" checked_out first_reads total_reads pending resolution
  checked_out=$(git -C "$src" rev-parse HEAD)
  : > "$TMP/curl56.log"
  : > "$TMP/pending.outputs"
  : > "$TMP/resolve.outputs"
  : > "$TMP/step-summary"
  (
    cd "$src"
    export PATH="$TMP/bin56:$PATH" CMUX_TUI_TREE_DOWNLOAD_BACKOFF_SECONDS=0 NIGHTLY_TREE_MATCH=on
    export TIP_SHA="$checked_out" GITHUB_STEP_SUMMARY="$TMP/step-summary"
    export CMUX_TUI_TREE_SAME_PATHS="$nightly_same_paths" CMUX_TUI_TREE_TIP_WAIT_SECONDS=0 CMUX_TUI_TREE_DISPATCH=""
    GITHUB_OUTPUT="$TMP/pending.outputs" bash scripts/ci/nightly-steps/resolve-tree-pending.sh
    grep -qx 'tree_pending=false' "$TMP/pending.outputs"
    pending=$(awk '/^resolved_tree<</ { end=substr($0,16); next } $0 == end { exit } end { print }' "$TMP/pending.outputs")
    first_reads=$(wc -l < "$TMP/curl56.log")
    RESOLVED_TREE="$pending" GITHUB_OUTPUT="$TMP/resolve.outputs" bash scripts/ci/nightly-steps/resolve-cmux-tui-client-commit.sh
    total_reads=$(wc -l < "$TMP/curl56.log")
    echo "nightly handoff: reuse=$reuse behind=$behind pending_reads=$((first_reads)) resolve_reads=$((total_reads - first_reads))"
    if [[ "$reuse" == yes ]]; then
      (( total_reads == first_reads )) || fail "the resolve step repeated $((total_reads - first_reads)) CDN reads for an already verified tree"
    else
      [[ -z "$pending" ]] && (( total_reads > first_reads )) || fail "the resolve step must search again after an unverifiable tree"
    fi
    resolution=$(cat "$TMP/resolve.outputs")
    [[ "$resolution" == "$(printf 'commit=%s\nkey=%s\nsource_commit=%s\ntip_key=%s\nbehind=%s\nbehind_hours=0' \
      "$publisher" "$(key "$source")" "$source" "$(key "$checked_out")" "$behind")" ]] \
      || fail "the nightly's resolved outputs must retain the attested publisher and app source:" "$resolution"
    grep -q "$publisher" "$TMP/step-summary" && grep -q "$source" "$TMP/step-summary" \
      || fail "the nightly summary must retain the publishing commit and the app source"
  )
}
publish "$legacy_commit" ""
app_after_publication=$(git -C "$src" rev-parse HEAD)
check_nightly_handoff "$legacy_commit" "$app_after_publication" 0 yes

tip_unpublished=$(change eight "tui eight (unpublished)")
check_nightly_handoff "$legacy_commit" "$app_after_publication" 1 yes
publish "$tip_unpublished" "$(printf '0%.0s' {1..64})"
check_nightly_handoff "$legacy_commit" "$app_after_publication" 1 no

: "$old"
echo "PASS: resolve-newest-published picks the newest verified published tree without waiting"
