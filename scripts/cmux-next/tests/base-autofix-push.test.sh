#!/usr/bin/env bash
# scripts/cmux-next/base-autofix-push.sh lands base autofix's repair commit on
# feat-cmux-next even when the branch moved during the run, file by file: a file
# lands unless the move touched its input areas, a newer commit wrote it, or an
# export or input it is built from waits. Before it, a run that saw the branch
# move failed, and with a push every minute or two no repair landed for hours
# (the settings exports stayed stale from 05:27 on 2026-10-19).
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-push.sh"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$tmp"'
# shellcheck source=scripts/cmux-next/tests/lib/action-parity-stub.sh
source "$here/lib/action-parity-stub.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
# No background git: a push or a commit starts a detached `git gc --auto` / maintenance run in
# the repository, and one still writing there made the next `rm -rf "$tmp/remote.git"` fail with
# "Directory not empty" (cmux-next run 42965233728). GIT_CONFIG_* reaches every git below, the
# script's own included.
export GIT_CONFIG_COUNT=4 \
  GIT_CONFIG_KEY_0=gc.auto GIT_CONFIG_VALUE_0=0 \
  GIT_CONFIG_KEY_1=maintenance.auto GIT_CONFIG_VALUE_1=false \
  GIT_CONFIG_KEY_2=receive.autogc GIT_CONFIG_VALUE_2=false \
  GIT_CONFIG_KEY_3=gc.autoDetach GIT_CONFIG_VALUE_3=false
fail() { echo "FAIL: $*" >&2; exit 1; }
# A generated file whose inputs (the action exports) the edits below never touch.
gen=web/data/cmux-shortcuts.generated.json
cap=plans/cmux-next/daemon-capabilities.json

# A remote with one base commit, a clone at it holding a repair commit, and a
# second clone that pushes "other people's" commits.
setup() {
  with_cap="${1:-}"
  rm -rf "$tmp/remote.git" "$tmp/bot" "$tmp/lane"
  git_fixture_init --bare -b feat "$tmp/remote.git"
  git clone -q "$tmp/remote.git" "$tmp/lane" 2>/dev/null
  (cd "$tmp/lane" && git checkout -q -b feat && mkdir -p web/data \
    && echo src > source.txt && echo old > "$gen" \
    && if [[ "$with_cap" == cap ]]; then mkdir -p "$(dirname "$cap")" && echo old > "$cap"; fi \
    && git add -A && git commit -q -m base && git push -q origin feat)
  git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"  # actions/checkout is shallow
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && echo repaired > "$gen" \
    && if [[ "$with_cap" == cap ]]; then echo repaired > "$cap"; fi \
    && git commit -q -am "chore(next): base autofix")
}
lane_push() { # <file> <text>
  (cd "$tmp/lane" && git pull -q --ff-only origin feat && mkdir -p "$(dirname "$1")" && echo "$2" > "$1" && git add -A \
    && git commit -q -m "lane edits $1" && git push -q origin feat)
}
remote_tip() { git -C "$tmp/remote.git" rev-parse feat; }
remote_show() { git -C "$tmp/remote.git" show "feat:$1"; }
run() { (cd "$tmp/bot" && bash "$script" "$tmp/remote.git" feat "$base"); }

# 1. The branch did not move: a plain push of the repair.
setup
repair="$(git -C "$tmp/bot" rev-parse HEAD)"
run > "$tmp/out" || fail "an unmoved branch did not take the repair: $(cat "$tmp/out")"
[[ "$(remote_tip)" == "$repair" ]] || fail "the remote is not at the repair commit"

# Catalog parity is checked on the exact candidate before any automatic push.
setup
before="$(remote_tip)"
if STUB_ACTION_PARITY_STATUS=1 run > "$tmp/out" 2>&1; then
  fail "a catalog parity failure published the repair"
fi
[[ "$(remote_tip)" == "$before" ]] || fail "the parity failure moved the remote"
grep -q 'swift_parity' "$tmp/out" || fail "the refusal does not name the failing parity check"
setup
lane_push source.txt "moved before parity"
STUB_ACTION_PARITY_LOG="$tmp/parity-heads" run > "$tmp/out" 2>&1 || fail "a parity-checked repair failed: $(cat "$tmp/out")"
[[ "$(tail -1 "$tmp/parity-heads")" == "$(remote_tip)" ]] || fail "parity checked an older head than the pushed candidate"

# A candidate failing only tests the tip already fails is no worse than the tip: it lands
# (the CI target graph was refused for hours behind the tip's own stale action exports, job 137598172367).
setup
lane_push source.txt "tip already fails parity"
tip_red="$(remote_tip)"
printf '%s action_list_export_matches\n* english_catalog_equals_the_swift_dump\n' "$tip_red" > "$tmp/parity-fails"
rm -f "$tmp/parity-targets"
STUB_ACTION_PARITY_TARGETS="$tmp/parity-targets" STUB_ACTION_PARITY_FAILS="$tmp/parity-fails" run > "$tmp/out" 2>&1 || fail "a repair failing only the tip's own parity tests was refused: $(cat "$tmp/out")"
[[ "$(remote_show "$gen")" == repaired ]] || fail "the repair did not land on a tip that already fails parity"
# The tip's checkout builds into its own target dir: the tests bake their checkout's path in, and a
# shared one left the candidate's next run reading the deleted tip tree (run 46102037292).
grep -q '^tip ' "$tmp/parity-targets" || fail "the tip was not checked in its own checkout: $(cat "$tmp/parity-targets")"
shared="$(LC_ALL=C comm -12 <(sed -n 's/^main //p' "$tmp/parity-targets" | LC_ALL=C sort -u) <(sed -n 's/^tip //p' "$tmp/parity-targets" | LC_ALL=C sort -u))"
[[ -z "$shared" ]] || fail "the tip's parity check built into the candidate's target dir: $shared"
grep -q 'adds no failure' "$tmp/out" || fail "the landing does not say the tip fails parity too"
[[ -z "$(git -C "$tmp/bot" worktree list --porcelain | grep -c '^worktree ' | grep -vx 1)" ]] || fail "the tip's parity checkout was left behind"
# A test that passes at the tip and fails on the candidate still refuses.
setup
lane_push source.txt "tip passes one parity test"
tip_red="$(remote_tip)"
printf '!%s english_catalog_equals_the_swift_dump\n* action_list_export_matches\n' "$tip_red" > "$tmp/parity-fails"
before="$(remote_tip)"
if STUB_ACTION_PARITY_FAILS="$tmp/parity-fails" run > "$tmp/out" 2>&1; then fail "a repair breaking a parity test the tip passes was pushed"; fi
[[ "$(remote_tip)" == "$before" ]] || fail "a repair breaking a parity test the tip passes moved the remote"
grep -q 'passing at the tip.*english_catalog_equals_the_swift_dump' "$tmp/out" || fail "the refusal does not name the newly failing test: $(cat "$tmp/out")"

setup
lane_push source.txt "moved before failed parity"
before="$(remote_tip)"
if STUB_ACTION_PARITY_STATUS=1 run > "$tmp/out" 2>&1; then fail "a moved candidate ignored failed parity"; fi
[[ "$(remote_tip)" == "$before" ]] || fail "a moved candidate published despite failed parity"

# A parity red the base tip has too, on a repair that writes none of parity's inputs, does not drop the repair
# (run 45101521205 dropped a stale-lock fix for the base's own swift_parity red, 2026-11-23).
setup
repair="$(git -C "$tmp/bot" rev-parse HEAD)"
STUB_ACTION_PARITY_STATUS=1 STUB_ACTION_PARITY_TIP_STATUS=1 run > "$tmp/out" 2>&1 \
  || fail "a base-red parity dropped a repair that writes none of its inputs: $(cat "$tmp/out")"
