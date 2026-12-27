#!/usr/bin/env bash
# base-autofix.sh on a fixture repository: copies the regenerated files in,
# the action exports a Mac job regenerated among them (never a frozen path or a
# workflow file: GITHUB_TOKEN cannot push those),
# reports a missing cmux-tui tree input without writing it (its second list is
# a workflow's paths), and changes nothing when everything is current. No
# network, no git push.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
FIX="$ROOT_DIR/scripts/cmux-next/base-autofix.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-base-autofix.XXXXXX")"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "FAIL: $*" >&2; cat "$tmp/out" >&2 2>/dev/null || true; exit 1; }

# The bindings generator runs cargo indirectly. Once the other repairs spend the
# shared budget, even a cold generator must leave the checkout untouched.
ffi="$tmp/bindings"
mkdir -p "$ffi/scripts"
echo 'echo started > "$FFI_STARTED"' > "$ffi/scripts/ios-ffi-bindings.sh"
git -C "$ffi" init -q
FFI_STARTED="$tmp/ffi-started" CMUX_BASE_AUTOFIX_CARGO_DEADLINE=$(($(date +%s) - 1)) \
  bash "$FIX" --cargo-only --no-fmt --ios-ffi "$ffi" > "$tmp/out" 2>&1 || fail "the fixer must report an expired bindings build"
[[ ! -e "$tmp/ffi-started" ]] || fail "bindings started past the shared cargo deadline"
grep -q '^left: .*ios-ffi-bindings.sh.*ran past its 0s budget' "$tmp/out" || fail "the skipped bindings must name the deadline"
FFI_STARTED="$tmp/ffi-started" CMUX_BASE_AUTOFIX_CARGO_DEADLINE=$(($(date +%s) + 60)) \
  bash "$FIX" --cargo-only --no-fmt --ios-ffi "$ffi" > "$tmp/out" 2>&1 || fail "bindings failed within the budget"
[[ -s "$tmp/ffi-started" ]] || fail "bindings did not run with time left"

repo="$tmp/repo"; gen="$tmp/generated"
mkdir -p "$repo/cmux-tui/crates/x/src" "$repo/scripts/cmux-next" "$repo/.github/workflows" \
  "$repo/schemas/new" "$repo/Packages/macOS/CmuxNext" "$repo/plans/cmux-next" \
  "$gen/Packages/macOS/CmuxNext" "$gen/plans/cmux-next" "$gen/.github/workflows"
printf '[package]\nname = "x"\n' > "$repo/cmux-tui/crates/x/Cargo.toml"
printf 'pub const V: &str = include_str!("../../../../schemas/new/v.json");\n' > "$repo/cmux-tui/crates/x/src/lib.rs"
echo '{}' > "$repo/schemas/new/v.json"
printf 'tree cmux-tui\n' > "$repo/scripts/cmux-next/cmux-tui-tree-inputs.txt"
cat > "$repo/.github/workflows/cmux-tui-artifacts.yml" <<'YML'
on:
  pull_request_target:
    branches: [feat-cmux-next]
    paths:
      - "cmux-tui/**"
  workflow_dispatch:
YML
echo old > "$repo/Packages/macOS/CmuxNext/ci-target-graph.json"
echo old > "$repo/plans/cmux-next/actions.md"
echo old > "$repo/plans/cmux-next/action-surfaces.json"
echo old > "$repo/Packages/macOS/CmuxNext/Package.swift"
echo new > "$gen/Packages/macOS/CmuxNext/ci-target-graph.json"
echo new > "$gen/plans/cmux-next/actions.md"
echo new > "$gen/plans/cmux-next/action-surfaces.json"
echo new > "$gen/Packages/macOS/CmuxNext/Package.swift"
echo 'on: push' > "$gen/.github/workflows/cmux-tui-artifacts.yml"
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm fixture

bash "$FIX" --no-fmt --generated "$gen" "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed"
[[ "$(cat "$repo/Packages/macOS/CmuxNext/ci-target-graph.json")" == new ]] || fail "a regenerated file must be copied in"
for export in actions.md action-surfaces.json; do
  [[ "$(cat "$repo/plans/cmux-next/$export")" == new ]] || fail "the regenerated action export $export must be copied in"
done
[[ "$(cat "$repo/Packages/macOS/CmuxNext/Package.swift")" == old ]] || fail "a frozen path must never be written"
grep -q '^skipped (frozen): Packages/macOS/CmuxNext/Package.swift' "$tmp/out" || fail "a skipped frozen path must be reported"
grep -q '^skipped (frozen): .github/workflows/cmux-tui-artifacts.yml' "$tmp/out" || fail "a regenerated workflow file must be skipped and reported"
grep -q '^left: cmux-tui tree input blob schemas/new/v.json' "$tmp/out" || fail "a missing tree input must be reported"
grep -q 'schemas/new' "$repo/scripts/cmux-next/cmux-tui-tree-inputs.txt" "$repo/.github/workflows/cmux-tui-artifacts.yml" && fail "a missing tree input must not be written to either list"

