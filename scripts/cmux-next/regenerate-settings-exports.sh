#!/usr/bin/env bash
# Regenerates the settings exports for the CI and the autofix bots, on a Mac
# runner: build the CmuxNextSettingsExport tool (CmuxNextSettings and what it
# depends on, never the package's test bundle), compile the string catalogs,
# then run the tool, which writes settings-schema.json and docs/mdm through the
# calls SettingsSchemaExportTests and ManagedPreferencesManifestTests check.
# It used to run those two tests with CMUX_UPDATE_ACTION_SURFACES=1 and
# CMUX_UPDATE_MDM_SCHEMA=1 after `swift build --build-tests`, so a compile error
# in any of the package's test targets failed every settings export: on
# 2026-11-25 two CmuxNextAppTests errors failed the base autofix's Mac exports
# from 04:26Z to 07:07Z and the daemon kept a schema without presence.live.
# It copies every export that changed into OUT
# at its repository path: the --generated DIR of
# scripts/cmux-next/base-autofix.sh, which copies them over the checkout and
# then rewrites the defaults snapshot (defaults_guard.py snapshot) from them.
# The exports stay checked in; no lane regenerates them by hand. Their source
# stamp is derived (defaults_guard.py source-stamp), never committed.
#
# Usage: scripts/cmux-next/regenerate-settings-exports.sh OUT
# CMUX_SETTINGS_EXPORTS_ALL=1 copies every export into OUT, changed or not.
#
# An OUT that ends in .patch is a bundle, for a lane whose pull request changes
# CmuxNextSettings sources (the PR autofix only uploads a patch on
# pull_request events, and a fleet step returns one --artifact file, so a run
# with a folder handed back a single docs/mdm file). It also writes the files
# that follow the schema: the docs settings
# reference (web/data/next-docs/settings-reference.generated.json) and the
# defaults snapshot (schemas/defaults/cmux-next.json, bot-only (#21946): drop
# it before you commit, as pr-autofix-apply.sh does). OUT is then one
# `git diff --binary` patch of every regenerated file against the step's
# commit, for `git apply --index`. The bots pass a folder. On the fleet (the
# package needs the macOS SDK, so there is no Linux route):
#   cmux-ci run --class light --script scripts/cmux-next/regenerate-settings-exports.sh \
#     --arg=settings-exports.patch --artifact settings-exports.patch --ref <full sha> --key <unique key>
#   cmux-ci artifact <step id> settings-exports.patch
set -euo pipefail
# cmux-ci-warm-contract: swiftpm-v1
# swift build needs the macOS SDK and the app FFI: fleet or GitHub runner only.
# shellcheck source-path=SCRIPTDIR source=lib/fleet-only.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/fleet-only.sh"
cmux_next_require_fleet regenerate-settings-exports.sh "swift build" "cmux-next generated files / base autofix action exports"
# shellcheck source-path=SCRIPTDIR source=lib/warm-swiftpm.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/warm-swiftpm.sh"
# One EXIT trap for every temporary path: a second `trap ... EXIT` would replace
# the first and leak what it cleaned up.
cmux_next_cleanup_paths=()
cmux_next_cleanup() { (( ${#cmux_next_cleanup_paths[@]} == 0 )) || rm -rf "${cmux_next_cleanup_paths[@]}"; }
trap cmux_next_cleanup EXIT
bundle=""
if [[ "${1:?usage: $0 OUT}" == *.patch ]]; then
  bundle="$(mkdir -p "$(dirname "$1")" && cd "$(dirname "$1")" && pwd)/$(basename "$1")"
  out="$(mktemp -d)"
  cmux_next_cleanup_paths+=("$out")
else
  out="$(mkdir -p "$1" && cd "$1" && pwd)"
fi
root="$(git rev-parse --show-toplevel)"
# CMUX_SETTINGS_EXPORTS_LIST is the list to use instead of the one beside this script: the only
# caller is check-settings-exports.sh's export from the BASE parent's settings sources, which write
# what the base listed. With HEAD's list, an export the pull request removes is written by those
# sources and then refused below as unlisted, which fails the check on the removal itself
# (review of #23915).
list="${CMUX_SETTINGS_EXPORTS_LIST:-$(dirname "${BASH_SOURCE[0]}")/settings-exports.txt}"
exports=()
while IFS= read -r path; do exports+=("$path"); done < <(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$list")
(( ${#exports[@]} )) || { echo "::error::$list lists no export" >&2; exit 1; }

package="$root/Packages/macOS/CmuxNext"
cmux_next_warm_select_xcode
# The job that built the package itself (CMUX_NEXT_JOB_BUILT=plain) already ran the guard.
[[ "${CMUX_NEXT_JOB_BUILT:-}" == plain ]] || swiftpm_binary_module_guard "$package"
cd "$package"
swift build ${cmux_next_swift_args[@]+"${cmux_next_swift_args[@]}"} --product CmuxNextSettingsExport
bin="$(swift build ${cmux_next_swift_args[@]+"${cmux_next_swift_args[@]}"} --show-bin-path)"
# SwiftPM copies raw catalogs but can keep old compiled tables on a reused
# runner; the exported texts come from the compiled tables.
CMUX_SWIFT_BIN_PATH="$bin" "$root/scripts/cmux-next/compile-string-catalogs.sh"
# Each export must be newer than this marker (checked below), so a run that
# fails before it writes never hands over an old copy as fresh.
marker="$(mktemp)"
cmux_next_cleanup_paths+=("$marker")
# What was already changed before the export: check-settings-exports.sh checks the BASE parent's
# settings sources out in place (schemas/settings/source/*.json among them) before it exports from
# them, so those show in `git status` without the export writing them.
dirty_before="$(cd "$root" && git status --porcelain --untracked-files=all -- docs/mdm schemas/settings)"
sleep 1 # sleep-ok: an mtime-granularity tick: the marker must be older than anything the tool writes
"$bin/CmuxNextSettingsExport" "$root"
cd "$root"
# A file the exporters wrote that this list does not name would be left stale
# by the bots: refuse it. Written: a status line that is new, or a file newer than the marker.
listed="$(printf '%s\n' "${exports[@]}")"
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  path="${line:3}"
  grep -qxF -- "$path" < <(printf '%s\n' "$listed") && continue
  grep -qxF -- "$line" < <(printf '%s\n' "$dirty_before") && [[ ! "$path" -nt "$marker" ]] && continue
  echo "::error::the settings export wrote $path, which regenerate-settings-exports.sh does not list" >&2; exit 1
done < <(git status --porcelain --untracked-files=all -- docs/mdm schemas/settings)
for file in "${exports[@]}"; do
  # OUT can sit in a kept .build (a fleet warm slot): drop an earlier run's copy, so only
  # what this run regenerated is handed over.
  rm -f -- "$out/$file"
  [[ -f "$file" ]] || { echo "::error::$file was not written by the settings export" >&2; exit 1; }
  # An export test that failed before it wrote leaves the old copy: a failed regeneration, not a fresh one.
  [[ "$file" -nt "$marker" ]] || { echo "::error::the settings export did not rewrite $file" >&2; exit 1; }
  # An export that is not committed yet counts as changed. With
  # CMUX_SETTINGS_EXPORTS_ALL=1 every export is copied (base-autofix-settings-exports.sh).
  if [[ "${CMUX_SETTINGS_EXPORTS_ALL:-}" != 1 ]] && git ls-files --error-unmatch -- "$file" >/dev/null 2>&1 \
    && git diff --quiet -- "$file"; then continue; fi
  mkdir -p "$out/$(dirname "$file")"
  cp "$file" "$out/$file"
  echo "regenerated: $file"
done
[[ -n "$bundle" ]] || exit 0
# The files that follow the schema, then one patch of everything regenerated.
followers=(web/data/next-docs/settings-reference.generated.json schemas/defaults/cmux-next.json)
if command -v bun >/dev/null 2>&1; then
  bun web/scripts/export-next-docs.ts --settings
else
  node web/scripts/export-next-docs.ts --settings # Node 22.18+ strips the types
fi
python3 scripts/ci/defaults_guard.py snapshot
git add --intent-to-add -- "${exports[@]}" "${followers[@]}"
git diff --binary HEAD -- "${exports[@]}" "${followers[@]}" > "$bundle"
echo "bundle: $bundle"
git diff --stat HEAD -- "${exports[@]}" "${followers[@]}"