[[ "$(remote_tip)" == "$repair" ]] || fail "the repair did not land past the base's own parity red"
grep -q 'fails at the base tip' "$tmp/out" || fail "the push does not say the parity red is the base's"
# The same red refuses a repair that writes a parity input.
setup
(cd "$tmp/bot" && mkdir -p plans/cmux-next && echo '{}' > plans/cmux-next/action-catalog.json \
  && git add -A && git commit -q --amend --no-edit)
before="$(remote_tip)"
if STUB_ACTION_PARITY_STATUS=1 STUB_ACTION_PARITY_TIP_STATUS=1 run > "$tmp/out" 2>&1; then
  fail "a repair that writes a parity input landed on a parity red"
fi
[[ "$(remote_tip)" == "$before" ]] || fail "a parity-input repair moved the remote on a parity red"

# Cargo receives no publication credentials; the push still gets its own Git header.
setup
mkdir -p "$tmp/bot/.git/hooks"
cat > "$tmp/bot/.git/hooks/pre-push" <<'HOOK'
#!/usr/bin/env bash
git config --get http.https://example.invalid/.extraheader > "$STUB_PUSH_AUTH"
HOOK
chmod +x "$tmp/bot/.git/hooks/pre-push"
git -C "$tmp/bot" config core.hooksPath "$tmp/bot/.git/hooks"
auth_index="${GIT_CONFIG_COUNT:-0}"
(cd "$tmp/bot" && env "GIT_CONFIG_COUNT=$((auth_index + 1))" \
  "GIT_CONFIG_KEY_$auth_index=http.https://example.invalid/.extraheader" \
  "GIT_CONFIG_VALUE_$auth_index=AUTHORIZATION: basic fixture-token" \
  TOKEN=fixture-token GH_TOKEN=fixture-token GITHUB_TOKEN=fixture-token STUB_PUSH_AUTH="$tmp/push-auth" \
  bash "$script" "$tmp/remote.git" feat "$base") > "$tmp/out" 2>&1 \
  || fail "credentials were not isolated from parity: $(cat "$tmp/out")"
[[ "$(cat "$tmp/push-auth")" == 'AUTHORIZATION: basic fixture-token' ]] || fail "the push lost its own credentials"

# 2. The branch moved in files the repair does not write: the repair lands on the new tip.
setup
lane_push source.txt "src v2"
moved="$(remote_tip)"
run > "$tmp/out" || fail "a moved branch did not take the repair: $(cat "$tmp/out")"
[[ "$(git -C "$tmp/remote.git" rev-parse feat^)" == "$moved" ]] || fail "the repair is not on top of the moved tip"
[[ "$(remote_show "$gen")" == repaired ]] || fail "the repair's file is not on the branch"
[[ "$(remote_show source.txt)" == "src v2" ]] || fail "the moved tip's change was lost"
grep -q "moved" "$tmp/out" || fail "the run does not say the branch moved"

# A capability source move holds the run's export instead of landing a catalog
# parsed from the older tip.
setup cap
lane_push Packages/macOS/CmuxNext/Sources/CmuxNextDaemon/Connection/DaemonEndpoint.swift "capability source v2"
moved="$(remote_tip)"
if run > "$tmp/out" 2>&1; then fail "a capability export made before its source moved was pushed"; fi
[[ "$(remote_show "$cap")" == old ]] || fail "the stale capability export landed after its source moved"
grep -qF "$cap" "$tmp/out" || fail "the capability refusal does not name the export: $(cat "$tmp/out")"

# 3. A commit since touched a file the repair writes: nothing is pushed, and the run fails.
setup
lane_push "$gen" "lane wrote it"
moved="$(remote_tip)"
if run > "$tmp/out" 2>&1; then fail "a repair over a newer edit of its file was pushed"; fi
[[ "$(remote_tip)" == "$moved" ]] || fail "the remote moved although the repair was refused"
grep -qF "$gen" "$tmp/out" || fail "the refusal does not name the file: $(cat "$tmp/out")"

# 4. An earlier base autofix run already replayed its repair of the same file: this run's
#    repair (from a newer tree) wins instead of being refused by the bot's own commit.
setup
lane_push source.txt "src v2"
(cd "$tmp/lane" && git pull -q --ff-only origin feat && echo "older repair" > "$gen" \
  && git commit -q -am "chore(next): base autofix at 0123456789ab" && git push -q origin feat)
moved="$(remote_tip)"
run > "$tmp/out" 2>&1 || fail "a repair over an earlier autofix commit was refused: $(cat "$tmp/out")"
[[ "$(git -C "$tmp/remote.git" rev-parse feat^)" == "$moved" ]] || fail "the repair is not on top of the bot's commit"
[[ "$(remote_show "$gen")" == repaired ]] || fail "the newer repair did not replace the older one"
[[ "$(remote_show source.txt)" == "src v2" ]] || fail "the moved tip's change was lost"

# 5. The tip already holds exactly this repair: nothing is pushed, and the run passes.
setup
(cd "$tmp/lane" && git pull -q --ff-only origin feat && echo repaired > "$gen" \
  && git commit -q -am "chore(next): base autofix at 0123456789ab" && git push -q origin feat)
moved="$(remote_tip)"
run > "$tmp/out" 2>&1 || fail "an already-landed repair failed the run: $(cat "$tmp/out")"
[[ "$(remote_tip)" == "$moved" ]] || fail "an empty repair commit was pushed"

# 6. The repair adds a file in a directory a newer commit deleted: refused, nothing pushed.
setup
(cd "$tmp/lane" && mkdir -p cmux-tui/bindings/page && echo src > cmux-tui/bindings/page/source.txt && git add -A && git commit -q -m "add page" && git push -q origin feat)
rm -rf "$tmp/bot"; git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"
base="$(git -C "$tmp/bot" rev-parse HEAD)"
(cd "$tmp/bot" && mkdir -p cmux-tui/bindings/page && echo gen > cmux-tui/bindings/page/generated.txt && git add -A && git commit -q -m "chore(next): base autofix")
(cd "$tmp/lane" && git rm -q -r cmux-tui/bindings/page && git commit -q -m "drop page" && git push -q origin feat)
moved="$(remote_tip)"
if run > "$tmp/out" 2>&1; then fail "a generated file for a deleted directory was pushed"; fi
[[ "$(remote_tip)" == "$moved" ]] || fail "the remote moved although the repair was refused"
grep -q "cmux-tui/bindings/page/generated.txt" "$tmp/out" || fail "the refusal does not name the file: $(cat "$tmp/out")"