git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm fixed
bash "$FIX" --no-fmt --generated "$gen" "$repo" > "$tmp/out" 2>&1 || fail "a second run must succeed"
[[ -z "$(git -C "$repo" status --porcelain)" ]] || fail "a current tree must stay unchanged"
# Dependency order: the docs shortcuts and app-host files are rewritten from
# action-surfaces.json, so while the action exports are unverified (their Mac
# job failed or did not run on this tree) neither is regenerated from a
# possibly stale export: a branch that merged its base but kept a stale export
# lost the base's newer shortcuts that way.
mkdir -p "$repo/web/scripts" "$repo/web/data" "$repo/cmux-tui/crates/cmux-app-host/tools"
printf 'require("fs").writeFileSync("web/data/cmux-shortcuts.generated.json", "from-stale-export\\n")\n' > "$repo/web/scripts/export-docs-shortcuts.ts"
printf 'require("fs").writeFileSync("cmux-tui/crates/cmux-app-host/generated/scopes.json", "from-stale-export\\n")\n' > "$repo/cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts"
mkdir -p "$repo/cmux-tui/crates/cmux-app-host/generated"
echo current > "$repo/web/data/cmux-shortcuts.generated.json"
echo current > "$repo/cmux-tui/crates/cmux-app-host/generated/scopes.json"
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm generators
bash "$FIX" --no-fmt --docs-shortcuts --app-host --unverified-exports "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed with unverified exports"
[[ "$(cat "$repo/web/data/cmux-shortcuts.generated.json")" == current ]] || fail "the docs shortcuts must wait for verified action exports"
[[ "$(cat "$repo/cmux-tui/crates/cmux-app-host/generated/scopes.json")" == current ]] || fail "the app-host files must wait for verified action exports"
grep -q '^left: web/data/cmux-shortcuts.generated.json' "$tmp/out" || fail "the waiting docs shortcuts must be reported"
# The base autofix rewrites the app-host files from the committed export
# anyway (app platform checks them against it): #32097 changed the operation
# catalog while the Mac exports were deferred, and app platform stayed red.
# The test runner has no bun: a stand-in runs the generator's one write.
mkdir -p "$tmp/fakebin"
printf '#!/bin/sh\necho from-stale-export > cmux-tui/crates/cmux-app-host/generated/scopes.json\n' > "$tmp/fakebin/bun"
chmod +x "$tmp/fakebin/bun"
PATH="$tmp/fakebin:$PATH" bash "$FIX" --no-fmt --docs-shortcuts --app-host --app-host-committed-exports --unverified-exports "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed with committed app-host exports"
[[ "$(cat "$repo/web/data/cmux-shortcuts.generated.json")" == current ]] || fail "the docs shortcuts must still wait for verified action exports"
[[ "$(cat "$repo/cmux-tui/crates/cmux-app-host/generated/scopes.json")" == from-stale-export ]] || fail "the base app-host files must not wait for the Mac exports"
grep -q '^fixed: regenerated cmux-tui/crates/cmux-app-host/generated/scopes.json' "$tmp/out" || fail "the regenerated app-host file must be reported"
! grep -q '^left: cmux-tui/crates/cmux-app-host/generated' "$tmp/out" || fail "the base app-host files must not be reported as waiting"
git -C "$repo" checkout -q -- .
# The copies the app bundles stay current with the regenerated files (sync-app-runtime.sh): f2a158b55281
# regenerated scopes.json alone and left app platform red on base, when the app still carried a copy of it.
# The app carries no scope table now, so a regenerated one leaves the bundled copies as they are.
bundled=Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform
cp "$ROOT_DIR/scripts/cmux-next/sync-app-runtime.sh" "$repo/scripts/cmux-next/"
(cd "$repo" && scripts/cmux-next/sync-app-runtime.sh >/dev/null)
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm bundled
PATH="$tmp/fakebin:$PATH" bash "$FIX" --no-fmt --app-host --app-host-committed-exports "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed syncing the bundled copies"
[[ "$(cat "$repo/cmux-tui/crates/cmux-app-host/generated/scopes.json")" == from-stale-export ]] || fail "the regenerated scopes.json must be written"
[[ ! -e "$repo/$bundled/scopes.json" ]] || fail "the app must carry no copy of the scope table"
! grep -q "^fixed: synced $bundled/" "$tmp/out" || fail "a regenerated scope table must leave the bundled copies unchanged"
(cd "$repo" && scripts/cmux-next/sync-app-runtime.sh --check >/dev/null 2>&1) || fail "the bundled copies must be current after the fixer"
git -C "$repo" checkout -q -- .
# The read-only webviews job's patch may carry the rebuilt Chief memory
# inspector page (a stale one fails every webviews bundle build), but no other
# path outside webviews/.
page=Native/OptChat/optchat-chief/inspector/index.html
mkdir -p "$repo/$(dirname "$page")" "$repo/Native/OptChat/other" "$repo/webviews/src"
echo stale > "$repo/$page"; echo keep > "$repo/Native/OptChat/other/x.txt"; echo 'a  =1' > "$repo/webviews/src/a.ts"
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm pages
echo rebuilt > "$repo/$page"; echo 'a = 1' > "$repo/webviews/src/a.ts"
git -C "$repo" diff --binary > "$tmp/fmt.patch"; git -C "$repo" checkout -q -- .
bash "$FIX" --no-fmt --webviews-fmt-patch "$tmp/fmt.patch" "$repo" > "$tmp/out" 2>&1 || fail "the fixer must apply the webviews patch"
[[ "$(cat "$repo/$page")" == rebuilt ]] || fail "the rebuilt inspector page must be applied"
[[ "$(cat "$repo/webviews/src/a.ts")" == 'a = 1' ]] || fail "the formatting in the same patch must be applied"
grep -q "^fixed: rebuilt $page" "$tmp/out" || fail "the rebuilt inspector page must be reported"
git -C "$repo" checkout -q -- .
echo changed > "$repo/Native/OptChat/other/x.txt"; echo rebuilt > "$repo/$page"
git -C "$repo" diff --binary > "$tmp/fmt.patch"; git -C "$repo" checkout -q -- .
bash "$FIX" --no-fmt --webviews-fmt-patch "$tmp/fmt.patch" "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed on a patch it refuses"
[[ "$(cat "$repo/Native/OptChat/other/x.txt")" == keep && "$(cat "$repo/$page")" == stale ]] || fail "a patch reaching another path outside webviews/ must apply nothing"
grep -q '^left: the webviews formatting patch reaches Native/OptChat/other/x.txt' "$tmp/out" || fail "the refused path must be reported"
# The namespace lint's safe rewrites land on base (a pull request only warns on
# them), except in a frozen file. A stand-in lint rewrites one file of each.
git -C "$repo" checkout -q -- .
settings=Packages/macOS/CmuxNext/Sources/CmuxNextSettings/S.swift
mkdir -p "$repo/Packages/a" "$repo/$(dirname "$settings")"
echo 'public enum A {}' > "$repo/Packages/a/A.swift"; echo 'public enum S {}' > "$repo/$settings"
cat > "$repo/scripts/lint-ios-package-conventions.sh" <<'SH'
[ "${1:-}" = --namespace-fix ] || exit 0
for f in Packages/a/A.swift Packages/macOS/CmuxNext/Sources/CmuxNextSettings/S.swift; do
  sed -i.bak 's/public enum \(.\) {}/public struct \1 { public init() {} }/' "$f" && rm -f "$f.bak"
