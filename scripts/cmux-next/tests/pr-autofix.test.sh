#!/usr/bin/env bash
# The PR autofix regenerates the action exports (plans/cmux-next/action-surfaces.json,
# actions.md, links.json) so no pull request carries them by hand: a change to
# the action catalog or its exports turns the Mac `actions` repair on
# (autofix-areas.sh), and the push job's apply script (pr-autofix-apply.sh)
# accepts the regenerated exports but still refuses a workflow file. The
# app-host generated files (cmux-tui/crates/cmux-app-host/generated, read from
# the same export and the operation catalogs) are an autofix repair too, and so
# are the settings exports a CmuxNextSettings change needs. No network.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
AREAS="$ROOT_DIR/scripts/cmux-next/autofix-areas.sh"
APPLY="$ROOT_DIR/scripts/cmux-next/pr-autofix-apply.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-pr-autofix.XXXXXX")"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "FAIL: $*" >&2; cat "$tmp/out" >&2 2>/dev/null || true; exit 1; }

area() { # changed path -> the actions area's value
  printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^actions=//p'
}
for path in Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionCatalog.swift \
  Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionCatalog.xcstrings \
  Packages/macOS/CmuxNext/Sources/CmuxNextActions/DeepLink/DeepLinkExport.swift \
  Packages/macOS/CmuxNext/Sources/CmuxNextAccount/Config/CloudConfiguration.swift \
  plans/cmux-next/action-surfaces.json plans/cmux-next/actions.md plans/cmux-next/links.json; do
  [[ "$(area "$path")" == true ]] || fail "a change to $path must regenerate the action exports"