# The cmux NEXT tree from here on: the settings exports (schema, docs/mdm) read
# CmuxNextSettings; the strings tables and the defaults snapshot follow them; the CI
# target graph reads Packages/. A fake defaults_guard.py derives the snapshot from the
# settings schema and a flag file, as the real one reads the schema and flags across the
# sources; the fake flag file sits outside every input area so a flag edit moves nothing else.
setup_next() {
  rm -rf "$tmp/remote.git" "$tmp/bot" "$tmp/lane"
  git_fixture_init --bare -b feat "$tmp/remote.git"
  git clone -q "$tmp/remote.git" "$tmp/lane" 2>/dev/null
  (cd "$tmp/lane" && git checkout -q -b feat \
    && mkdir -p Packages/macOS/CmuxNext/Sources/CmuxNextSettings schemas/settings \
      docs/mdm schemas/defaults scripts/ci webviews/src/pages/home/generated \
    && echo "setting v1" > Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift \
    && echo "flag on" > Flags.swift \
    && echo "graph old" > Packages/macOS/CmuxNext/ci-target-graph.json \
    && echo "schema old" > schemas/settings/settings-schema.json \
    && echo "plist old" > docs/mdm/com.manaflow.cmux.plist \
    && echo "mdm old" > docs/mdm/com.manaflow.cmux.json \
    && echo "strings old" > webviews/src/pages/home/generated/strings.json \
    && cat > scripts/ci/defaults_guard.py <<'GUARD' &&
import pathlib, subprocess, sys
# source-stamp --ref R: the stamp R's settings sources give.
if sys.argv[1:2] == ["source-stamp"]:
    ref = sys.argv[sys.argv.index("--ref") + 1]
    source = subprocess.run(["git", "show", f"{ref}:Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift"],
                            capture_output=True, text=True, check=True).stdout.strip()
    print(f"stamp for {source}")
    sys.exit(0)
r = pathlib.Path(".")
out = r.joinpath("schemas/settings/settings-schema.json").read_text() + r.joinpath("Flags.swift").read_text()
r.joinpath("schemas/defaults/cmux-next.json").write_text(out)
GUARD
    python3 scripts/ci/defaults_guard.py snapshot \
    && git add -A && git commit -q -m base && git push -q origin feat)
  git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && echo "graph new" > Packages/macOS/CmuxNext/ci-target-graph.json \
    && echo "schema new" > schemas/settings/settings-schema.json \
    && echo "plist new" > docs/mdm/com.manaflow.cmux.plist \
    && echo "mdm new" > docs/mdm/com.manaflow.cmux.json \
    && echo "strings new" > webviews/src/pages/home/generated/strings.json \
    && python3 scripts/ci/defaults_guard.py snapshot \
    && git commit -q -am "chore(next): base autofix at ${base:0:12}")
}
lane_commit() { # <subject> <file> <text> [<file> <text>]...
  local subject="$1"; shift
  (cd "$tmp/lane" && git pull -q --ff-only origin feat \
    && while (( $# )); do mkdir -p "$(dirname "$1")" && echo "$2" > "$1" && shift 2; done \
    && git add -A && git commit -q -m "$subject" && git push -q origin feat)
}
settings_files=(schemas/settings/settings-schema.json docs/mdm/com.manaflow.cmux.plist docs/mdm/com.manaflow.cmux.json)

# A mixed settings/action repair cannot salvage the settings half when parity fails.
setup_next
(cd "$tmp/bot" && mkdir -p plans/cmux-next && echo 'new surface' > plans/cmux-next/action-surfaces.json \
  && echo 'new dump' > plans/cmux-next/action-catalog.json && git add plans/cmux-next \
  && git commit -q --amend --no-edit)
before="$(remote_tip)"
if STUB_ACTION_PARITY_STATUS=1 run > "$tmp/out" 2>&1; then fail "mixed exports ignored failed parity"; fi
[[ "$(remote_tip)" == "$before" ]] || fail "mixed exports partially published despite failed parity"
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema old" ]] || fail "settings were salvaged from a failed candidate"

# 7. feat-cmux-next moved during the ten-minute Mac export and the move touched CmuxNextSettings,
#    the exports' inputs (a revert, say). The exports made at BASE_SHA could be wrong at the tip,
#    so none of them lands, nor what is built from them or the same Packages/ inputs; the run
#    fails and names them, and the newer run regenerates them (#22474's rule).
setup_next
lane_commit "lane edits a setting" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2"
moved="$(remote_tip)"
if run > "$tmp/out" 2>&1; then fail "exports whose inputs moved passed the run"; fi
[[ "$(remote_tip)" == "$moved" ]] || fail "a repair whose inputs all moved was pushed"
for f in "${settings_files[@]}"; do
  [[ "$(remote_show "$f")" == *old ]] || fail "$f landed although its inputs moved: $(remote_show "$f")"
done
grep -q "schemas/settings/settings-schema.json" "$tmp/out" || fail "the run does not name the held export: $(cat "$tmp/out")"

# 8. The base workflow lands its repair through base-autofix-land.sh, which pushes with
#    base-autofix-push.sh, so the runs here are the path feat-cmux-next takes.
workflow="$here/../../../.github/workflows/cmux-next-base-autofix.yml"
# shellcheck disable=SC2016 # the workflow's own text
grep -qF 'scripts/cmux-next/base-autofix-land.sh "$remote" feat-cmux-next "$HEAD_SHA"' "$workflow" \
  || fail "the Push the repairs step does not land the repair with base-autofix-land.sh"
grep -qF 'base-autofix-push.sh' "$here/../base-autofix-land.sh" \
  || fail "base-autofix-land.sh does not push with base-autofix-push.sh"

# 9. A newer commit wrote one repaired file: only that file waits, the rest lands, and the run
#    fails, so the next run still diffs from an older successful one.
setup_next
lane_commit "lane regenerates the graph" Packages/macOS/CmuxNext/ci-target-graph.json "graph lane"
if run > "$tmp/out" 2>&1; then fail "a partial repair passed the run"; fi
[[ "$(remote_show Packages/macOS/CmuxNext/ci-target-graph.json)" == "graph lane" ]] || fail "the newer graph was overwritten"
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema new" ]] \
  || fail "the settings exports did not land beside a newer graph: $(cat "$tmp/out")"
grep -q "ci-target-graph.json" "$tmp/out" || fail "the run does not name the file it left: $(cat "$tmp/out")"
[[ "$(remote_show webviews/src/pages/home/generated/strings.json)" == "strings old" ]] \
  || fail "strings whose Packages/ inputs moved landed"
[[ "$(remote_show schemas/defaults/cmux-next.json)" == "$(printf 'schema old\nflag on')" ]] \
  || fail "the defaults snapshot landed beside a file that waits: $(remote_show schemas/defaults/cmux-next.json)"

# 10. The settings exports land together or not at all: a newer commit that wrote only the plist
#     keeps the schema and the other docs/mdm files out too, and the strings tables built from the schema.
setup_next
lane_commit "lane regenerates the plist" docs/mdm/com.manaflow.cmux.plist "plist lane"
if run > "$tmp/out" 2>&1; then fail "a repair without its settings exports passed the run"; fi
[[ "$(remote_show docs/mdm/com.manaflow.cmux.plist)" == "plist lane" ]] || fail "the newer plist was overwritten"
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema old" ]] || fail "the schema landed without the plist"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.json)" == "mdm old" ]] || fail "docs/mdm landed without the plist"
[[ "$(remote_show webviews/src/pages/home/generated/strings.json)" == "strings old" ]] || fail "strings built from a held-back schema landed"
[[ "$(remote_show Packages/macOS/CmuxNext/ci-target-graph.json)" == "graph new" ]] || fail "the graph did not land: $(cat "$tmp/out")"

# 11. A repair made from a newer tree already landed (a late re-run of an older run): the older
#     repair never overwrites it.
setup_next
lane_commit "lane edits a setting" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2"
newer="$(remote_tip)"
lane_commit "chore(next): base autofix at ${newer:0:12}" schemas/settings/settings-schema.json "schema newer" \
  docs/mdm/com.manaflow.cmux.plist "plist newer" docs/mdm/com.manaflow.cmux.json "mdm newer"
if run > "$tmp/out" 2>&1; then fail "an older repair under a newer one passed the run"; fi
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema newer" ]] || fail "an older run overwrote a newer repair"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.plist)" == "plist newer" ]] || fail "an older run overwrote a newer plist"

# 12. The defaults snapshot reads flags anywhere in the sources, so on a moved tip it is derived
#     again there from the landed exports, never copied from BASE_SHA.
setup_next
lane_commit "lane flips a flag" Flags.swift "flag off"
run > "$tmp/out" 2>&1 || fail "the repair with a snapshot did not land: $(cat "$tmp/out")"
[[ "$(remote_show schemas/defaults/cmux-next.json)" == "$(printf 'schema new\nflag off')" ]] \
  || fail "the snapshot is not the moved tip's: $(remote_show schemas/defaults/cmux-next.json)"