done
exit 1
SH
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm namespaces
bash "$FIX" --no-fmt --ratchets "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed on namespace findings"
[[ "$(cat "$repo/Packages/a/A.swift")" == 'public struct A { public init() {} }' ]] || fail "a namespace finding must get the lint's safe rewrite"
[[ "$(cat "$repo/$settings")" == 'public enum S {}' ]] || fail "a frozen file must never get the namespace rewrite"
grep -q '^fixed: namespace rewrite in Packages/a/A.swift' "$tmp/out" || fail "the namespace rewrite must be reported"
grep -q "^skipped (frozen): $settings" "$tmp/out" || fail "a frozen namespace rewrite must be reported"
# A frozen file an earlier step already changed keeps that change and gets no rewrite.
git -C "$repo" checkout -q -- .
printf '// edited\npublic enum S {}\n' > "$repo/$settings"
bash "$FIX" --no-fmt --ratchets "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed beside an edited frozen file"
[[ "$(cat "$repo/$settings")" == $'// edited\npublic enum S {}' ]] || fail "an edited frozen file must keep its edit and get no rewrite"
grep -q "^skipped (frozen): $settings" "$tmp/out" || fail "a frozen namespace rewrite beside an edit must be reported"
# The display suite list is derived wherever it is read, never committed: a run writes no list, even
# after a suite gains a display trait (it went stale on every such pull request when it was committed).
git -C "$repo" checkout -q -- .
mkdir -p "$repo/scripts/ci" "$repo/Packages/macOS/CmuxNext/Tests/CmuxNextAppTests"
cp "$ROOT_DIR/scripts/ci/display_suites.py" "$repo/scripts/ci/"
printf '@Suite(.enabled(if: NSScreen.main != nil, "needs a display")) struct SplitAtOnceTests {}\n' \
  > "$repo/Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/SplitAtOnceTests.swift"
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm display-suite
bash "$FIX" --no-fmt "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed with a display suite"
[[ ! -e "$repo/scripts/ci/display-suites.txt" ]] || fail "the fixer must not write a display suite list"
[[ -z "$(git -C "$repo" status --porcelain)" ]] || fail "a display suite must change nothing"
# The settings reference follows the settings schema with no --docs-shortcuts: a settings-only change
# (971deafbe988) had its schema regenerated by the base autofix (53139ac8c0cc) while the reference
# stayed stale and web tests went red on feat-cmux-next. A stand-in bun writes the reference from the
# schema and records its arguments.
mkdir -p "$repo/web/scripts" "$repo/web/data/next-docs" "$repo/schemas/settings" "$tmp/refbin"
echo '// stand-in' > "$repo/web/scripts/export-next-docs.ts"
echo '{"settings":"old"}' > "$repo/schemas/settings/settings-schema.json"
echo '{"settings":"old"}' > "$repo/web/data/next-docs/settings-reference.generated.json"
cat > "$tmp/refbin/bun" <<SH
#!/bin/sh
echo "\$*" >> "$tmp/bun-args"
[ "\$2" = --settings ] && cp schemas/settings/settings-schema.json web/data/next-docs/settings-reference.generated.json
exit 0
SH
chmod +x "$tmp/refbin/bun"
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm settings-reference
PATH="$tmp/refbin:$PATH" bash "$FIX" --no-fmt "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed on a current settings reference"
[[ -z "$(git -C "$repo" status --porcelain)" ]] || fail "a current settings reference must stay unchanged"
echo '{"settings":"new"}' > "$repo/schemas/settings/settings-schema.json"
git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm settings-schema
PATH="$tmp/refbin:$PATH" bash "$FIX" --no-fmt --unverified-settings-exports "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed with unverified settings exports"
[[ "$(cat "$repo/web/data/next-docs/settings-reference.generated.json")" == '{"settings":"old"}' ]] || fail "the settings reference must wait for verified settings exports"
grep -q '^left: web/data/next-docs/settings-reference.generated.json' "$tmp/out" || fail "the waiting settings reference must be reported"
PATH="$tmp/refbin:$PATH" bash "$FIX" --no-fmt "$repo" > "$tmp/out" 2>&1 || fail "the fixer must succeed on a stale settings reference"
[[ "$(cat "$repo/web/data/next-docs/settings-reference.generated.json")" == '{"settings":"new"}' ]] || fail "a stale settings reference must be regenerated without --docs-shortcuts"
grep -q '^fixed: regenerated web/data/next-docs/settings-reference.generated.json' "$tmp/out" || fail "a regenerated settings reference must be reported"
grep -qx 'web/scripts/export-next-docs.ts --settings' "$tmp/bun-args" || fail "the settings reference must be made with export-next-docs.ts --settings only"
# Re-pin markers the regenerated exports settled are deleted with them (step 1a): an actions/ marker
# whose id both exports now carry, a removal/ marker whose id neither has. The rest stay.
pin="$tmp/pin"; pgen="$tmp/pin-generated"; mk=cmux-tui/crates/cmux-action-catalog/tests/awaiting-repin
mkdir -p "$pin/plans/cmux-next" "$pin/$mk/actions" "$pin/$mk/removal" "$pgen/plans/cmux-next"
for f in actions/landed actions/waiting actions/half removal/gone removal/kept; do echo '# note' > "$pin/$mk/$f"; done
# fields/ markers: a pointer the regenerated export changed from the committed one is settled (taken out; the
# file goes with its last), a /surfacePlan/ one too; one it left alone stays. The other kinds swift_parity reads are
# settled the same way: base autofix 2c6e09ec8b7 (12-10) left 404 /surfacePlan/ lines and bindings/scoped_defaults
# behind and swift_parity stayed red until #81737.
mkdir -p "$pin/$mk/fields" "$pin/$mk/bindings" "$pin/$mk/members" "$pin/$mk/family/f" "$pin/$mk/shortcut" "$pin/$mk/shortcut-removal"
printf '# the dump has the old flag until the re-pin\n/focuses\n' > "$pin/$mk/fields/kept"
printf '# note\n/focuses\n/title\n' > "$pin/$mk/fields/landed"
printf '/surfacePlan/palette\n' > "$pin/$mk/fields/plan"
printf '/surfacePlan/contextMenus\n' > "$pin/$mk/fields/menus"
printf '/\n' > "$pin/$mk/bindings/scoped"; printf '/0/when\n' > "$pin/$mk/bindings/waiting"
for f in members/arrived members/later family/f/arrived family/f/later shortcut/landed shortcut/later \
  shortcut-removal/landed shortcut-removal/later; do echo '# note' > "$pin/$mk/$f"; done
echo '{"actions":[{"id":"kept"}]}' > "$pin/plans/cmux-next/action-surfaces.json"
echo '{"actions":[{"id":"kept","focuses":false},{"id":"landed","focuses":false,"title":"A","defaultShortcut":null},{"id":"plan","surfacePlan":{"palette":"x"}},{"id":"menus","surfacePlan":{"contextMenus":["a"]}},{"id":"later","defaultShortcut":"k"}],"key_binding_defaults":{"scoped":[1],"waiting":[{"when":"a"}]},"palette":{"families":[{"id":"f","members":[]}]}}' > "$pin/plans/cmux-next/action-catalog.json"
echo '{"actions":[{"id":"landed"},{"id":"half"},{"id":"kept"}]}' > "$pgen/plans/cmux-next/action-surfaces.json"
echo '{"actions":[{"id":"landed","focuses":true,"title":"A","defaultShortcut":"j"},{"id":"kept","focuses":true},{"id":"plan","surfacePlan":{"palette":"y"}},{"id":"menus","surfacePlan":{"contextMenus":["a","b"]}},{"id":"later","defaultShortcut":"k"}],"key_binding_defaults":{"scoped":[1,2],"waiting":[{"when":"a"}]},"arrived":{},"palette":{"families":[{"id":"f","members":["arrived"]}]}}' > "$pgen/plans/cmux-next/action-catalog.json"
git -C "$pin" init -q && git -C "$pin" add -A && git -C "$pin" -c user.name=t -c user.email=t@t commit -qm fixture
bash "$FIX" --no-fmt --generated "$pgen" "$pin" > "$tmp/out" 2>&1 || fail "the fixer must succeed on settled re-pin markers"
[[ ! -e "$pin/$mk/actions/landed" ]] || fail "an actions marker both regenerated exports carry must be deleted"
[[ ! -e "$pin/$mk/removal/gone" ]] || fail "a removal marker neither regenerated export has must be deleted"
for f in actions/waiting actions/half removal/kept; do [[ -e "$pin/$mk/$f" ]] || fail "the unsettled marker $f must stay"; done
grep -q "^fixed: deleted $mk/actions/landed" "$tmp/out" || fail "a deleted marker must be reported"
[[ ! -e "$pin/$mk/fields/kept" ]] || fail "a fields marker whose every pointer the regenerated export changed must be deleted"
grep -q "^fixed: deleted $mk/fields/kept" "$tmp/out" || fail "a deleted fields marker must be reported"
[[ "$(grep -v '^#' "$pin/$mk/fields/landed")" == /title ]] || fail "only the settled pointer must leave a fields marker: $(cat "$pin/$mk/fields/landed")"
grep -q '^# note' "$pin/$mk/fields/landed" || fail "a fields marker keeps its note"
grep -q "^fixed: took /focuses out of $mk/fields/landed" "$tmp/out" || fail "a settled pointer must be reported"
[[ ! -e "$pin/$mk/fields/plan" ]] || fail "a /surfacePlan/ pointer the regenerated export changed must be settled"
[[ ! -e "$pin/$mk/fields/menus" ]] || fail "a /surfacePlan/contextMenus pointer the regenerated export changed must be settled"
[[ ! -e "$pin/$mk/bindings/scoped" ]] || fail "a bindings marker whose list the regenerated export changed must be deleted"
[[ -e "$pin/$mk/bindings/waiting" ]] || fail "a bindings marker the regenerated export left alone must stay"
[[ ! -e "$pin/$mk/members/arrived" && -e "$pin/$mk/members/later" ]] || fail "only a member the regenerated dump has must be deleted"
[[ ! -e "$pin/$mk/family/f/arrived" && -e "$pin/$mk/family/f/later" ]] || fail "only a family member the regenerated dump lists must be deleted"
[[ ! -e "$pin/$mk/shortcut/landed" && -e "$pin/$mk/shortcut/later" ]] || fail "only a shortcut marker whose row gained its shortcut must be deleted"
[[ -e "$pin/$mk/shortcut-removal/later" ]] || fail "a shortcut-removal marker whose row still has its shortcut must stay"
# --acpmux-ir blesses the acpmux protocol IR and ABI surface with acpmux's own protocol tests (#56240 and #57905
# each registered a method on 11-26 and left both stale on feat-cmux-next). A stand-in cargo plays the test: it
# writes both files, and fails like protocol_abi_breaks_have_rules when ABI_BREAK says a break has no rule; then
# both files are put back and the break is left to a person.
ir="$tmp/ir"; spec=cmux-tui/crates/acpmux/spec
mkdir -p "$ir/$spec" "$tmp/cargobin"
printf '[package]\nname = "acpmux"\n' > "$ir/cmux-tui/crates/acpmux/Cargo.toml"
echo old > "$ir/$spec/acpmux-protocol.json"; echo old > "$ir/$spec/acpmux-abi.surface.json"
cat > "$tmp/cargobin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$PWD $ACPMUX_PROTOCOL_BLESS $*" > "$CARGO_ARGS"
if [ -n "$BUILD_KILLED" ]; then
  echo "error: could not compile \`acpmux\` (lib test)"
  echo "Caused by: process didn't exit successfully: rustc (signal: 9, SIGKILL: kill)"
  exit 101