done
[[ "$(area webviews/src/main.tsx)" == false ]] || fail "a webviews change must not start the Mac export job"
# Every daemon ABI checker input must request the SDK repair, for base and PR callers.
sdk() { printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^sdk=//p'; }
for path in cmux-tui/spec/sdk-schema.json cmux-tui/spec/api-compat.json \
  cmux-tui/spec/api-compat-fixtures.json cmux-tui/spec/api-compat.surface.json \
  cmux-tui/crates/cmux-api-compat/src/bin/api-compat-check.rs \
  cmux-tui/crates/cmux-api-compat/src/coverage.rs cmux-tui/crates/cmux-api-compat/Cargo.toml \
  cmux-tui/Cargo.toml cmux-tui/Cargo.lock cmux-tui/rust-toolchain.toml \
  cmux-tui/bindings/codegen/generate.py; do
  [[ "$(sdk "$path")" == true ]] || fail "a change to $path must refresh the daemon ABI surface"
done
[[ "$(sdk webviews/src/main.tsx)" == false ]] || fail "an unrelated change must not request SDK repair"
settings() { printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^settings=//p'; }
for path in schemas/settings/source/sidebar.json schemas/settings/generator/sidebar.json schemas/settings/retired-keys.json \
  scripts/cmux-next/autofix-areas.sh; do
  [[ "$(settings "$path")" == true ]] || fail "a change to $path must regenerate the settings exports"
done
[[ "$(settings webviews/src/main.tsx)" == false ]] || fail "a webviews change must not start the Mac settings export"
[[ "$(bash "$AREAS" --all | sed -n 's/^actions=//p')" == true ]] || fail "--all must include the action exports"
capabilities() { printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^capabilities=//p'; }
for path in Packages/macOS/CmuxNext/Sources/CmuxNextDaemon/Connection/DaemonEndpoint.swift \
  Packages/macOS/CmuxNext/Tests/CmuxNextDaemonTests/DaemonCapabilityExportTests.swift \
  plans/cmux-next/daemon-capabilities.json; do
  [[ "$(capabilities "$path")" == true ]] || fail "a change to $path must repair the daemon capability export"
done
[[ "$(capabilities webviews/src/main.tsx)" == false ]] || fail "a webviews change must not repair the daemon capability export"
apphost() { printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^apphost=//p'; }
for path in cmux-tui/spec/resource-operations-v2.json backend/catalog/cloud-operations.json \
  plans/cmux-next/action-surfaces.json first-party-apps/notes/catalog.json \
  cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts cmux-tui/crates/cmux-app-host/generated/scopes.json; do
  [[ "$(apphost "$path")" == true ]] || fail "a change to $path must regenerate the app-host files"
done
[[ "$(apphost webviews/src/main.tsx)" == false ]] || fail "a webviews change must not regenerate the app-host files"
# The settings exports (schemas/settings/settings-schema.json and
# docs/mdm) follow a CmuxNextSettings change on the same Mac job, so a pull
# request that adds a setting lands with them instead of a red defaults-snapshot.
locks() { printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^locks=//p'; }
[[ "$(locks cmux-tui/Cargo.toml)" == true ]] || fail "a Cargo.toml change must check every lock"
[[ "$(locks Native/DiffSidecar/Cargo.lock)" == true ]] || fail "a Cargo.lock change anywhere must check every lock"
[[ "$(locks cmux-tui/crates/x/src/lib.rs)" == false ]] || fail "a Rust source change alone must not run the lock repair"
settings() { printf '%s\n' "$1" | bash "$AREAS" | sed -n 's/^settings=//p'; }
for path in Packages/macOS/CmuxNext/Sources/CmuxNextSettings/CmuxConfigSnapshot.swift \
  Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/settings.demo.title.xcstrings schemas/settings/settings-schema.json; do
  [[ "$(settings "$path")" == true ]] || fail "a change to $path must regenerate the settings exports"
done
[[ "$(settings webviews/src/main.tsx)" == false ]] || fail "a webviews change must not regenerate the settings exports"

repo="$tmp/repo"
mkdir -p "$repo/plans/cmux-next" "$repo/web/data" "$repo/.github/workflows"
mkdir -p "$repo/cmux-tui/crates/cmux-app-host/generated"
mkdir -p "$repo/schemas/settings" "$repo/schemas/settings-export" "$repo/docs/mdm"
# Exactly the files the settings export writes: the one list both the exporter and the checker read.
settings_exports=()
while IFS= read -r file; do settings_exports+=("$file"); done < <(
  sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$ROOT_DIR/scripts/cmux-next/settings-exports.txt")
(( ${#settings_exports[@]} >= 3 )) || fail "could not read the settings export list"
for file in plans/cmux-next/action-surfaces.json plans/cmux-next/actions.md plans/cmux-next/links.json \
  web/data/cmux-shortcuts.generated.json cmux-tui/crates/cmux-app-host/generated/scopes.json .github/workflows/x.yml \
  "${settings_exports[@]}"; do
  echo old > "$repo/$file"
done
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm fixture
for file in plans/cmux-next/action-surfaces.json plans/cmux-next/actions.md plans/cmux-next/links.json \
  web/data/cmux-shortcuts.generated.json cmux-tui/crates/cmux-app-host/generated/scopes.json "${settings_exports[@]}"; do
  echo new > "$repo/$file"
done
git -C "$repo" diff --binary > "$tmp/exports.patch"
git -C "$repo" checkout -q -- .
bash "$APPLY" "$tmp/exports.patch" "$repo" > "$tmp/out" 2>&1 || fail "the regenerated action exports must apply"
[[ "$(cat "$repo/plans/cmux-next/links.json")" == new ]] || fail "links.json must be applied"
[[ "$(cat "$repo/cmux-tui/crates/cmux-app-host/generated/scopes.json")" == new ]] || fail "the app-host files must be applied"
grep -q '^applied: plans/cmux-next/action-surfaces.json' "$tmp/out" || fail "the applied export must be reported"
for file in "${settings_exports[@]}"; do
  [[ "$(cat "$repo/$file")" == new ]] || fail "the settings export $file must be applied"
done
git -C "$repo" checkout -q -- .

# Only those exports: another file beside them is not an autofix output.
for stray in docs/mdm/notes.md schemas/settings-export/other.txt; do
  echo new > "$repo/$stray"
  git -C "$repo" add -N "$repo/$stray"
  git -C "$repo" diff --binary > "$tmp/stray.patch"
  git -C "$repo" reset -q -- "$repo/$stray" && rm -f "$repo/$stray"
  bash "$APPLY" "$tmp/stray.patch" "$repo" > "$tmp/out" 2>&1 && fail "$stray is not a settings export and must be refused"
done

echo new > "$repo/.github/workflows/x.yml"
git -C "$repo" diff --binary > "$tmp/workflow.patch"
git -C "$repo" checkout -q -- .
bash "$APPLY" "$tmp/workflow.patch" "$repo" > "$tmp/out" 2>&1 && fail "a workflow file must be refused"

# A formatter patch is produced from the merge tree but applied to the exact
# PR head. The functional file must survive that handoff, and the repair
# commit must have the PR head as its parent. This guards against a collapsed
# formatter-only autofix commit.
fixture="$tmp/ancestry"
mkdir -p "$fixture/webviews" "$fixture/src"
printf 'const functional = "PR behavior";\n' > "$fixture/src/feature.ts"
printf 'const formatted = 1;\n' > "$fixture/webviews/App.tsx"
git -C "$fixture" init -q
git -C "$fixture" add -A
git -C "$fixture" -c user.name=t -c user.email=t@t commit -qm base
printf 'const functional = "PR behavior + test";\n' > "$fixture/src/feature.ts"
git -C "$fixture" add src/feature.ts
git -C "$fixture" -c user.name=t -c user.email=t@t commit -qm pr
head_sha="$(git -C "$fixture" rev-parse HEAD)"
printf 'const formatted = 2;\n' > "$fixture/webviews/App.tsx"
git -C "$fixture" diff --binary -- webviews/App.tsx > "$tmp/formatter.patch"
git -C "$fixture" checkout -q -- .
bash "$APPLY" "$tmp/formatter.patch" "$fixture" > "$tmp/out" 2>&1 || fail "the formatter patch must apply to the PR head"
git -C "$fixture" add -A
git -C "$fixture" -c user.name=t -c user.email=t@t.com commit -qm autofix
[[ "$(git -C "$fixture" rev-parse HEAD^)" == "$head_sha" ]] || fail "autofix parent must remain the exact PR head"
grep -q 'PR behavior + test' "$fixture/src/feature.ts" || fail "autofix must preserve the PR functional file"
# The defaults snapshot is bot-only (#21946): the repair's rewrite of it is left out, the rest applies.
fixture="$tmp/bot-only"
mkdir -p "$fixture/schemas/defaults" "$fixture/webviews"
printf '{"old": true}\n' > "$fixture/schemas/defaults/cmux-next.json"
printf 'const a = 1;\n' > "$fixture/webviews/App.tsx"
git -C "$fixture" init -q && git -C "$fixture" add -A && git -C "$fixture" -c user.name=t -c user.email=t@t commit -qm base
printf '{"new": true}\n' > "$fixture/schemas/defaults/cmux-next.json"
printf 'const a = 2;\n' > "$fixture/webviews/App.tsx"
git -C "$fixture" diff --binary > "$tmp/bot-only.patch"
git -C "$fixture" checkout -q -- .
bash "$APPLY" "$tmp/bot-only.patch" "$fixture" > "$tmp/out" 2>&1 || fail "a patch with the snapshot must still apply its other repairs"
grep -q '"old"' "$fixture/schemas/defaults/cmux-next.json" || fail "the defaults snapshot is bot-only and must not be applied"
grep -q 'a = 2' "$fixture/webviews/App.tsx" || fail "the other repairs still apply"
grep -q 'dropped: schemas/defaults/cmux-next.json' "$tmp/out" || fail "the dropped snapshot is reported"
# The daemon baseline travels with bindings; its authored rules/fixtures never do.
abi="$tmp/abi-patch"
surface=cmux-tui/spec/api-compat.surface.json
binding=cmux-tui/bindings/python/cmux/raw/_generated/wire.py
mkdir -p "$abi/$(dirname "$surface")" "$abi/$(dirname "$binding")"
for file in "$surface" "$binding" cmux-tui/spec/api-compat.json cmux-tui/spec/api-compat-fixtures.json; do
  echo old > "$abi/$file"
done
git -C "$abi" init -q && git -C "$abi" add -A && git -C "$abi" -c user.name=t -c user.email=t@t commit -qm fixture
for file in "$surface" "$binding"; do echo repaired > "$abi/$file"; done
git -C "$abi" diff --binary > "$tmp/abi.patch"
git -C "$abi" checkout -q -- .
bash "$APPLY" "$tmp/abi.patch" "$abi" > "$tmp/out" 2>&1 || fail "mixed daemon baseline/bindings patch must apply"
for file in "$surface" "$binding"; do
  [[ "$(cat "$abi/$file")" == repaired ]] || fail "$file was lost from the mixed patch"
done
for authored in cmux-tui/spec/api-compat.json cmux-tui/spec/api-compat-fixtures.json; do
  git -C "$abi" checkout -q -- .
  echo repaired > "$abi/$surface"
  echo edited > "$abi/$authored"
  git -C "$abi" diff --binary > "$tmp/abi-authored.patch"
  git -C "$abi" checkout -q -- .
  if bash "$APPLY" "$tmp/abi-authored.patch" "$abi" > "$tmp/out" 2>&1; then fail "$authored must be refused"; fi
  [[ "$(cat "$abi/$surface")" == old ]] || fail "refused mixed patch partially applied"
done
echo "pr autofix: ok"