# 13. The retries are bounded: a remote whose branch moves under every push ends the run after
#     the attempts.
setup_next
cat > "$tmp/remote.git/hooks/pre-receive" <<'HOOK'
#!/bin/sh
unset GIT_QUARANTINE_PATH GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
tree="$(git rev-parse feat^{tree})"
moved="$(echo moved | git commit-tree "$tree" -p feat)"
git update-ref refs/heads/feat "$moved"
exit 1
HOOK
chmod +x "$tmp/remote.git/hooks/pre-receive"
rc=0
(cd "$tmp/bot" && CMUX_BASE_AUTOFIX_PUSH_ATTEMPTS=2 timeout 60 bash "$script" "$tmp/remote.git" feat "$base") > "$tmp/out" 2>&1 || rc=$?
# 75: kept moving, which base-autofix-land.sh passes (the newest push's run repairs it).
[[ "$rc" == 75 ]] || fail "a branch that kept moving exited $rc, not 75: $(cat "$tmp/out")"
grep -q "attempt 2 of 2" "$tmp/out" || fail "the run did not stop after its attempts: $(cat "$tmp/out")"
grep -q "kept moving" "$tmp/out" || fail "the run does not say the branch kept moving: $(cat "$tmp/out")"

# 14. A push rejected while the branch stays put is no race: the run fails at once and says so.
setup_next
printf '#!/bin/sh\nexit 1\n' > "$tmp/remote.git/hooks/pre-receive"; chmod +x "$tmp/remote.git/hooks/pre-receive"
if run > "$tmp/out" 2>&1; then fail "a rejected push passed the run"; fi
grep -q "rejected" "$tmp/out" || fail "the run does not say the push was rejected: $(cat "$tmp/out")"
if grep -q "attempt 2" "$tmp/out"; then fail "an unmoved rejection was retried: $(cat "$tmp/out")"; fi

# 15. History since BASE_SHA that can't be read holds everything: an unreadable range never reads
#     as "no newer writes" (git log fails, say after a bad fetch).
setup_next
lane_commit "lane edits a doc" README.md "lane"
moved="$(remote_tip)"
mkdir -p "$tmp/fakebin"
# The git binary, never a wrapper on PATH that would exec this fake again (tests/real_git.py).
real_git="$(python3 "$here/../../../tests/real_git.py")" || exit 2
printf '#!/bin/sh\n[ "$1" = log ] && [ -n "$FAIL_GIT_LOG" ] && exit 128\nexec "%s" "$@"\n' "$real_git" > "$tmp/fakebin/git"
chmod +x "$tmp/fakebin/git"
if (cd "$tmp/bot" && PATH="$tmp/fakebin:$PATH" FAIL_GIT_LOG=1 bash "$script" "$tmp/remote.git" feat "$base") > "$tmp/out" 2>&1; then
  fail "a run that could not read the newer commits passed: $(cat "$tmp/out")"
fi
[[ "$(remote_tip)" == "$moved" ]] || fail "a repair landed although the newer commits were unreadable"
grep -q "cannot read the commits" "$tmp/out" || fail "the run does not say why: $(cat "$tmp/out")"

# 16. Only a commit's subject marks it as base autofix's own: a lane commit that quotes an autofix
#     subject in its body (a squash merge, say) is a newer write like any other, and its file waits.
setup
(cd "$tmp/lane" && git pull -q --ff-only origin feat && echo "lane wrote it" > "$gen" \
  && git commit -q -am "lane edits $gen" -m "chore(next): base autofix at 0123456789ab" && git push -q origin feat)
moved="$(remote_tip)"
if run > "$tmp/out" 2>&1; then fail "a repair over a lane commit quoting an autofix subject was pushed: $(cat "$tmp/out")"; fi
[[ "$(remote_show "$gen")" == "lane wrote it" ]] || fail "the lane's newer write was overwritten"
[[ "$(remote_tip)" == "$moved" ]] || fail "the remote moved although the repair was refused"

# The settings exports made at SETTINGS_MADE_AT (the 4th argument): the Mac job regenerates them on
# the newest tip when their inputs moved during the run (base-autofix-settings-exports.sh).
settings_exports=(schemas/settings/settings-schema.json docs/mdm/com.manaflow.cmux.plist docs/mdm/com.manaflow.cmux.json)
run_at() { (cd "$tmp/bot" && bash "$script" "$tmp/remote.git" feat "$base" "$1"); }
# The bot's repair writes only these of its files (the rest stay as at BASE_SHA).
repair_only() {
  (cd "$tmp/bot" && for f in $(git diff --name-only HEAD^ HEAD); do
      keep=0; for p in "$@"; do [[ "$f" == "$p" ]] && keep=1; done
      (( keep )) || git checkout -q HEAD^ -- "$f"
    done && git commit -q --amend --no-edit)
}
settings_set=("${settings_exports[@]}" schemas/defaults/cmux-next.json)

# 17. (a) Exports regenerated on the moved tip (made at T1, after its settings change) land there,
#     and on a tip that moved again elsewhere: their inputs did not move after T1.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane edits a setting" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2"
made="$(remote_tip)"
lane_commit "lane edits a doc" README.md "lane"
moved="$(remote_tip)"
run_at "$made" > "$tmp/out" 2>&1 || fail "exports made at the moved tip did not land: $(cat "$tmp/out")"
[[ "$(git -C "$tmp/remote.git" rev-parse feat^)" == "$moved" ]] || fail "the exports are not on top of the newest tip"
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema new" ]] || fail "the schema made at the tip did not land"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.plist)" == "plist new" ]] || fail "the plist made at the tip did not land"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.json)" == "mdm new" ]] || fail "docs/mdm made at the tip did not land"
[[ "$(remote_show schemas/defaults/cmux-next.json)" == "$(printf 'schema new\nflag on')" ]] \
  || fail "the snapshot was not derived on the tip from the landed exports: $(remote_show schemas/defaults/cmux-next.json)"

# 18. (a) An export the tip's regeneration left as it was at BASE_SHA still replaces what the
#     tip holds: the repair carries the whole export made at T1, not only its diff from BASE_SHA.
setup_next
repair_only schemas/settings/settings-schema.json docs/mdm/com.manaflow.cmux.plist schemas/defaults/cmux-next.json
lane_commit "lane edits a setting and a stale doc" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2" \
  docs/mdm/com.manaflow.cmux.json "mdm stale"
made="$(remote_tip)"
run_at "$made" > "$tmp/out" 2>&1 || fail "exports made at the moved tip did not land: $(cat "$tmp/out")"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.json)" == "mdm old" ]] \
  || fail "docs/mdm as made at the tip did not replace the tip's stale copy: $(remote_show docs/mdm/com.manaflow.cmux.json)"

# 19. (b) An export made at T1 whose inputs moved after T1 lands as progress, the way the action
#     exports do: the tip's committed copy is older still, and the next run makes them on the newer
#     tip. Holding it meant none landed while settings merges outran the Mac job (2026-11-23: the
#     settings.agents.cmuxMcp.ask row #51725 removed stayed in the schema, red in every web bundle build).
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane edits a setting" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2"
made="$(remote_tip)"
lane_commit "lane edits it again" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v3"
moved="$(remote_tip)"
run_at "$made" > "$tmp/out" 2>&1 || true
[[ "$(git -C "$tmp/remote.git" rev-parse feat^)" == "$moved" ]] || fail "the exports made at T1 did not land on the moved tip: $(cat "$tmp/out")"
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema new" ]] || fail "the schema made at T1 did not land as progress: $(cat "$tmp/out")"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.plist)" == "plist new" ]] || fail "the plist made at T1 did not land as progress"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.json)" == "mdm new" ]] || fail "docs/mdm made at T1 did not land as progress"
grep -q "::warning::.*settings exports' inputs after ${made:0:12}.*progress" "$tmp/out" \
  || fail "the run does not say the exports landed as progress: $(cat "$tmp/out")"