fi
if [ -n "$BUILD_ERROR" ]; then
  echo "error[E0425]: cannot find function \`unix_socket_path_fits\` in this scope"
  echo "  --> crates/acpmux/src/lib.rs:1:1"
  echo
  echo "error: could not compile \`acpmux\` (lib test) due to 1 previous error"
  exit 101
fi
echo new > crates/acpmux/spec/acpmux-protocol.json
if [ -n "$SLOW_TERM_SAYS_COMPILE" ]; then
  stopped() {
    echo "error: could not compile \`acpmux\` (lib test)"
    echo "Caused by: process did not exit successfully: rustc (signal: 15, SIGTERM: termination signal)"
    exit 101
  }
  trap stopped TERM
  sleep 60 & wait $!
fi
[ -z "$SLOW" ] || exec sleep 60
if [ -n "$ABI_BREAK" ]; then
  echo "thread 'protocol::tests::protocol_abi_breaks_have_rules' panicked at crates/acpmux/src/protocol/tests.rs:266:5:"
  exit 101
fi
echo new > crates/acpmux/spec/acpmux-abi.surface.json
SH
chmod +x "$tmp/cargobin/cargo"
git -C "$ir" init -q && git -C "$ir" add -A && git -C "$ir" -c user.name=t -c user.email=t@t commit -qm fixture
CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed without --acpmux-ir"
[[ ! -e "$tmp/cargo-args" ]] || fail "the IR must be blessed only with --acpmux-ir"
ABI_BREAK=1 CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the bless fails"
[[ -z "$(git -C "$ir" status --porcelain)" ]] || fail "an uncovered ABI break must leave both files as they were"
grep -q '^left: acpmux protocol tests fail with ACPMUX_PROTOCOL_BLESS=1 .*panicked at' "$tmp/out" || fail "an uncovered ABI break must be reported"
# A lib test that never built is not an ABI break (run 46301641807: a killed rustc on a runner that lost GitHub
# read as one): the report names the build, and rustc's errors reach the log.
BUILD_KILLED=1 CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the lib test build is killed"
[[ -z "$(git -C "$ir" status --porcelain)" ]] || fail "a killed build must leave both files as they were"
grep -q '^left: acpmux lib test build stopped with no compile error.*SIGKILL' "$tmp/out" || fail "a killed build must be reported as one: $(cat "$tmp/out")"
! grep -q 'ABI break' "$tmp/out" || fail "a killed build must not be reported as an ABI break"
BUILD_ERROR=1 CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the lib test does not build"
grep -q '^left: acpmux lib test does not build.*E0425' "$tmp/out" || fail "a compile error must be reported as one: $(cat "$tmp/out")"
grep -q -- '--> crates/acpmux/src/lib.rs:1:1' "$tmp/out" || fail "the compile error's text must reach the log"
! grep -q 'ABI break' "$tmp/out" || fail "a compile error must not be reported as an ABI break"
# A cold bless past CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S is stopped and left like a failed one (run 46301641807: 32
# minutes compiling acpmux's tests on a JIT runner).
start=$(date +%s)
SLOW=1 CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S=2 CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the bless runs past its budget"
(( $(date +%s) - start < 20 )) || fail "a bless past its budget must be stopped"
[[ -z "$(git -C "$ir" status --porcelain)" ]] || fail "a bless past its budget must leave both files as they were"
grep -q '^left: acpmux protocol tests fail with ACPMUX_PROTOCOL_BLESS=1 .*ran past its 2s budget' "$tmp/out" || fail "a bless past its budget must be reported: $(cat "$tmp/out")"
# A budget kill whose cargo also says "could not compile" (rustc stopped by the timeout's TERM) is the budget,
# not a killed runner.
start=$(date +%s)
SLOW=1 SLOW_TERM_SAYS_COMPILE=1 CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S=2 CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed when a budget kill stops rustc"
(( $(date +%s) - start < 20 )) || fail "a bless past its budget must be stopped"
grep -q '^left: acpmux protocol tests fail with ACPMUX_PROTOCOL_BLESS=1 .*ran past its 2s budget' "$tmp/out" || fail "a budget kill that stops rustc must be reported as the budget: $(cat "$tmp/out")"
! grep -q 'stopped with no compile error' "$tmp/out" || fail "a budget kill must not read as a killed runner"
# CMUX_BASE_AUTOFIX_CARGO_DEADLINE caps every step's budget at the time left, so the cargo-repairs job's six 900 s steps
# end before its timeout and it records what it built (run 49002351778 was cancelled mid-build and kept nothing).
start=$(date +%s)
SLOW=1 CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S=900 CMUX_BASE_AUTOFIX_CARGO_DEADLINE=$((start + 3)) CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the bless runs past the deadline"
(( $(date +%s) - start < 20 )) || fail "a bless past the job's cargo deadline must be stopped"
[[ -z "$(git -C "$ir" status --porcelain)" ]] || fail "a bless past the deadline must leave both files as they were"
grep -q '^left: acpmux protocol tests fail with ACPMUX_PROTOCOL_BLESS=1 .*ran past its [1-3]s budget' "$tmp/out" || fail "a bless past the deadline must be reported as its budget: $(cat "$tmp/out")"
# A deadline already passed: the step does not start cargo at all.
rm -f "$tmp/cargo-args"
CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S=900 CMUX_BASE_AUTOFIX_CARGO_DEADLINE=$(($(date +%s) - 1)) CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed past the deadline"
[[ ! -e "$tmp/cargo-args" ]] || fail "a step past the job's cargo deadline must not start cargo"
grep -q '^left: acpmux protocol tests fail with ACPMUX_PROTOCOL_BLESS=1 .*ran past its 0s budget' "$tmp/out" || fail "a step past the deadline must be left: $(cat "$tmp/out")"
[[ -z "$(git -C "$ir" status --porcelain)" ]] || fail "a step past the deadline must leave both files as they were"
CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/cargobin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "the fixer must succeed blessing the IR"
grep -qx "$ir/cmux-tui 1 test --locked -p acpmux --lib -- protocol::" "$tmp/cargo-args" || fail "the bless must be acpmux's protocol tests in cmux-tui: $(cat "$tmp/cargo-args")"
for f in acpmux-protocol.json acpmux-abi.surface.json; do
  [[ "$(cat "$ir/$spec/$f")" == new ]] || fail "$f must be blessed"
  grep -q "^fixed: blessed $spec/$f" "$tmp/out" || fail "a blessed $f must be reported"
done
# --acpmux-ir also regenerates the wire manifests (cmux-tui/spec/wire) with each protocol's manifest test and
# CMUX_UPDATE_WIRE_MANIFEST=1: five merges between 12-04 and 12-06 changed the wire and none regenerated them, and the
# post-merge batch's manifest tests stayed red. A stand-in cargo plays the tests: it writes the manifest of the
# package it is asked for, and fails for the package WIRE_FAIL names; that file is put back and left.
wr="$tmp/wire"; wire=cmux-tui/spec/wire
mkdir -p "$wr/$wire" "$tmp/wirebin"
for pkg in acpmux cmux-remote-protocol cmux-transport; do
  mkdir -p "$wr/cmux-tui/crates/$pkg"; printf '[package]\nname = "%s"\n' "$pkg" > "$wr/cmux-tui/crates/$pkg/Cargo.toml"
done
for f in acpmux.json cmux-remote.json relay-frame.json mobile-link.json; do echo old > "$wr/$wire/$f"; done
cat > "$tmp/wirebin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$PWD $CMUX_UPDATE_WIRE_MANIFEST $*" >> "$CARGO_ARGS"
case "$*" in *"-p acpmux --lib"*) exit 0 ;; esac
case "$*" in
  *"-p acpmux "*) pkg=acpmux; out=acpmux.json ;;
  *"-p cmux-remote-protocol "*) pkg=cmux-remote-protocol; out=cmux-remote.json ;;
  *"-p cmux-transport "*) pkg=cmux-transport; out=relay-frame.json ;;
  *) exit 2 ;;
esac
[ -n "$CMUX_UPDATE_WIRE_MANIFEST" ] || exit 3
echo new > "spec/wire/$out"
if [ "$WIRE_FAIL" = "$pkg" ]; then
  echo "thread 'manifest_is_current' panicked at crates/$pkg/tests/wire_lockstep.rs:1:1:"
  exit 101
fi
SH
chmod +x "$tmp/wirebin/cargo"
git -C "$wr" init -q && git -C "$wr" add -A && git -C "$wr" -c user.name=t -c user.email=t@t commit -qm fixture
rm -f "$tmp/wire-args"
CARGO_ARGS="$tmp/wire-args" PATH="$tmp/wirebin:$PATH" bash "$FIX" --no-fmt "$wr" > "$tmp/out" 2>&1 || fail "the fixer must succeed without --acpmux-ir"
[[ ! -e "$tmp/wire-args" ]] || fail "the wire manifests must be regenerated only with --acpmux-ir"
WIRE_FAIL=cmux-remote-protocol CARGO_ARGS="$tmp/wire-args" PATH="$tmp/wirebin:$PATH" bash "$FIX" --no-fmt --acpmux-ir "$wr" > "$tmp/out" 2>&1 || fail "the fixer must succeed when a manifest test fails"
grep -qx "$wr/cmux-tui 1 test --locked -p acpmux --test wire_lockstep -- --exact manifest_is_current" "$tmp/wire-args" || fail "acpmux.json must come from acpmux's manifest test: $(cat "$tmp/wire-args")"
grep -qx "$wr/cmux-tui 1 test --locked -p cmux-remote-protocol --lib -- --exact wire_lockstep::wire_lockstep_manifest_is_current" "$tmp/wire-args" || fail "cmux-remote.json must come from cmux-remote-protocol's manifest test: $(cat "$tmp/wire-args")"
grep -qx "$wr/cmux-tui 1 test --locked -p cmux-transport --test wire_lockstep -- --exact wire_lockstep_manifest_is_current" "$tmp/wire-args" || fail "relay-frame.json must come from cmux-transport's manifest test: $(cat "$tmp/wire-args")"
for f in acpmux.json relay-frame.json; do
  [[ "$(cat "$wr/$wire/$f")" == new ]] || fail "$f must be regenerated"
  grep -q "^fixed: regenerated $wire/$f" "$tmp/out" || fail "a regenerated $f must be reported"
done
[[ "$(cat "$wr/$wire/cmux-remote.json")" == old ]] || fail "a manifest whose test failed must be put back"
grep -q "^left: $wire/cmux-remote.json not regenerated .*panicked at" "$tmp/out" || fail "a failed manifest test must be reported: $(cat "$tmp/out")"
[[ "$(cat "$wr/$wire/mobile-link.json")" == old ]] || fail "a manifest no test here writes must be left alone"
# --phone-api regenerates the phone's API contract with cmux-mobile-host's phone_api_contract test (#54186 changed
# the acpmux protocol at the skipped tier and left phone-api.json stale on feat-cmux-next). A stand-in cargo plays
# the test: it writes both files, and fails like the compat check when PHONE_BREAK says a break has no rule; then
# both files are put back and the break is left to a person.
pa="$tmp/pa"; pdir=cmux-next-ios/rust/crates/cmux-mobile-api
mkdir -p "$pa/$pdir" "$pa/cmux-next-ios/rust/crates/cmux-mobile-host" "$tmp/pabin"
printf '[package]\nname = "cmux-mobile-host"\n' > "$pa/cmux-next-ios/rust/crates/cmux-mobile-host/Cargo.toml"
echo old > "$pa/$pdir/phone-api.json"; echo old > "$pa/$pdir/phone-api.surface.json"
cat > "$tmp/pabin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$PWD $CMUX_UPDATE_PHONE_API $*" > "$CARGO_ARGS"
echo new > crates/cmux-mobile-api/phone-api.json
if [ -n "$PHONE_BREAK" ]; then
  echo "thread 'committed_contract_is_generated_and_compatible' panicked at crates/cmux-mobile-host/tests/phone_api_contract.rs:84:5:"
  exit 101