# 20. (b) A made-at commit that is not between BASE_SHA and the tip proves nothing: the exports wait.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane edits a doc" README.md "lane"
moved="$(remote_tip)"
if run_at "$(printf 'de%.0s' {1..20})" > "$tmp/out" 2>&1; then fail "exports made at an unknown commit passed the run"; fi
[[ "$(remote_tip)" == "$moved" ]] || fail "exports made at an unknown commit were pushed"
grep -q "made at" "$tmp/out" || fail "the run does not say why the exports wait: $(cat "$tmp/out")"

# 21. (d) Someone else regenerated the exports on the tip after moving their sources. Whether the
#     tip's copies are current takes the Mac export to say (the source stamp is derived, not
#     committed), so the held settings exports wait, the tip's copies stay, and the run fails.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane regenerates the exports" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2" \
  schemas/settings/settings-schema.json "schema lane"
if run > "$tmp/out" 2>&1; then fail "held settings exports passed the run: $(cat "$tmp/out")"; fi
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema lane" ]] || fail "the tip's own export was overwritten"
grep -q "schemas/settings/settings-schema.json" "$tmp/out" || fail "the run does not name the held export: $(cat "$tmp/out")"

# 21b. A made-at commit that exists but is not between BASE_SHA and the tip (here the repair itself)
#      holds the exports and fails the run with an error, even when the tip has its own exports:
#      a bad SETTINGS_MADE_AT is a workflow defect, never a silent pass.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane regenerates the exports" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2" \
  schemas/settings/settings-schema.json "schema lane"
moved="$(remote_tip)"
if run_at "$(git -C "$tmp/bot" rev-parse HEAD)" > "$tmp/out" 2>&1; then
  fail "exports made at a commit off the branch passed the run: $(cat "$tmp/out")"
fi
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema lane" ]] || fail "exports made off the branch landed"
grep -q "::error::.*made at" "$tmp/out" || fail "the run does not raise an error for the made-at commit: $(cat "$tmp/out")"

# 21c. What changed after SETTINGS_MADE_AT can't be read (the areas script fails on that range):
#      the exports never land as if nothing moved. Here the settings did move after T1.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane edits a setting" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2" marker.txt "made here"
made="$(remote_tip)"
lane_commit "lane edits it again" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v3"
moved="$(remote_tip)"
# Fails on any range without marker.txt, i.e. on SETTINGS_MADE_AT..tip but not on BASE..tip.
printf '#!/usr/bin/env bash\nin="$(cat)"\ngrep -qx marker.txt < <(printf "%%s\\n" "$in") || exit 3\nexec "%s" < <(printf "%%s\\n" "$in")\n' \
  "$here/../autofix-areas.sh" > "$tmp/flaky-areas.sh"
chmod +x "$tmp/flaky-areas.sh"
if (cd "$tmp/bot" && CMUX_BASE_AUTOFIX_AREAS="$tmp/flaky-areas.sh" bash "$script" "$tmp/remote.git" feat "$base" "$made") > "$tmp/out" 2>&1; then
  fail "a run that could not read what moved after SETTINGS_MADE_AT passed: $(cat "$tmp/out")"
fi
[[ "$(remote_tip)" == "$moved" ]] || fail "exports landed although what moved after they were made was unreadable"
grep -q "cannot read" "$tmp/out" || fail "the run does not say why: $(cat "$tmp/out")"

# 21d. The settings exports' inputs are what their source stamp hashes: a move of a settings-area
#      path that is no stamp input (here a note beside the sources) leaves the tip's sources giving the
#      stamp of the commit the exports were made at, so they land, and the run passes. Before it they
#      waited on every run.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane adds a note" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/NOTES.md "a note"
moved="$(remote_tip)"
run > "$tmp/out" 2>&1 || fail "exports whose stamp inputs did not move were held: $(cat "$tmp/out")"
[[ "$(git -C "$tmp/remote.git" rev-parse feat^)" == "$moved" ]] || fail "the exports are not on top of the moved tip"
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema new" ]] || fail "the schema did not land: $(remote_show schemas/settings/settings-schema.json)"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.plist)" == "plist new" ]] || fail "the plist did not land"

# 21e. The same exports wait when the move changed the regeneration itself: what it writes may differ.
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane edits the regeneration" scripts/cmux-next/regenerate-settings-exports.sh "# v2"
moved="$(remote_tip)"
if run > "$tmp/out" 2>&1; then fail "exports made by an older regeneration passed the run: $(cat "$tmp/out")"; fi
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema old" ]] || fail "exports made by an older regeneration landed"

# 21f. A real source move holds them when no SETTINGS_MADE_AT names where they were made (#22474;
#      with one, 19 lands them as progress).
setup_next
repair_only "${settings_set[@]}"
lane_commit "lane edits a setting" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v2"
if run > "$tmp/out" 2>&1; then fail "exports whose sources the tip moved passed the run: $(cat "$tmp/out")"; fi
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema old" ]] || fail "exports whose sources moved landed"

# 21g. With SETTINGS_MADE_AT, a newer commit's own copy of an export still holds them as progress
#      would not: a revert that carried its export writes it, and its copy stays.
setup_next
repair_only "${settings_set[@]}"
made="$(remote_tip)"
lane_commit "lane reverts a setting with its export" Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift "setting v0" \
  schemas/settings/settings-schema.json "schema lane"
if run_at "$made" > "$tmp/out" 2>&1; then fail "exports a newer commit wrote passed the run: $(cat "$tmp/out")"; fi
[[ "$(remote_show schemas/settings/settings-schema.json)" == "schema lane" ]] || fail "the newer commit's own export was overwritten by progress"
[[ "$(remote_show docs/mdm/com.manaflow.cmux.plist)" == "plist old" ]] || fail "the settings exports did not wait whole"

# base-autofix-settings-exports.sh (the Mac job): regenerates on the newest tip while the inputs
# move, at most CMUX_BASE_AUTOFIX_SETTINGS_TRIES times, and says which commit it made them at.
regen_script="$here/../base-autofix-settings-exports.sh"
# A stand-in for regenerate-settings-exports.sh: the export names the source it was made from, and
# FAKE_MOVE pushes a lane commit after each regeneration (always, once, or elsewhere).
cat > "$tmp/fake-regenerate.sh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
out="$1"
source="$(cat Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift)"
echo "schema for $source" > schemas/settings/settings-schema.json
for f in schemas/settings/settings-schema.json docs/mdm/com.manaflow.cmux.json; do
  if [[ "${CMUX_SETTINGS_EXPORTS_ALL:-}" == 1 ]] || ! git diff --quiet -- "$f"; then
    mkdir -p "$out/$(dirname "$f")"; cp "$f" "$out/$f"; echo "regenerated: $f"
  fi
done
n="$(( $(cat "$FAKE_COUNT" 2>/dev/null || echo 0) + 1 ))"; echo "$n" > "$FAKE_COUNT"
case "$FAKE_MOVE" in
  always | once) [[ "$FAKE_MOVE" == always || "$n" == 1 ]] || exit 0
    file=Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift text="setting v$((n + 1))" ;;
  elsewhere) file=README.md text="readme $n" ;;
  notes) file=Packages/macOS/CmuxNext/Sources/CmuxNextSettings/NOTES.md text="note $n" ;;
  *) exit 0 ;;
esac
(cd "$FAKE_LANE" && git pull -q --ff-only origin feat && echo "$text" > "$file" && git add -A \
  && git commit -q -m "lane moves $file" && git push -q origin feat)