fi
echo new > crates/cmux-mobile-api/phone-api.surface.json
SH
chmod +x "$tmp/pabin/cargo"
git -C "$pa" init -q && git -C "$pa" add -A && git -C "$pa" -c user.name=t -c user.email=t@t commit -qm fixture
rm -f "$tmp/pa-args"
# A host with no phone_api_contract test (#73277 put cmux-mobile-host back to 11-22, before the test) has nothing to
# regenerate with: cargo must not be asked for a test target that is not there ("no test target named
# phone_api_contract", run 48434772571), and the files are left with a note.
CARGO_ARGS="$tmp/pa-args" PATH="$tmp/pabin:$PATH" bash "$FIX" --no-fmt --phone-api "$pa" > "$tmp/out" 2>&1 || fail "the fixer must succeed on a host without the contract test"
[[ ! -e "$tmp/pa-args" ]] || fail "a host without phone_api_contract.rs must not run cargo for it: $(cat "$tmp/pa-args")"
grep -q "^left: $pdir/phone-api.json not regenerated (cmux-mobile-host has no phone_api_contract test)" "$tmp/out" || fail "a host without the contract test must be reported: $(cat "$tmp/out")"
mkdir -p "$pa/cmux-next-ios/rust/crates/cmux-mobile-host/tests"; : > "$pa/cmux-next-ios/rust/crates/cmux-mobile-host/tests/phone_api_contract.rs"
git -C "$pa" add -A && git -C "$pa" -c user.name=t -c user.email=t@t commit -qm "contract test"
CARGO_ARGS="$tmp/pa-args" PATH="$tmp/pabin:$PATH" bash "$FIX" --no-fmt "$pa" > "$tmp/out" 2>&1 || fail "the fixer must succeed without --phone-api"
[[ ! -e "$tmp/pa-args" ]] || fail "the phone API must be regenerated only with --phone-api"
PHONE_BREAK=1 CARGO_ARGS="$tmp/pa-args" PATH="$tmp/pabin:$PATH" bash "$FIX" --no-fmt --phone-api "$pa" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the contract test fails"
[[ -z "$(git -C "$pa" status --porcelain)" ]] || fail "an uncovered phone API break must leave both files as they were"
grep -q '^left: phone_api_contract fails with CMUX_UPDATE_PHONE_API=1 .*panicked at' "$tmp/out" || fail "an uncovered phone API break must be reported"
CARGO_ARGS="$tmp/pa-args" PATH="$tmp/pabin:$PATH" bash "$FIX" --no-fmt --phone-api "$pa" > "$tmp/out" 2>&1 || fail "the fixer must succeed regenerating the phone API"
grep -qx "$pa/cmux-next-ios/rust 1 test --locked -p cmux-mobile-host --test phone_api_contract" "$tmp/pa-args" || fail "the regeneration must be cmux-mobile-host's contract test in cmux-next-ios/rust: $(cat "$tmp/pa-args")"
for f in phone-api.json phone-api.surface.json; do
  [[ "$(cat "$pa/$pdir/$f")" == new ]] || fail "$f must be regenerated"
  grep -q "^fixed: regenerated $pdir/$f" "$tmp/out" || fail "a regenerated $f must be reported"
done
# The phoneapi area follows the contract's inputs, including the acpmux spec 5b regenerates in the same run.
for path in cmux-tui/crates/acpmux/spec/acpmux-protocol.json cmux-tui/spec/sdk-schema.json cmux-next-ios/rust/crates/cmux-mobile-host/src/api.rs cmux-next-ios/rust/Cargo.lock; do
  grep -qx 'phoneapi=true' < <(printf '%s\n' "$(bash "$ROOT_DIR/scripts/cmux-next/autofix-areas.sh" < <(printf '%s\n' "$path"))") || fail "$path must turn the phoneapi repair on"
done
grep -qx 'phoneapi=false' < <(printf '%s\n' "$(bash "$ROOT_DIR/scripts/cmux-next/autofix-areas.sh" < <(printf '%s\n' "cmux-next-ios/rust/crates/cmux-mobile-tailnet/src/lib.rs"))") || fail "an unrelated iOS crate must not turn the phoneapi repair on"
# Both bots pass the phoneapi area on as --phone-api: the pull request's own autofix makes the change carry its
# contract (#59376 went red at 65a872b1 and b6f7f3ed on another merge's drift), the base autofix is the backstop.
for wf in cmux-next-pr-autofix.yml cmux-next-base-autofix.yml; do
  grep -qF 'PHONEAPI: ${{ steps.areas.outputs.phoneapi }}' "$ROOT_DIR/.github/workflows/$wf" || fail "$wf must pass the phoneapi area on"
done
grep -qF 'args+=(--phone-api)' "$ROOT_DIR/.github/workflows/cmux-next-pr-autofix.yml" || fail "the PR autofix must run --phone-api"
grep -qF 'args+=(--phone-api)' "$ROOT_DIR/scripts/cmux-next/base-autofix-repair.sh" || fail "the base repair must run --phone-api"
# A regenerated settings schema grows schemas/settings/published-keys.txt with cmux-config's writer (step 5c):
# run 45924857630's schema gate refused a repair for 11 new keys the record lacked. A stand-in cargo plays the
# writer: it appends NEW_KEY, and fails when KEYS_FAIL says so; then the record is put back and left to a person.
pk="$tmp/pk"; mkdir -p "$pk/cmux-tui/crates/cmux-config/tests" "$pk/schemas/settings" "$tmp/pkbin"
echo '// stand-in' > "$pk/cmux-tui/crates/cmux-config/tests/published_keys.rs"
echo '{"rows":["a"]}' > "$pk/schemas/settings/settings-schema.json"
printf '# record\na\n' > "$pk/schemas/settings/published-keys.txt"
cat > "$tmp/pkbin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$PWD $CMUX_PUBLISHED_KEYS_WRITE $*" > "$CARGO_ARGS"
[ -n "$KEYS_FAIL" ] && { echo "error: could not compile"; exit 101; }
echo b >> ../schemas/settings/published-keys.txt
SH
chmod +x "$tmp/pkbin/cargo"
git -C "$pk" init -q && git -C "$pk" add -A && git -C "$pk" -c user.name=t -c user.email=t@t commit -qm fixture
rm -f "$tmp/cargo-args"
CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/pkbin:$PATH" bash "$FIX" --no-fmt "$pk" > "$tmp/out" 2>&1 || fail "the fixer must succeed on an unchanged schema"
[[ ! -e "$tmp/cargo-args" ]] || fail "the record must be written only after the schema changed"
echo '{"rows":["a","b"]}' > "$pk/schemas/settings/settings-schema.json"
CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/pkbin:$PATH" bash "$FIX" --no-fmt --unverified-settings-exports "$pk" > "$tmp/out" 2>&1 || fail "the fixer must succeed with unverified settings exports"
[[ ! -e "$tmp/cargo-args" ]] || fail "the record must wait for verified settings exports"
grep -q '^left: schemas/settings/published-keys.txt (waits' "$tmp/out" || fail "the waiting record must be reported"
KEYS_FAIL=1 CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/pkbin:$PATH" bash "$FIX" --no-fmt "$pk" > "$tmp/out" 2>&1 || fail "the fixer must succeed when the writer fails"
git -C "$pk" diff --quiet -- schemas/settings/published-keys.txt || fail "a failed writer must leave the record as it was"
grep -q '^left: schemas/settings/published-keys.txt not written .*could not compile' "$tmp/out" || fail "a failed writer must be reported"
CARGO_ARGS="$tmp/cargo-args" PATH="$tmp/pkbin:$PATH" bash "$FIX" --no-fmt "$pk" > "$tmp/out" 2>&1 || fail "the fixer must succeed growing the record"
grep -qx "$pk/cmux-tui 1 test --locked -p cmux-config --test published_keys" "$tmp/cargo-args" || fail "the record must be cmux-config's writer in cmux-tui: $(cat "$tmp/cargo-args")"
[[ "$(grep -v '^#' "$pk/schemas/settings/published-keys.txt" | paste -sd ' ' -)" == "a b" ]] || fail "the record must gain the new key"
grep -q '^fixed: recorded the regenerated settings schema.s new keys in schemas/settings/published-keys.txt' "$tmp/out" || fail "a grown record must be reported"
# --sdk also refreshes the daemon surface, independently of whether bindings need a write.
abi="$tmp/daemon-abi"; surface=cmux-tui/spec/api-compat.surface.json
mkdir -p "$abi/cmux-tui/crates/cmux-api-compat" "$abi/cmux-tui/spec" "$tmp/abibin"
echo '[package]' > "$abi/cmux-tui/crates/cmux-api-compat/Cargo.toml"
echo old > "$abi/$surface"
cat > "$tmp/abibin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$PWD $*" >> "$CARGO_ARGS"
if [ -n "$ABI_REQUIRE_LOCK" ] && [ ! -f Cargo.lock ]; then
  echo 'error: lock repair must precede the locked ABI checker' >&2
  exit 1
fi
# Even a failed generator that wrote first must preserve the incoming surface.
echo new > spec/api-compat.surface.json
if [ -n "$ABI_BREAK" ]; then
  echo 'api-compat-check: breaking protocol change without a compat rule' >&2
  exit 1
fi
SH
chmod +x "$tmp/abibin/cargo"
git -C "$abi" init -q && git -C "$abi" add -A && git -C "$abi" -c user.name=t -c user.email=t@t commit -qm fixture
abi_run() { CARGO_ARGS="$tmp/abi-args" PATH="$tmp/abibin:$PATH" bash "$FIX" --no-fmt "$@" "$abi" > "$tmp/out" 2>&1; }
abi_run || fail "repair without --sdk failed"
[[ ! -e "$tmp/abi-args" ]] || fail "daemon refresh ran without --sdk"
echo incoming-edit > "$abi/$surface"
ABI_BREAK=1 abi_run --sdk || fail "an uncovered daemon ABI break must be reported, not abort other repairs"
[[ "$(cat "$abi/$surface")" == incoming-edit ]] || fail "a failed refresh lost the incoming surface"
grep -q '^left: cmux-tui/spec/api-compat.surface.json not refreshed .*api-compat-check: breaking' "$tmp/out" || fail "daemon refusal diagnostic missing"
abi_run --sdk || fail "daemon refresh failed"
grep -qx "$abi/cmux-tui run --locked -p cmux-api-compat --bin api-compat-check -- --write" "$tmp/abi-args" || fail "daemon refresh must use the locked checker in cmux-tui"
[[ "$(cat "$abi/$surface")" == new ]] || fail "daemon surface was not refreshed"
grep -q "^fixed: refreshed $surface" "$tmp/out" || fail "daemon refresh was not reported"
abi_run --sdk || fail "current daemon surface failed"
if grep -q '^fixed: refreshed' "$tmp/out"; then fail "an unchanged surface must not report a repair"; fi
# Copy the script beside a fixture freeze list, without modifying the repository's policy.
mkdir -p "$tmp/frozen-fixer"
cp "$FIX" "$tmp/frozen-fixer/base-autofix.sh"
printf '%s\n' "$surface" > "$tmp/frozen-fixer/base-autofix-frozen.txt"
calls="$(wc -l < "$tmp/abi-args")"
echo frozen-edit > "$abi/$surface"
CARGO_ARGS="$tmp/abi-args" PATH="$tmp/abibin:$PATH" bash "$tmp/frozen-fixer/base-autofix.sh" --no-fmt --sdk "$abi" > "$tmp/out" 2>&1 || fail "frozen daemon refresh failed"
[[ "$(cat "$abi/$surface")" == frozen-edit ]] || fail "a frozen surface was changed"
[[ "$(wc -l < "$tmp/abi-args")" == "$calls" ]] || fail "a frozen surface ran the checker"
grep -q "^skipped (frozen): $surface" "$tmp/out" || fail "frozen daemon surface was not reported"
# A missing baseline is evidence we cannot recreate; never invoke a writer without it.
mv "$abi/$surface" "$tmp/saved-daemon-surface"
abi_run --sdk || fail "a missing baseline must not abort other repairs"
[[ ! -e "$abi/$surface" ]] || fail "a missing baseline was invented"
[[ "$(wc -l < "$tmp/abi-args")" == "$calls" ]] || fail "a missing baseline ran the checker"
grep -q "^left: $surface missing" "$tmp/out" || fail "missing baseline was not reported"
mv "$tmp/saved-daemon-surface" "$abi/$surface"
# Combined lock + SDK repair must repair locks before invoking the locked checker.
mkdir -p "$tmp/lock-fixer"
cp "$FIX" "$tmp/lock-fixer/base-autofix.sh"
cat > "$tmp/lock-fixer/cargo-locks.py" <<'PY'
import pathlib
import sys
repo = pathlib.Path(sys.argv[sys.argv.index("--repo") + 1])
(repo / "cmux-tui/Cargo.lock").write_text("repaired lock\n")
print("fixed: repaired test lock")
PY
ABI_REQUIRE_LOCK=1 CARGO_ARGS="$tmp/abi-args" PATH="$tmp/abibin:$PATH" \
  bash "$tmp/lock-fixer/base-autofix.sh" --no-fmt --sdk --locks "$abi" > "$tmp/out" 2>&1 \
  || fail "combined lock and daemon repair failed"
[[ "$(cat "$abi/$surface")" == new ]] || fail "daemon refresh ran before lock repair"
grep -q "^fixed: refreshed $surface" "$tmp/out" || fail "combined daemon repair was not reported"
# A repair whose test is gone is named as failed, which ends the run red. Cargo passes when a filter matches no test.
mkdir -p "$tmp/gonebin"
cat > "$tmp/gonebin/cargo" <<'SH'
#!/bin/sh
case "$GONE" in
  filter) printf 'running 0 tests\n\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 9 filtered out\n' ;;
  target) echo 'error: no test target named `wire_lockstep` in `acpmux` package' >&2; exit 101 ;;
  "") printf 'running 0 tests\n\nrunning 1 test\ntest result: ok. 1 passed; 0 failed\n' ;;
esac
SH
chmod +x "$tmp/gonebin/cargo"
for gone in filter target ""; do
  status=0
  GONE="$gone" PATH="$tmp/gonebin:$PATH" bash "$FIX" --cargo-only --no-fmt --acpmux-ir "$ir" > "$tmp/out" 2>&1 || status=$?
  if [[ -n "$gone" ]]; then
    [[ "$status" == 3 ]] || fail "a repair with no test ($gone) exits $status, want 3: $(cat "$tmp/out")"
    grep -q '^failed: cargo test .*-p acpmux --lib -- protocol::: its test is missing$' "$tmp/out" || fail "a repair with no test ($gone) is not named as failed: $(cat "$tmp/out")"
  else
    [[ "$status" == 0 ]] || fail "a repair whose test ran is named as failed: $(cat "$tmp/out")"
  fi
done
# --cargo-only: the cargo repairs alone, for the base autofix workflow's cargo-repairs job on a warm pool target (the
# autofix job's one-shot VM built the acpmux bless cold past its 900 s budget); --no-api-compat: the autofix job after
# that job's patch, where --sdk still makes the bindings. base-autofix-cargo-repairs.test.sh tests the hand-off.
ir="$tmp/cargo-only"
mkdir -p "$ir/$spec" "$ir/cmux-tui/crates/cmux-api-compat" "$ir/cmux-tui/spec" "$tmp/cobin"
printf '[package]\nname = "acpmux"\n' > "$ir/cmux-tui/crates/acpmux/Cargo.toml"
printf '[package]\nname = "cmux-api-compat"\n' > "$ir/cmux-tui/crates/cmux-api-compat/Cargo.toml"
echo old > "$ir/$spec/acpmux-protocol.json"; echo old > "$ir/$spec/acpmux-abi.surface.json"
echo old > "$ir/cmux-tui/spec/api-compat.surface.json"
cat > "$tmp/cobin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$CARGO_ARGS"
case "$*" in
  *acpmux*) echo new > crates/acpmux/spec/acpmux-protocol.json; echo new > crates/acpmux/spec/acpmux-abi.surface.json ;;
  *api-compat-check*) echo new > spec/api-compat.surface.json ;;