FAKE
chmod +x "$tmp/fake-regenerate.sh"
regen() { # <FAKE_MOVE> : runs the Mac step in a fresh shallow checkout of the remote's tip
  rm -rf "$tmp/mac" "$tmp/mac-out" "$tmp/count"
  git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/mac"
  (cd "$tmp/mac" && FAKE_MOVE="$1" FAKE_COUNT="$tmp/count" FAKE_LANE="$tmp/lane" \
    CMUX_SETTINGS_REGENERATE="$tmp/fake-regenerate.sh" bash "$regen_script" "$tmp/mac-out" "$tmp/remote.git" feat)
}

# 22. The inputs did not move: one regeneration, made at the run's own commit.
setup_next
start="$(remote_tip)"
regen none > "$tmp/out" 2>"$tmp/err" || fail "an unmoved regeneration failed: $(cat "$tmp/out" "$tmp/err")"
grep -qx "made at: $start" "$tmp/out" || fail "the exports are not made at the run's commit: $(cat "$tmp/out")"
[[ "$(cat "$tmp/mac-out/schemas/settings/settings-schema.json")" == "schema for setting v1" ]] || fail "the export is not the run's"
[[ "$(cat "$tmp/count")" == 1 ]] || fail "an unmoved regeneration ran $(cat "$tmp/count") times"

# 23. (a) The inputs moved once during the regeneration: it runs again on the newest tip, which it
#     names, and the export is that tip's.
setup_next
regen once > "$tmp/out" 2>"$tmp/err" || fail "a regeneration on the moved tip failed: $(cat "$tmp/out" "$tmp/err")"
grep -qx "made at: $(remote_tip)" "$tmp/out" || fail "the exports are not made at the newest tip: $(cat "$tmp/out")"
[[ "$(cat "$tmp/mac-out/schemas/settings/settings-schema.json")" == "schema for setting v2" ]] \
  || fail "the export is not the newest tip's: $(cat "$tmp/mac-out/schemas/settings/settings-schema.json")"
[[ "$(cat "$tmp/count")" == 2 ]] || fail "the regeneration ran $(cat "$tmp/count") times, not 2"
# Every export file comes along (docs/mdm here is the same as at the start): the repair carries the
# whole export made at the tip.
grep -qx "regenerated: docs/mdm/com.manaflow.cmux.json" "$tmp/out" && fail "an export the same as the run's commit was handed on"

# 24. Only the settings inputs count: a move elsewhere needs no second regeneration.
setup_next
start="$(remote_tip)"
regen elsewhere > "$tmp/out" 2>"$tmp/err" || fail "a regeneration past an unrelated move failed: $(cat "$tmp/out" "$tmp/err")"
grep -qx "made at: $start" "$tmp/out" || fail "an unrelated move made it regenerate: $(cat "$tmp/out")"
[[ "$(cat "$tmp/count")" == 1 ]] || fail "an unrelated move ran the regeneration $(cat "$tmp/count") times"

# 24b. A settings-area move that is no stamp input (a note beside the sources) needs no second
#      regeneration either: the tip's sources give the source stamp of the commit it was made at.
setup_next
start="$(remote_tip)"
regen notes > "$tmp/out" 2>"$tmp/err" || fail "a regeneration past a note failed: $(cat "$tmp/out" "$tmp/err")"
grep -qx "made at: $start" "$tmp/out" || fail "a note beside the sources made it regenerate: $(cat "$tmp/out")"
[[ "$(cat "$tmp/count")" == 1 ]] || fail "a note beside the sources ran the regeneration $(cat "$tmp/count") times"

# 25. (c) The inputs move under every regeneration: it stops after the tries, says so, and hands on
#     the newest export it made, as progress, named by the commit it was made at (base-autofix-push.sh
#     lands it unless a newer commit wrote the exports). Failing threw a finished export away.
setup_next
CMUX_BASE_AUTOFIX_SETTINGS_TRIES=3 regen always > "$tmp/out" 2>"$tmp/err" \
  || fail "a regeneration whose inputs never held handed on nothing: $(cat "$tmp/out" "$tmp/err")"
[[ "$(cat "$tmp/count")" == 3 ]] || fail "the regeneration ran $(cat "$tmp/count") times, not 3"
grep -q "::warning::.*progress" "$tmp/err" || fail "the run does not warn that the exports are progress: $(cat "$tmp/err")"
last="$(git -C "$tmp/remote.git" rev-parse feat^)"
grep -qx "made at: $last" "$tmp/out" || fail "the progress exports are not named by the tip of the last try ($last): $(cat "$tmp/out")"
[[ "$(cat "$tmp/mac-out/schemas/settings/settings-schema.json")" == "schema for setting v3" ]] \
  || fail "the handed-on export is not the last try's: $(cat "$tmp/mac-out/schemas/settings/settings-schema.json" 2>&1)"

# 25b. A try that used up the retry window starts no regeneration on the moved tip: a moved tip
#      rebuilds the package, and past the step's timeout the export already made was lost
#      (run 45126925631: try 1 made the export at 750e0b05 in two minutes, try 2 timed out at 40).
setup_next
start="$(remote_tip)"
CMUX_BASE_AUTOFIX_SETTINGS_RETRY_SECONDS=0 regen once > "$tmp/out" 2>"$tmp/err" \
  || fail "a regeneration past its retry window handed on nothing: $(cat "$tmp/out" "$tmp/err")"
[[ "$(cat "$tmp/count")" == 1 ]] || fail "a regeneration past its retry window ran $(cat "$tmp/count") times"
grep -qx "made at: $start" "$tmp/out" || fail "the progress exports are not named by the run's commit: $(cat "$tmp/out")"
grep -qx "regenerated: schemas/settings/settings-schema.json" "$tmp/out" || fail "the export made at the run's commit was not handed on: $(cat "$tmp/out")"
grep -q "::warning::.*retry window" "$tmp/err" || fail "the run does not say why it did not retry: $(cat "$tmp/err")"

# 26. The namespace lint's safe rewrite (a Swift file under Packages/) lands on a tip an unrelated
#     commit moved, and waits when the move touched Packages/, its inputs.
setup_swift() {
  setup_next
  lane_commit "lane adds a namespace type" Packages/a/A.swift "public enum A {}"
  rm -rf "$tmp/bot"; git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && echo "public struct A { public init() {} }" > Packages/a/A.swift \
    && git commit -q -am "chore(next): base autofix at ${base:0:12}")
}
setup_swift
lane_commit "lane edits the readme" README.md "readme v2"
run > "$tmp/out" 2>&1 || fail "a namespace rewrite did not land past an unrelated move: $(cat "$tmp/out")"
[[ "$(remote_show Packages/a/A.swift)" == "public struct A { public init() {} }" ]] \
  || fail "the namespace rewrite did not land: $(remote_show Packages/a/A.swift)"
setup_swift
lane_commit "lane edits another type" Packages/a/B.swift "public struct B {}"
if run > "$tmp/out" 2>&1; then fail "a namespace rewrite whose inputs moved passed the run"; fi
[[ "$(remote_show Packages/a/A.swift)" == "public enum A {}" ]] || fail "a namespace rewrite made for an older Packages/ landed"
# A reviewed exemption added to either baseline on the tip holds the rewrite too (#29577).
for baseline in scripts/lint-namespace-types-baseline.txt scripts/lint-ios-package-conventions-baseline.txt; do
  setup_swift
  lane_commit "lane exempts A" "$baseline" "Packages/a/A.swift:A"
  if run > "$tmp/out" 2>&1; then fail "a namespace rewrite passed past a $baseline move"; fi
  [[ "$(remote_show Packages/a/A.swift)" == "public enum A {}" ]] || fail "a namespace rewrite landed past a $baseline move"
done

# A daemon ABI surface follows SDK inputs, not unrelated Rust formatting inputs.
setup_daemon_surface() {
  setup
  surface=cmux-tui/spec/api-compat.surface.json
  lane_push "$surface" old
  (cd "$tmp/bot" && git reset -q --hard origin/feat && git fetch --no-recurse-submodules -q origin feat && git reset -q --hard FETCH_HEAD)
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && echo repaired > "$surface" && git commit -q -am "chore(next): base autofix")
}
setup_daemon_surface
lane_push cmux-tui/crates/unrelated/src/lib.rs '// unrelated formatting input'
run > "$tmp/out" 2>&1 || fail "daemon surface must land past unrelated Rust changes: $(cat "$tmp/out")"
[[ "$(remote_show "$surface")" == repaired ]] || fail "daemon surface repair did not land"
for input in cmux-tui/spec/sdk-schema.json cmux-tui/spec/api-compat.json \
  cmux-tui/spec/api-compat-fixtures.json cmux-tui/crates/cmux-api-compat/src/coverage.rs; do
  setup_daemon_surface
  lane_push "$input" changed
  if run > "$tmp/out" 2>&1; then fail "daemon surface landed after input $input changed"; fi
  [[ "$(remote_show "$surface")" == old ]] || fail "daemon surface was written from stale $input"
done

# The phone API contract lands past acpmux source moves that leave its real inputs (the acpmux IR, the SDK
# schema, hostd's lists) as the repair made them, and waits when one of those moved. 2026-11-30: run
# 46484315465 regenerated it, ~25 acpmux merges held it, and the base stayed red (cmux#70325).
setup_phone_api() {
  setup
  phone=cmux-next-ios/rust/crates/cmux-mobile-api/phone-api.json
  ir=cmux-tui/crates/acpmux/spec/acpmux-protocol.json
  (cd "$tmp/lane" && git pull -q --ff-only origin feat && mkdir -p "$(dirname "$phone")" "$(dirname "$ir")" \
    && echo stale > "$phone" && echo ir-v2 > "$ir" && git add -A && git commit -q -m "lane: acpmux IR v2" \
    && git push -q origin feat)
  (cd "$tmp/bot" && git fetch --no-recurse-submodules -q origin feat && git reset -q --hard FETCH_HEAD)
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && echo "made from ir-v2" > "$phone" && git commit -q -am "chore(next): base autofix at ${base:0:12}")
}
setup_phone_api
lane_push cmux-tui/crates/acpmux/src/server/requests.rs '// an acpmux change the IR does not see'
run > "$tmp/out" 2>&1 || fail "the phone contract did not land past an acpmux source move: $(cat "$tmp/out")"
[[ "$(remote_show "$phone")" == "made from ir-v2" ]] || fail "the phone contract was held by an acpmux move outside its inputs"
grep -q "phone API contract's inputs are the same" "$tmp/out" || fail "the run does not say why the contract landed"
for input in "$ir" cmux-tui/spec/sdk-schema.json cmux-next-ios/rust/crates/cmux-mobile-host/src/policy.rs; do
  setup_phone_api
  lane_push "$input" changed
  if run > "$tmp/out" 2>&1; then fail "the phone contract landed after its input $input changed"; fi
  [[ "$(remote_show "$phone")" == stale ]] || fail "the phone contract was written from a stale $input"
done

# The cargo repairs' files wait only for their own inputs, not for any commit under cmux-tui (run 51859240125).
setup_cargo_file() { # <path>
  setup
  (cd "$tmp/lane" && git pull -q --ff-only origin feat && mkdir -p "$(dirname "$1")" && echo stale > "$1" && git add -A \
    && git commit -q -m "lane: $1" && git push -q origin feat)
  (cd "$tmp/bot" && git fetch --no-recurse-submodules -q origin feat && git reset -q --hard FETCH_HEAD)
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && echo repaired > "$1" && git commit -q -am "chore(next): base autofix at ${base:0:12}")
}
while read -r made input; do
  setup_cargo_file "$made"
  lane_push cmux-tui/crates/cmux-tui-core/src/lib.rs '// not an input of this file'
  run > "$tmp/out" 2>&1 || fail "$made did not land past an unrelated cmux-tui commit: $(cat "$tmp/out")"
  [[ "$(remote_show "$made")" == repaired ]] || fail "$made was held by a cmux-tui commit outside its inputs"
  setup_cargo_file "$made"
  lane_push "$input" changed
  if run > "$tmp/out" 2>&1; then fail "$made landed after its input $input changed"; fi
  [[ "$(remote_show "$made")" == stale ]] || fail "$made was written from a stale $input"
done <<'FILES'
cmux-tui/spec/fixtures/cli-action-requests.json plans/cmux-next/action-surfaces.json
cmux-tui/spec/fixtures/cli-action-requests.json cmux-tui/crates/cmux-tui/src/cli/args.rs
cmux-tui/spec/fixtures/cli-action-requests.json cmux-tui/crates/cmux-tui/src/cli.rs
cmux-tui/spec/fixtures/cli-action-requests.json cmux-tui/crates/cmux-tui-core/src/resource/selector.rs
cmux-tui/spec/fixtures/cli-action-requests.json cmux-tui/crates/cmux-config/src/language.rs
cmux-tui/spec/fixtures/cli-action-requests.json cmux-tui/crates/cmux-apps/src/cli.rs
cmux-tui/spec/fixtures/cli-action-requests.json cmux-tui/Cargo.lock
cmux-tui/crates/acpmux/spec/acpmux-abi.surface.json cmux-tui/crates/acpmux/src/protocol/mod.rs
cmux-tui/crates/acpmux/spec/acpmux-abi.surface.json cmux-tui/crates/cmux-wallpaper-signature/src/lib.rs
cmux-tui/spec/wire/acpmux.json cmux-tui/crates/acpmux-core/src/hub.rs
cmux-tui/spec/wire/acpmux.json cmux-tui/Cargo.toml
cmux-tui/spec/wire/acpmux.json cmux-tui/crates/acpmux/src/protocol/mod.rs
cmux-tui/spec/wire/relay-frame.json cmux-tui/crates/cmux-transport/src/lib.rs
FILES

# A held Cargo lock is made again on the moved tip, never left stale there: #67155 moved cmux-rd-host and left
# cmux-tui/Cargo.lock stale; run 46267761313 fixed it, every base push in the next half hour moved a manifest,
# the lock was held, and swift_parity --locked on the tip's stale lock refused the whole repair. The fake
# cargo-locks.py derives each lock from its manifest, as `cargo update --workspace` does.
setup_locks() {
  setup
  (cd "$tmp/lane" && git pull -q --ff-only origin feat && mkdir -p scripts/cmux-next cmux-tui \
    && cat > scripts/cmux-next/cargo-locks.py <<'LOCKS' &&
import os, pathlib, sys
lock = pathlib.Path("cmux-tui/Cargo.lock")
want = "lock of " + pathlib.Path("cmux-tui/Cargo.toml").read_text()
if os.environ.get("FAKE_LOCKS_LEFT"):
    print("left: cmux-tui/Cargo.lock"); sys.exit(0)
if os.environ.get("FAKE_LOCKS_STRAY"):
    pathlib.Path("cmux-tui/stray.rs").write_text("x\n")
if lock.read_text() != want:
    lock.write_text(want); print("fixed: cmux-tui/Cargo.lock")
LOCKS
    echo 'rd-host = "0.2.10"' > cmux-tui/Cargo.toml && echo stale > cmux-tui/Cargo.lock \
    && git add -A && git commit -q -m "lane: manifests" && git push -q origin feat)
  (cd "$tmp/bot" && git fetch --no-recurse-submodules -q origin feat && git reset -q --hard FETCH_HEAD)
  base="$(git -C "$tmp/bot" rev-parse HEAD)"
  (cd "$tmp/bot" && printf 'lock of rd-host = "0.2.10"\n' > cmux-tui/Cargo.lock \
    && git commit -q -am "chore(next): base autofix")
}
setup_locks
lane_push cmux-tui/Cargo.toml 'rd-host = "0.2.11"'
run > "$tmp/out" 2>&1 || fail "a held Cargo lock refused the repair on a moved tip: $(cat "$tmp/out")"
[[ "$(remote_show cmux-tui/Cargo.lock)" == 'lock of rd-host = "0.2.11"' ]] \
  || fail "the lock landed is not the tip manifest's resolve: $(remote_show cmux-tui/Cargo.lock)"