esac
SH
chmod +x "$tmp/cobin/cargo"
# A stand-in tree-inputs check: --cargo-only must not make the reports every run makes.
mkdir -p "$tmp/cofix/scripts/cmux-next" "$tmp/cofix/scripts/ci"
cp "$FIX" "$tmp/cofix/scripts/cmux-next/base-autofix.sh"
: > "$tmp/cofix/scripts/cmux-next/base-autofix-frozen.txt"
printf 'import sys\nprint("blob cmux-tui/missing.txt", file=sys.stderr)\n' > "$tmp/cofix/scripts/ci/check_cmux_tui_tree_inputs.py"
git -C "$ir" init -q && git -C "$ir" add -A && git -C "$ir" -c user.name=t -c user.email=t@t commit -qm fixture
CARGO_ARGS="$tmp/co-args" PATH="$tmp/cobin:$PATH" bash "$tmp/cofix/scripts/cmux-next/base-autofix.sh" \
  --cargo-only --no-fmt --api-compat --acpmux-ir "$ir" > "$tmp/out" 2>&1 || fail "--cargo-only failed"
grep -qx "fixed: blessed $spec/acpmux-protocol.json" "$tmp/out" || fail "--cargo-only did not bless the acpmux IR"
grep -qx "fixed: refreshed cmux-tui/spec/api-compat.surface.json" "$tmp/out" || fail "--cargo-only --api-compat did not refresh the daemon ABI surface"
grep -q "tree input" "$tmp/out" && fail "--cargo-only made the tree-inputs report"
git -C "$ir" checkout -q -- .
rm -f "$tmp/co-args"
# The autofix job after the patch: --sdk regenerates the bindings, --no-api-compat leaves the surface to the patch.
CARGO_ARGS="$tmp/co-args" PATH="$tmp/cobin:$PATH" bash "$tmp/cofix/scripts/cmux-next/base-autofix.sh" \
  --no-fmt --sdk --no-api-compat "$ir" > "$tmp/out" 2>&1 || fail "--sdk --no-api-compat failed"
[[ ! -e "$tmp/co-args" ]] || fail "--no-api-compat still ran cargo: $(cat "$tmp/co-args")"
grep -q "tree input blob cmux-tui/missing.txt" "$tmp/out" || fail "a full run lost the tree-inputs report"
# --sdk alone still refreshes the surface (the fallback when the cargo-repairs job did not run).
CARGO_ARGS="$tmp/co-args" PATH="$tmp/cobin:$PATH" bash "$tmp/cofix/scripts/cmux-next/base-autofix.sh" \
  --no-fmt --sdk "$ir" > "$tmp/out" 2>&1 || fail "--sdk failed"
grep -q api-compat-check "$tmp/co-args" || fail "--sdk no longer refreshes the daemon ABI surface"

# Each repair stands alone. From 12-21 to 12-25 `cargo fmt` in cmux-tui failed on a crate outside the workspace and
# ended the script, so no run landed any repair. Two generators and the formatter fail here: the repairs before,
# between and after them are made, a failed one's files go back to what they were (an earlier edit included, a new
# file gone), each is named, and the status is 3.
alone="$tmp/alone"; alone_gen="$tmp/alone-generated"; alone_bin="$tmp/alone-bin"
mkdir -p "$alone/cmux-tui/crates/cmux-app-host/tools" "$alone/cmux-tui/crates/cmux-app-host/generated" "$alone/web/scripts" \
  "$alone/web/data" "$alone/plans/cmux-next" "$alone/scripts" "$alone/webviews/src" "$alone_gen/plans/cmux-next" "$alone_bin"
printf '[workspace]\nmembers = []\n' > "$alone/cmux-tui/Cargo.toml"
echo '// generator' > "$alone/web/scripts/export-docs-shortcuts.ts"
echo '// generator' > "$alone/cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts"
echo committed > "$alone/web/data/cmux-shortcuts.generated.json"
echo committed > "$alone/cmux-tui/crates/cmux-app-host/generated/scopes.json"
echo old > "$alone/plans/cmux-next/actions.md"; echo new > "$alone_gen/plans/cmux-next/actions.md"
echo 'a  =1' > "$alone/webviews/src/a.ts"
echo 'echo "fixed: regenerated the bindings"' > "$alone/scripts/ios-ffi-bindings.sh"
git -C "$alone" init -q && git -C "$alone" add -A && git -C "$alone" -c user.name=t -c user.email=t@t commit -qm alone
echo 'a = 1' > "$alone/webviews/src/a.ts"
git -C "$alone" diff --binary > "$tmp/alone.patch"; git -C "$alone" checkout -q -- .
echo "edited before" > "$alone/web/data/cmux-shortcuts.generated.json"
cat > "$alone_bin/bun" <<'BUN'
#!/bin/sh
case "$1" in
  *export-docs-shortcuts.ts) echo half > web/data/cmux-shortcuts.generated.json; echo "shortcuts broke" >&2; exit 1 ;;
  *gen-cmux-global.ts)
    echo half > cmux-tui/crates/cmux-app-host/generated/scopes.json
    echo half > cmux-tui/crates/cmux-app-host/generated/new.json
    echo "app host broke" >&2; exit 1 ;;
esac
BUN
printf '#!/bin/sh\necho "package cmux-app-ffi is not a member of the workspace" >&2\nexit 1\n' > "$alone_bin/cargo"
chmod +x "$alone_bin/bun" "$alone_bin/cargo"
alone_status=0
PATH="$alone_bin:$PATH" bash "$FIX" --generated "$alone_gen" --docs-shortcuts --app-host --webviews-fmt-patch "$tmp/alone.patch" \
  --ios-ffi "$alone" > "$tmp/out" 2>&1 || alone_status=$?
[[ "$alone_status" == 3 ]] || fail "failed repairs beside good ones must end with status 3, not $alone_status"
[[ "$(cat "$alone/plans/cmux-next/actions.md")" == new ]] || fail "the repair before the failed ones is lost"
[[ "$(cat "$alone/webviews/src/a.ts")" == 'a = 1' ]] || fail "the repair between the failed ones was not made"
grep -q '^fixed: regenerated the bindings' "$tmp/out" || fail "the repair after the failed formatter did not run"
[[ "$(cat "$alone/web/data/cmux-shortcuts.generated.json")" == "edited before" ]] || fail "a failed repair must put back what was there before it"
[[ "$(cat "$alone/cmux-tui/crates/cmux-app-host/generated/scopes.json")" == committed ]] || fail "a failed repair left half of its output"
[[ ! -e "$alone/cmux-tui/crates/cmux-app-host/generated/new.json" ]] || fail "a failed repair left its new file"
grep -q '^failed: docs shortcuts: shortcuts broke' "$tmp/out" || fail "the failed docs shortcuts are not named"
grep -q '^failed: app-host files: app host broke' "$tmp/out" || fail "the failed app-host files are not named"
grep -q '^failed: cargo fmt in cmux-tui: ' "$tmp/out" || fail "the failed formatter is not named"
[[ "$(grep -c '^failed: ' "$tmp/out")" == 3 ]] || fail "a repair that worked is named as failed"
[[ -z "$(git -C "$alone" diff --cached --name-only)" ]] || fail "a repair changed the checkout's index"

echo "base autofix: ok"