grep -q 'Made the Cargo locks again' "$tmp/out" || fail "the run does not say it made the locks again"
# The tip's lock is already its manifest's resolve: nothing to land and the run passes.
setup_locks
lane_push cmux-tui/Cargo.toml 'rd-host = "0.2.12"'
(cd "$tmp/lane" && printf 'lock of rd-host = "0.2.12"\n' > cmux-tui/Cargo.lock && git commit -q -am "lane: lock" \
  && git push -q origin feat)
tip="$(remote_tip)"
run > "$tmp/out" 2>&1 || fail "an already-fresh tip lock failed the run: $(cat "$tmp/out")"
[[ "$(remote_tip)" == "$tip" ]] || fail "a no-op lock remake pushed a commit"
# A lock the fixer cannot make, or a fixer that writes anything but a lock, keeps the lock held as before.
for mode in FAKE_LOCKS_LEFT FAKE_LOCKS_STRAY; do
  setup_locks
  lane_push cmux-tui/Cargo.toml 'rd-host = "0.2.11"'
  if env "$mode=1" bash -c "cd '$tmp/bot' && bash '$script' '$tmp/remote.git' feat '$base'" > "$tmp/out" 2>&1; then
    fail "$mode: a lock the fixer could not make landed as passed"
  fi
  [[ "$(remote_show cmux-tui/Cargo.lock)" == stale ]] || fail "$mode: a held lock was overwritten"
  if git -C "$tmp/remote.git" cat-file -e feat:cmux-tui/stray.rs 2>/dev/null; then fail "$mode: a stray fixer write landed"; fi
done

# A re-pin marker the regenerated action exports retire lands with them. On a tip that moved the actions
# area the exports land as progress; the marker deletion (cmux-tui/..., the fmt area) used to wait when
# cmux-tui moved too, so the candidate had exports without the row and the marker still naming it, and
# swift_parity refused every repair (run 48414353889, 2026-12-09).
marker=cmux-tui/crates/cmux-action-catalog/tests/awaiting-repin/removal/old.action
setup
lane_commit "lane: exports and a re-pin marker" plans/cmux-next/action-surfaces.json "surface old" \
  plans/cmux-next/action-catalog.json "dump old" "$marker" ""
rm -rf "$tmp/bot"; git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"
base="$(git -C "$tmp/bot" rev-parse HEAD)"
(cd "$tmp/bot" && echo "surface new" > plans/cmux-next/action-surfaces.json && echo "dump new" > plans/cmux-next/action-catalog.json \
  && git rm -q "$marker" && git commit -q -am "chore(next): base autofix at ${base:0:12}")
lane_commit "lane edits an action and the daemon" Packages/macOS/CmuxNext/Sources/CmuxNextActions/A.swift "action v2" \
  cmux-tui/src/lib.rs "lib v2"
run > "$tmp/out" 2>&1 || fail "a re-pin marker deletion did not land with its exports: $(cat "$tmp/out")"
[[ "$(remote_show plans/cmux-next/action-surfaces.json)" == "surface new" ]] || fail "the action exports did not land as progress: $(cat "$tmp/out")"
if git -C "$tmp/remote.git" cat-file -e "feat:$marker" 2>/dev/null; then fail "the exports landed without the marker deletion they carry"; fi

# When a moved tip takes the action export, the catalog index in that same push must describe
# both the new export and the tip's app catalog. A follow-up push leaves app-platform red in between.
app_index=cmux-tui/crates/cmux-app-host/schema/merged/index.json
app_generator=cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts
app_ops=cmux-tui/spec/resource-operations-v2.json
action_surfaces=plans/cmux-next/action-surfaces.json
setup
lane_commit "lane: action and app catalogs" "$action_surfaces" old-actions "$app_index" 'old-actions old-ops' \
  "$app_ops" old-ops "$app_generator" fixture
rm -rf "$tmp/bot"; git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"
base="$(git -C "$tmp/bot" rev-parse HEAD)"
(cd "$tmp/bot" && echo new-actions > "$action_surfaces" && echo 'new-actions old-ops' > "$app_index" \
  && git commit -q -am "chore(next): base autofix at ${base:0:12}")
lane_commit "lane edits action and app inputs" Packages/macOS/CmuxNext/Sources/CmuxNextActions/A.swift action-v2 \
  "$app_ops" new-ops "$app_index" 'old-actions new-ops'
cat > "$tmp/parity-bin/bun" <<'BUN'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 2 && "$1" == cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts && "$2" == --write-merged-index ]]
[[ -z "${TOKEN:-}${GH_TOKEN:-}${GITHUB_TOKEN:-}${GIT_CONFIG_COUNT:-}" ]]
[[ "${STUB_APP_INDEX_FAIL:-0}" == 0 ]]
printf '%s %s\n' "$(cat plans/cmux-next/action-surfaces.json)" "$(cat cmux-tui/spec/resource-operations-v2.json)" \
  > cmux-tui/crates/cmux-app-host/schema/merged/index.json
BUN
chmod +x "$tmp/parity-bin/bun"
before="$(remote_tip)"
repair="$(git -C "$tmp/bot" rev-parse HEAD)"
if STUB_APP_INDEX_FAIL=1 run > "$tmp/out" 2>&1; then fail "an unverified action export was published"; fi
[[ "$(remote_tip)" == "$before" ]] || fail "a failed index regeneration moved the remote"
git -C "$tmp/bot" checkout --quiet --detach "$repair"
run > "$tmp/out" 2>&1 || fail "the moved tip did not take the index with its action export: $(cat "$tmp/out")"
[[ "$(remote_show "$action_surfaces")" == new-actions ]] || fail "the action export did not land"
[[ "$(remote_show "$app_index")" == 'new-actions new-ops' ]] || fail "the same push did not include the index of the final tree"
rm "$tmp/parity-bin/bun"

# The exports and their marker wait together when a newer commit wrote the exports itself.
setup
lane_commit "lane: exports and a re-pin marker" plans/cmux-next/action-surfaces.json "surface old" \
  plans/cmux-next/action-catalog.json "dump old" "$marker" ""
rm -rf "$tmp/bot"; git clone -q --depth=1 -b feat "file://$tmp/remote.git" "$tmp/bot"
base="$(git -C "$tmp/bot" rev-parse HEAD)"
(cd "$tmp/bot" && echo "surface new" > plans/cmux-next/action-surfaces.json && echo "dump new" > plans/cmux-next/action-catalog.json \
  && echo repaired > "$gen" && git rm -q "$marker" && git commit -q -am "chore(next): base autofix at ${base:0:12}")
lane_commit "lane regenerates the exports" plans/cmux-next/action-surfaces.json "surface lane" \
  plans/cmux-next/action-catalog.json "dump lane"
run > "$tmp/out" 2>&1 || true
[[ "$(remote_show plans/cmux-next/action-surfaces.json)" == "surface lane" ]] || fail "the repair overwrote the lane's own exports"
git -C "$tmp/remote.git" cat-file -e "feat:$marker" 2>/dev/null || fail "the marker was deleted although its exports were dropped for the lane's: $(cat "$tmp/out")"

echo "PASS: base autofix lands its repair on a moved feat-cmux-next; files whose inputs moved or that a newer commit wrote wait; the settings exports are regenerated on the newest tip, or land as progress"
