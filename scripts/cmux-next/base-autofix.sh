#!/usr/bin/env bash
# Repairs the mechanical reds of a feat-cmux-next checkout in place, without
# committing or pushing (cmux-next-base-autofix.yml does that):
#   - generated files: copies DIR's files (the cmux-next generated files job's
#     cmux-next-generated-patch artifact, or the base autofix's action-exports
#     artifact: the action contracts, the CI target graph and the settings
#     exports, regenerated on a Mac by
#     regenerate-action-exports.sh and regenerate-settings-exports.sh, at their
#     repository paths) over the checkout;
#   - the CI target graph: rewrites Packages/macOS/CmuxNext/ci-target-graph.json
#     from FILE, the package's `swift package dump-package` output (Swift 6.2
#     on Linux dumps the same manifest as the Mac);
#   - SDK wire layers: every language binding's generated files from
#     cmux-tui/spec/sdk-schema.json (cmux-tui/bindings/codegen/generate.py; with --sdk);
#   - the daemon capability export: plans/cmux-next/daemon-capabilities.json from
#     cmux-tui/spec/gui-capabilities.json (scripts/cmux-next/check-daemon-capabilities-fresh.py; with --capabilities);
#   - the docs shortcuts: web/data/cmux-shortcuts.generated.json from the
#     committed action catalog export (web/scripts/export-docs-shortcuts.ts;
#     with --docs-shortcuts);
#   - the app-host generated files: cmux-tui/crates/cmux-app-host/generated
#     (the typed cmux global, scopes and ops) from the operation catalogs, the
#     action catalog export and the first-party apps' fragments
#     (cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts; with --app-host),
#     then the copies the app bundles from them
#     (scripts/cmux-next/sync-app-runtime.sh; with --app-host);
#   - the defaults snapshot: schemas/defaults/cmux-next.json from the action
#     and settings exports (scripts/ci/defaults_guard.py snapshot), after
#     --generated copied the regenerated exports in;
#   - the namespace ratchet: drops the rows of scripts/lint-namespace-types-ratchet.txt
#     whose type is fixed or gone (shrink only; with --ratchets), and the
#     namespace lint's safe rewrites of new findings (--namespace-fix; with
#     --ratchets);
#   - the cloud wire clients: the TypeScript and Rust clients from the committed
#     cloud catalog (backend/packages/protocol/scripts/export-client.ts and
#     export-rust-client.ts; with --cloud-clients);
#   - webviews formatting: applies PATCH, the `vp fmt` output of the
#     workflow's read-only webviews-fmt job (it installs webviews' packages,
#     which never run next to the push token); a patch reaching outside
#     webviews/, or into its package.json or lockfile, is not applied
#     (with --webviews-fmt-patch PATCH). The base autofix's job also rebuilds the Chief memory
#     inspector page (build-optchat-inspector-web.sh, which bundles webviews
#     sources), so the patch may also carry
#     Native/OptChat/optchat-chief/inspector/index.html (a stale page left after
#     #22839 broke every webviews bundle build);
#   - cmux-tui tree inputs: reports each embed check_cmux_tui_tree_inputs.py
#     finds missing;
#   - the app FFI pin: reports a stale pin (Package.swift is frozen; the
#     app-ffi-repin pull request carries it);
#   - formatting: cargo fmt over the cmux-tui workspace and each OptChat crate
#     (Native/OptChat; unless --no-fmt);
#   - Cargo locks: every tracked Cargo.lock that no longer matches its
#     workspace's manifests is rewritten with `cargo update --workspace` (only
#     what the manifests now need; scripts/cmux-next/cargo-locks.py fix; with
#     --locks). A manifest change in one workspace leaves another workspace's
#     lock stale through a path dependency: eb4f3eb1d94 (a direct push) changed
#     cmux-tui/Cargo.toml, and cmux-app-ffi's lock failed --locked on every pull
#     request until #40883. Only Cargo.lock files are written.
#   - the daemon ABI surface: cmux-tui/spec/api-compat.surface.json, refreshed with --sdk
#     by api-compat-check --write only when breaks have rules and the fixtures pass.
#     Frozen surfaces are skipped; a failed check keeps the incoming surface.
#   - the acpmux protocol IR and ABI surface: cmux-tui/crates/acpmux/spec/acpmux-protocol.json and
#     acpmux-abi.surface.json, written by acpmux's own protocol tests with ACPMUX_PROTOCOL_BLESS=1
#     (with --acpmux-ir). The surface is written only when every ABI break has a rule in
#     acpmux-abi.compat.json; when the tests still fail both files are put back and the run reports it.
#     The same flag regenerates the wire manifests (cmux-tui/spec/wire: acpmux.json, cmux-remote.json,
#     relay-frame.json) with each protocol's own manifest test and CMUX_UPDATE_WIRE_MANIFEST=1.
#   - the CLI request fixture: cmux-tui/spec/fixtures/cli-action-requests.json, the action.run requests the CLI
#     encodes for each CLI action in plans/cmux-next/action-surfaces.json, written by cmux-tui's own contract test
#     with CMUX_UPDATE_CLI_ACTION_REQUESTS=1 (with --cli-requests). The app's ArgumentActionContractTests read it.
#   - the phone's app-level API contract: cmux-next-ios/rust/crates/cmux-mobile-api/phone-api.json and
#     phone-api.surface.json, written by cmux-mobile-host's phone_api_contract test with CMUX_UPDATE_PHONE_API=1
#     (with --phone-api), after the SDK schema and acpmux IR it reads. A break with no rule in
#     phone-api.compat.json fails the test; both files are then put back and the run reports it.
#   - the iPhone app's uniffi Swift bindings: rewrites
#     cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift from
#     cmux-mobile-link-ffi (scripts/ios-ffi-bindings.sh, a host cargo build; with --ios-ffi).
#     Only that file is written.
#   - the published settings keys: adds a regenerated settings schema's new rows to
#     schemas/settings/published-keys.txt with cmux-config's own writer
#     (CMUX_PUBLISHED_KEYS_WRITE=1 cargo test -p cmux-config --test published_keys).
#     Only that file is written.
#   - --cargo-only: the cargo repairs alone (the locks, the daemon ABI surface, the acpmux IR, the phone API contract
#     and the iPhone FFI bindings, as their flags ask), with none of the reports every run makes. The workflow's
#     read-only cargo-repairs job runs them so on a pool runner whose cargo target is kept warm
#     (scripts/ci/pool-warm-target.sh) and hands the autofix job a patch (base-autofix-repair.sh CARGO_REPAIRS_DIR);
#     --no-api-compat then leaves the daemon ABI surface to that patch while --sdk still regenerates the bindings.
#   - undeclared pull request jobs: each job no router declares its inputs to is
#     recorded as runs-always in scripts/ci/job-inputs-always.json
#     (scripts/ci/job_inputs.py fix; with --job-inputs). Only that file is written.
# Dependency order: the docs shortcuts and app-host files are rewritten from
# action-surfaces.json, so they run after --generated copied the regenerated
# exports in. With --unverified-exports (the exports' inputs changed but their
# Mac job did not regenerate them on this tree) both are left and reported,
# never rewritten from a possibly stale export. With --app-host-committed-exports
# (the base autofix: the committed export is the base's own, and app platform
# checks the app-host files against it) the app-host files are still rewritten
# from the committed export and the operation catalogs, so an operation catalog
# change never waits on the Mac job; the run that lands the regenerated exports
# rewrites them again. --unverified-exports and
# --unverified-settings-exports (the settings exports' inputs changed but the
# Mac job did not regenerate them) also leave the defaults snapshot, which
# reads both exports.
# A path matching base-autofix-frozen.txt is never written; it is reported.
# Prints one line per change ("fixed: ..."), skip ("skipped (frozen): ...") or
# repair left to a person ("left: ...").
# Each repair stands alone: one whose command fails prints "failed: ...", puts its files back and the others still
# run. The exit status is then 3: what the tree holds is good to land, and the caller names the failed ones.
#
# Usage: scripts/cmux-next/base-autofix.sh [--generated DIR] [--package-dump FILE] [--strings] [--sdk] [--capabilities] [--docs-shortcuts] [--app-host] [--app-host-committed-exports] [--unverified-exports] [--unverified-settings-exports] [--ratchets] [--cloud-clients] [--webviews-fmt-patch PATCH] [--locks] [--acpmux-ir] [--cli-requests] [--phone-api] [--ios-ffi] [--job-inputs] [--no-fmt] [--cargo-only] [--api-compat|--no-api-compat] REPO
set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
generated="" package_dump="" sdk=0 capabilities=0 docs_shortcuts=0 app_host=0 app_host_committed=0 unverified_exports=0 unverified_settings=0 ratchets=0 cloud_clients=0 webviews_patch="" locks=0 acpmux_ir=0 cli_requests=0 phone_api=0 ios_ffi=0 job_inputs=0 fmt=1 cargo_only=0 api_compat=
while (( $# > 1 )); do
  case "$1" in
    --generated) generated="$2"; shift 2 ;;
    --package-dump) package_dump="$2"; shift 2 ;;
    --strings) shift ;; # a no-op since #21946 (page strings are build output)
    --sdk) sdk=1; shift ;;
    --capabilities) capabilities=1; shift ;;
    --docs-shortcuts) docs_shortcuts=1; shift ;;
    --app-host) app_host=1; shift ;;
    --app-host-committed-exports) app_host_committed=1; shift ;;
    --unverified-exports) unverified_exports=1; shift ;;
    --unverified-settings-exports) unverified_settings=1; shift ;;
    --ratchets) ratchets=1; shift ;;
    --cloud-clients) cloud_clients=1; shift ;;
    --webviews-fmt-patch) webviews_patch="$2"; shift 2 ;;
    --locks) locks=1; shift ;;
    --acpmux-ir) acpmux_ir=1; shift ;;
    --cli-requests) cli_requests=1; shift ;;
    --phone-api) phone_api=1; shift ;;
    --ios-ffi) ios_ffi=1; shift ;;
    --job-inputs) job_inputs=1; shift ;;
    --no-fmt) fmt=0; shift ;;
    --cargo-only) cargo_only=1; shift ;;
    --api-compat) api_compat=1; shift ;;
    --no-api-compat) api_compat=0; shift ;;
    *) echo "usage: $0 [--generated DIR] [--package-dump FILE] [--strings] [--sdk] [--capabilities] [--docs-shortcuts] [--app-host] [--app-host-committed-exports] [--unverified-exports] [--unverified-settings-exports] [--ratchets] [--cloud-clients] [--webviews-fmt-patch PATCH] [--locks] [--acpmux-ir] [--cli-requests] [--phone-api] [--ios-ffi] [--job-inputs] [--no-fmt] [--cargo-only] [--api-compat|--no-api-compat] REPO" >&2; exit 2 ;;
  esac
done
repo="$(cd "${1:?usage: $0 [--generated DIR] [--package-dump FILE] [--strings] [--sdk] [--capabilities] [--docs-shortcuts] [--app-host] [--app-host-committed-exports] [--unverified-exports] [--unverified-settings-exports] [--ratchets] [--cloud-clients] [--webviews-fmt-patch PATCH] [--locks] [--acpmux-ir] [--cli-requests] [--phone-api] [--ios-ffi] [--job-inputs] [--no-fmt] [--cargo-only] [--api-compat|--no-api-compat] REPO}" && pwd)"
frozen_list="$script_dir/base-autofix-frozen.txt"
# The daemon ABI surface follows --sdk unless --api-compat or --no-api-compat says otherwise.
[[ -n "$api_compat" ]] || api_compat=$sdk

frozen() { # repository-relative path -> 0 when frozen; a "!" line exempts a path
  local pattern hit=1
  while IFS= read -r pattern; do
    [[ -z "$pattern" || "$pattern" == \#* ]] && continue
    # shellcheck disable=SC2053 # the pattern is a glob
    if [[ "$pattern" == !* ]]; then [[ "$1" == ${pattern#!} ]] && return 1
    elif [[ "$1" == $pattern ]]; then hit=0
    fi
  done < "$frozen_list"
  return "$hit"
}

# A repair's cargo build or test, bounded by CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S seconds (0 or unset: no limit).
# The base autofix sets it (base-autofix-repair.sh): on its JIT runner nothing is warm, and run 46301641807 spent 32
# minutes compiling acpmux's tests cold for a bless that then failed, with the job's commit and push still ahead. Past
# the budget the step fails like any other, so its files are put back and it is left; the line it adds to the step's
# log names the budget for the left: message.
# CMUX_BASE_AUTOFIX_CARGO_DEADLINE (epoch seconds) caps every step's budget at the time left before it, so a job's
# steps together end before the job's timeout (cmux-next-base-autofix.yml cargo-repairs); past it a step does not start.
#
# Each `cargo test` here writes a file from one named test. When that test is gone, cargo passes with 0 tests run (or
# says there is no such target) and the repair does nothing, so it is named as failed.
missing_tests="$(mktemp)"
trap 'rm -f "$missing_tests"' EXIT
cargo_step() {
  local out status=0
  if [[ "$1" != test ]]; then cargo_repair_step "cargo $1" cargo "$@"; return; fi
  out="$(mktemp)"
  cargo_repair_step "cargo $1" cargo "$@" >"$out" 2>&1 || status=$?
  cat "$out"
  if grep -q '^error: no test target named' "$out" \
    || { ((status == 0)) && grep -q '^running 0 tests' "$out" && ! grep -qE '^running [1-9]' "$out"; }; then
    echo "error: cargo $* ran no test"
    printf '%s\n' "cargo $*" >> "$missing_tests"
    status=1
  fi
  rm -f "$out"
  return "$status"
}

# Some generators invoke cargo themselves. Bound their whole operation with
# the same clock as direct cargo invocations, including time spent in children.
cargo_repair_step() {
  local label="$1"
  shift
  local budget="${CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S:-0}" deadline="${CMUX_BASE_AUTOFIX_CARGO_DEADLINE:-0}" status=0 left
  [[ "$budget" =~ ^[0-9]+$ ]] || budget=0
  [[ "$deadline" =~ ^[0-9]+$ ]] || deadline=0
  if ((deadline > 0)); then
    left=$((deadline - $(date +%s)))
    if ((left <= 0)); then echo "error: $label ran past its 0s budget (the job's cargo deadline had passed)" >&2; return 124; fi
    if ((budget == 0 || left < budget)); then budget=$left; fi
  fi
  if ((budget == 0)); then "$@"; return; fi
  timeout --kill-after=30 "$budget" "$@" || status=$?
  if ((status == 124 || status == 137)); then echo "error: $label ran past its ${budget}s budget (no warm build)" >&2; fi
  return "$status"
}

# A repair's command failed: named here, and in the exit status (3) once the others are done. Until 2026-12-25 it ended
# the script, so `cargo fmt` in cmux-tui, red from 12-21 on a crate outside the workspace, threw away every other
# repair of every run for four days.
failed=0
repair_failed() { # NAME [REASON]
  failed=1
  echo "failed: $1${2:+: $2}"
}

# repair NAME [PATH...] -- COMMAND...: runs COMMAND in REPO. When it fails, PATHs go back to what they were before it
# (an earlier repair's edits stay), so half of its output never lands.
snapshot() { # INDEX PATH...: the tree of PATHs as they are now; the checkout's own index stays as it is
  local index="$1" path; shift
  for path; do
    # A path neither in the index nor on disk is no error: the repair may be what makes it.
    GIT_INDEX_FILE="$index" git -C "$repo" add -A -- "$path" >/dev/null 2>&1 || true
  done
  GIT_INDEX_FILE="$index" git -C "$repo" write-tree
}
repair() {
  local name="$1" index log before after rel paths=(); shift
  while [[ "$1" != -- ]]; do paths+=("$1"); shift; done
  shift
  log="$(mktemp)" index="$(mktemp)"
  if ((${#paths[@]})); then
    cp "$(git -C "$repo" rev-parse --path-format=absolute --git-path index)" "$index" 2>/dev/null || rm -f "$index"
    before="$(snapshot "$index" "${paths[@]}")"
  fi
  if ! (cd "$repo" && "$@") >/dev/null 2>"$log"; then
    cat "$log" >&2
    if ((${#paths[@]})); then
      after="$(snapshot "$index" "${paths[@]}")"
      while IFS= read -r -d '' rel; do
        if git -C "$repo" cat-file -e "$before:$rel" 2>/dev/null; then
          GIT_INDEX_FILE="$index" git -C "$repo" checkout --quiet "$before" -- ":(literal)$rel"
        else
          rm -f "${repo:?}/$rel"
        fi
      done < <(git -C "$repo" diff --name-only --no-renames -z "$before" "$after")
    fi
    repair_failed "$name" "$(grep -v '^[[:space:]]*$' "$log" | tail -n 1)"
  else
    cat "$log" >&2
  fi
  rm -f "$log" "$index"
}

# 1. Generated files.
if [[ -n "$generated" && -d "$generated" ]]; then
  while IFS= read -r -d '' file; do
    rel="${file#"$generated"/}"
    [[ "$rel" == .paths ]] && continue  # the generated-files job's path list, not a repository file
    if cmp -s "$file" "$repo/$rel"; then continue; fi
    if frozen "$rel"; then echo "skipped (frozen): $rel"; continue; fi
    mkdir -p "$(dirname "$repo/$rel")"
    cp "$file" "$repo/$rel"
    echo "fixed: regenerated $rel"
  done < <(find "$generated" -type f -print0 | sort -z)
fi

# 1a. Re-pin markers the regenerated action exports settled. A marker under the action catalog's
# tests/awaiting-repin/ says the pinned app FFI does not match the crate yet (swift_parity.rs); once the
# re-pin lands, the regenerated exports carry the change and swift_parity fails until the marker goes.
# The re-pin rarely deletes it, so the exports could never land and every base autofix run failed in its
# test step for hours on 11-21 (debug.envSecretsPlayground): an actions/<id> marker goes when both
# exports have the id, a removal/<id> marker when neither does. Only with both exports regenerated here.
markers=cmux-tui/crates/cmux-action-catalog/tests/awaiting-repin
if [[ -n "$generated" && -f "$generated/plans/cmux-next/action-surfaces.json" && -f "$generated/plans/cmux-next/action-catalog.json" && -d "$repo/$markers" ]]; then
  while IFS= read -r stale; do
    [[ -n "$stale" ]] || continue
    if frozen "$stale"; then echo "skipped (frozen): $stale"; continue; fi
    rm -f "$repo/$stale"
    echo "fixed: deleted $stale (the regenerated exports carry the re-pin)"
  done < <(python3 -I - "$repo" "$markers" <<'PY'
import json, os, sys
repo, markers = sys.argv[1], sys.argv[2]
ids = []
for name in ("action-surfaces.json", "action-catalog.json"):
    try:
        with open(os.path.join(repo, "plans/cmux-next", name)) as f:
            rows = json.load(f)["actions"]
        ids.append({row["id"] for row in rows if isinstance(row, dict) and isinstance(row.get("id"), str)})
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit(0)  # an export that is not the real shape: settle nothing
def marked(kind):
    d = os.path.join(repo, markers, kind)
    return sorted(n for n in os.listdir(d) if not n.startswith(".")) if os.path.isdir(d) else []
for id in marked("actions"):
    if all(id in s for s in ids):
        print(f"{markers}/actions/{id}")
for id in marked("removal"):
    if not any(id in s for s in ids):
        print(f"{markers}/removal/{id}")
PY
  )
  # A fields/<id> marker lists JSON pointers into <id>'s action-catalog.json row that the crate changed and the
  # pinned FFI did not have yet: the committed export keeps the old value until the re-pin. A pointer whose value
  # the regenerated export changed from the committed one (HEAD) is settled, which swift_parity reports as "the re-pin
  # landed, so take /x out". The re-pin rarely takes them out (117 had piled up by 11-26, the exports unregenerated
  # since 11-24), so a marker loses its settled lines here and goes once none are left. A /surfacePlan/ pointer is
  # settled the same way: both exports are regenerated here from the same pin, so action-surfaces.json moved with it.
  # Skipping them left 404 /surfacePlan/contextMenus and contextMenuExemption lines and bindings/scoped_defaults behind
  # after base autofix 2c6e09ec8b7 (12-10), and swift_parity stayed red on feat-cmux-next until #81737 took them out.
  # Every other kind swift_parity reads is settled below too: bindings/, members/, family/, shortcut/, shortcut-removal/.
  while IFS=$'\t' read -r kind stale pointer; do
    [[ -n "$stale" ]] || continue
    if frozen "$stale"; then echo "skipped (frozen): $stale"; continue; fi
    if [[ "$kind" == rm ]]; then
      rm -f "$repo/$stale"
      echo "fixed: deleted $stale (the regenerated exports carry the re-pin)"
    else
      python3 -I -c '
import sys
path, pointer = sys.argv[1], sys.argv[2]
with open(path) as f:
    lines = f.readlines()
with open(path, "w") as f:
    f.writelines(line for line in lines if line.split("#", 1)[0].strip() != pointer)
' "$repo/$stale" "$pointer"
      echo "fixed: took $pointer out of $stale (the regenerated exports carry it)"
    fi
  done < <(python3 -I - "$repo" "$markers" <<'FIELDS'
import json, os, subprocess, sys
repo, markers = sys.argv[1], sys.argv[2]
export = "plans/cmux-next/action-catalog.json"
def rows(text):
    try:
        actions = json.loads(text)["actions"]
    except (ValueError, KeyError, TypeError):
        return None
    return {r["id"]: r for r in actions if isinstance(r, dict) and isinstance(r.get("id"), str)}
try:
    with open(os.path.join(repo, export)) as f:
        new = rows(f.read())
    old = rows(subprocess.run(["git", "-C", repo, "show", f"HEAD:{export}"], capture_output=True, text=True,
                              check=True).stdout)
except (OSError, subprocess.CalledProcessError):
    sys.exit(0)  # no committed export to compare with: settle nothing
if not new or not old:
    sys.exit(0)
MISSING = object()
def at(row, pointer):
    value = row
    for part in pointer.lstrip("/").split("/"):
        part = part.replace("~1", "/").replace("~0", "~")
        if isinstance(value, dict) and part in value:
            value = value[part]
        elif isinstance(value, list) and part.isdigit() and int(part) < len(value):
            value = value[int(part)]
        else:
            return MISSING
    return value
d = os.path.join(repo, markers, "fields")
for id in sorted(n for n in os.listdir(d) if not n.startswith(".")) if os.path.isdir(d) else []:
    rel = f"{markers}/fields/{id}"
    with open(os.path.join(repo, rel)) as f:
        pointers = [p for p in (line.split("#", 1)[0].strip() for line in f) if p]
    if id not in new or id not in old or not pointers:
        continue  # a gone row or an empty marker is swift_parity's to name
    settled = [p for p in pointers if at(new[id], p) != at(old[id], p)]
    if settled and len(settled) == len(pointers):
        print(f"rm\t{rel}\t")
    else:
        for p in settled:
            print(f"edit\t{rel}\t{p}")
# An aliases/<id> marker marks changed palette.aliases[<id>] awaiting the FFI re-pin.
def palette_aliases(text):
    try:
        aliases = json.loads(text)["palette"]["aliases"]
    except (ValueError, KeyError, TypeError):
        return None
    return aliases if isinstance(aliases, dict) else None
try:
    with open(os.path.join(repo, export)) as f:
        new_aliases = palette_aliases(f.read())
    old_aliases = palette_aliases(subprocess.run(["git", "-C", repo, "show", f"HEAD:{export}"], capture_output=True, text=True,
                                                 check=True).stdout)
except (OSError, subprocess.CalledProcessError):
    new_aliases = old_aliases = None
if new_aliases is not None and old_aliases is not None:
    ad = os.path.join(repo, markers, "aliases")
    for id in sorted(n for n in os.listdir(ad) if not n.startswith(".")) if os.path.isdir(ad) else []:
        if new_aliases.get(id) != old_aliases.get(id):
            print(f"rm\t{markers}/aliases/{id}\t")
# A tier/<list>/<id> marker marks an id added to palette.daily or palette.niche awaiting the FFI re-pin.
def palette_tier(text, list_name):
    try:
        items = json.loads(text)["palette"][list_name]
    except (ValueError, KeyError, TypeError):
        return None
    return set(items) if isinstance(items, list) else None
try:
    with open(os.path.join(repo, export)) as f:
        new_export_text = f.read()
except OSError:
    new_export_text = None
if new_export_text is not None:
    for list_name in ("daily", "niche"):
        items = palette_tier(new_export_text, list_name)
        td = os.path.join(repo, markers, "tier", list_name)
        if items is not None and os.path.isdir(td):
            for id in sorted(n for n in os.listdir(td) if not n.startswith(".")):
                if id in items:
                    print(f"rm\t{markers}/tier/{list_name}/{id}\t")
# The other kinds swift_parity reads, each settled as its "the re-pin landed" failure says (swift_parity.rs).
try:
    new_doc = json.loads(new_export_text) if new_export_text is not None else None
    old_doc = json.loads(subprocess.run(["git", "-C", repo, "show", f"HEAD:{export}"], capture_output=True, text=True,
                                        check=True).stdout)
except (ValueError, subprocess.CalledProcessError):
    new_doc = old_doc = None
def files(kind):
    d = os.path.join(repo, markers, kind)
    return sorted(n for n in os.listdir(d) if not n.startswith(".") and os.path.isfile(os.path.join(d, n))) if os.path.isdir(d) else []
if isinstance(new_doc, dict) and isinstance(old_doc, dict):
    # bindings/<list>: pointers into key_binding_defaults.<list> (`/` is the whole list), settled like fields/.
    for name in files("bindings"):
        rel = f"{markers}/bindings/{name}"
        with open(os.path.join(repo, rel)) as f:
            pointers = [p for p in (line.split("#", 1)[0].strip() for line in f) if p]
        base = lambda doc: (doc.get("key_binding_defaults") or {}).get(name, MISSING) if isinstance(doc.get("key_binding_defaults"), dict) else MISSING
        new_list, old_list = base(new_doc), base(old_doc)
        if not pointers or new_list is MISSING or old_list is MISSING:
            continue
        whole = lambda value, p: value if p == "/" else at(value, p)
        settled = [p for p in pointers if whole(new_list, p) != whole(old_list, p)]
        if settled and len(settled) == len(pointers):
            print(f"rm\t{rel}\t")
        else:
            for p in settled:
                print(f"edit\t{rel}\t{p}")
    # members/<name>: a top-level member the dump did not have; settled once it does.
    for name in files("members"):
        if name in new_doc:
            print(f"rm\t{markers}/members/{name}\t")
    # family/<family>/<id>: a palette family member the dump did not have; settled once the family lists it.
    fd = os.path.join(repo, markers, "family")
    families = {f.get("id"): f.get("members") or [] for f in ((new_doc.get("palette") or {}).get("families") or [])
                if isinstance(f, dict)} if isinstance(new_doc.get("palette"), dict) else {}
    for family in sorted(n for n in os.listdir(fd) if not n.startswith(".")) if os.path.isdir(fd) else []:
        for id in files(f"family/{family}"):
            if id in families.get(family, []):
                print(f"rm\t{markers}/family/{family}/{id}\t")
    # shortcut/<id> and shortcut-removal/<id>: settled when the regenerated row gains, or loses, its default
    # shortcut against the committed one.
    def shortcuts(doc):
        return {r["id"]: r.get("defaultShortcut") for r in doc.get("actions") or []
                if isinstance(r, dict) and isinstance(r.get("id"), str)}
    new_keys, old_keys = shortcuts(new_doc), shortcuts(old_doc)
    for id in files("shortcut"):
        if id in new_keys and id in old_keys and new_keys[id] is not None and new_keys[id] != old_keys[id]:
            print(f"rm\t{markers}/shortcut/{id}\t")
    for id in files("shortcut-removal"):
        if id in new_keys and id in old_keys and new_keys[id] is None and old_keys[id] is not None:
            print(f"rm\t{markers}/shortcut-removal/{id}\t")
FIELDS
  )
fi

# 1b. The CI target graph, from the checkout's own generator.
graph=Packages/macOS/CmuxNext/ci-target-graph.json
if [[ -n "$package_dump" ]]; then
  if frozen "$graph"; then
    echo "skipped (frozen): $graph"
  else
    before="$(cksum < "$repo/$graph" 2>/dev/null || true)"
    graph_before="$(mktemp)"
    cp "$repo/$graph" "$graph_before" 2>/dev/null || rm -f "$graph_before"
    graph_status=0
    python3 -I "$repo/scripts/cmux-next/ci-target-graph.py" --dump "$package_dump" >/dev/null || graph_status=$?
    if ((graph_status == 3)); then
      # The dump lacks a target the manifest still declares (it read another manifest): keep the
      # committed graph, never a graph without it (0355502c4020 dropped CmuxNextFeedbackTests).
      echo "left: $graph (the package dump drops a target Package.swift still declares; see the error above)"
    elif ((graph_status != 0)); then
      if [[ -f "$graph_before" ]]; then cp "$graph_before" "$repo/$graph"; else rm -f "$repo/$graph"; fi
      repair_failed "$graph" "ci-target-graph.py exited $graph_status"
    else
      [[ "$before" == "$(cksum < "$repo/$graph")" ]] || echo "fixed: regenerated $graph"
    fi
    rm -f "$graph_before"
  fi
fi

# 1c. (Page strings: build output since #21946, never committed. --strings is
# still accepted, as a no-op, for callers that pass it.)

# 1d. SDK wire layers. (The SDKs' resource API descriptors, whose pasted
# catalog_sha256 went stale on catalog changes, #23191 and #34498, are gone:
# resource-operations-v2.json is the only copy, cmux-tui/scripts/check-sdk-single-source.py.)
# A frozen one is put back as it was and reported.
if (( sdk )); then
  codegen="$repo/cmux-tui/bindings/codegen/generate.py"
  if [[ -f "$codegen" ]] && ! python3 -I "$codegen" --check >/dev/null 2>&1; then
    repair "SDK wire layers" cmux-tui/bindings -- python3 -I "$codegen" --write
    changed="$(git -C "$repo" ls-files --modified --others --exclude-standard -- cmux-tui/bindings)"
    while IFS= read -r rel; do
      [[ -n "$rel" ]] || continue
      if frozen "$rel"; then
        git -C "$repo" checkout --quiet -- "$rel" 2>/dev/null || rm -f "$repo/$rel"
        echo "skipped (frozen): $rel (stale; python3 cmux-tui/bindings/codegen/generate.py --write)"
      else
        echo "fixed: regenerated $rel"
      fi
    done < <(printf '%s\n' "$changed")
  fi
fi

# 1d2. Daemon capability export. The source parser is the same check used by
# cmux-next checks; write mode keeps the base bot from leaving a stale catalog
# after a Swift-only capability change.
if (( capabilities )) && [[ -f "$repo/scripts/cmux-next/check-daemon-capabilities-fresh.py" ]]; then
  before="$(cksum < "$repo/plans/cmux-next/daemon-capabilities.json" 2>/dev/null || true)"
  repair "daemon capability export" plans/cmux-next/daemon-capabilities.json -- \
    python3 -I "$repo/scripts/cmux-next/check-daemon-capabilities-fresh.py" --repo "$repo" --write
  if [[ "$before" != "$(cksum < "$repo/plans/cmux-next/daemon-capabilities.json")" ]]; then
    echo "fixed: regenerated plans/cmux-next/daemon-capabilities.json"
  fi
fi

# 1e. The docs shortcuts copy of the catalog export.
shortcuts=web/data/cmux-shortcuts.generated.json
if (( unverified_exports )); then
  (( docs_shortcuts )) && echo "left: $shortcuts (waits for the action exports; their Mac job did not regenerate them)"
  if (( app_host && !app_host_committed )); then
    echo "left: cmux-tui/crates/cmux-app-host/generated (waits for the action exports; their Mac job did not regenerate them)"
    app_host=0
  fi
  docs_shortcuts=0
fi
if (( docs_shortcuts )) && [[ -f "$repo/web/scripts/export-docs-shortcuts.ts" ]]; then
  before="$(cksum < "$repo/$shortcuts" 2>/dev/null || true)"
  repair "docs shortcuts" "$shortcuts" -- bun web/scripts/export-docs-shortcuts.ts
  if [[ "$before" != "$(cksum < "$repo/$shortcuts")" ]]; then
    if frozen "$shortcuts"; then
      git -C "$repo" checkout --quiet -- "$shortcuts"
      echo "skipped (frozen): $shortcuts (stale; bun web/scripts/export-docs-shortcuts.ts)"
    else
      echo "fixed: regenerated $shortcuts"
    fi
  fi
fi

# 1e1. The cmux-next docs reference pages (web/data/next-docs), from the same
# export and the settings schema (plans/cmux-next/docs-DESIGN.md).
if (( docs_shortcuts )) && [[ -f "$repo/web/scripts/export-next-docs.ts" ]]; then
  repair "docs reference pages" web/data/next-docs -- bun web/scripts/export-next-docs.ts
  changed="$(git -C "$repo" status --porcelain -- web/data/next-docs | cut -c4-)"
  if [[ -n "$changed" ]]; then
    while IFS= read -r rel; do
      if frozen "$rel"; then
        git -C "$repo" checkout --quiet -- "$rel" 2>/dev/null || rm -f "$repo/$rel"
        echo "skipped (frozen): $rel (stale; bun web/scripts/export-next-docs.ts)"
      else
        echo "fixed: regenerated $rel"
      fi
    done < <(printf '%s\n' "$changed")
  fi
fi

# 1e1'. The settings reference follows the settings schema alone, so it is made on every run whose
# settings exports are current, like the defaults snapshot (1e3), and not only with --docs-shortcuts:
# a settings-only change (971deafbe988, #41212) had its schema regenerated by 53139ac8c0cc while
# web/data/next-docs/settings-reference.generated.json stayed stale and web tests went red on
# feat-cmux-next. It reads only the committed (or just copied) schema, so a run is cheap and a
# current reference is left as it is. The run has bun when this run regenerated exports
# (cmux-next-base-autofix.yml's Setup Bun step).
settings_reference=web/data/next-docs/settings-reference.generated.json
if (( !docs_shortcuts && !cargo_only )) && [[ -f "$repo/web/scripts/export-next-docs.ts" && -f "$repo/schemas/settings/settings-schema.json" ]]; then
  if (( unverified_settings )); then
    echo "left: $settings_reference (waits for the settings exports; their Mac job did not regenerate them)"
  elif ! command -v bun >/dev/null 2>&1; then
    echo "left: $settings_reference (no bun on this runner; bun web/scripts/export-next-docs.ts --settings)"
  else
    before="$(cksum < "$repo/$settings_reference" 2>/dev/null || true)"
    repair "settings reference" "$settings_reference" -- bun web/scripts/export-next-docs.ts --settings
    if [[ "$before" != "$(cksum < "$repo/$settings_reference")" ]]; then
      if frozen "$settings_reference"; then
        git -C "$repo" checkout --quiet -- "$settings_reference" 2>/dev/null || rm -f "$repo/$settings_reference"
        echo "skipped (frozen): $settings_reference (stale; bun web/scripts/export-next-docs.ts --settings)"
      else
        echo "fixed: regenerated $settings_reference"
      fi
    fi
  fi
fi

# 1e2. The app-host generated files, from the same export and the operation catalogs.
app_host_gen=cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts
if (( app_host )) && [[ -f "$repo/$app_host_gen" ]]; then
  repair "app-host files" cmux-tui/crates/cmux-app-host/generated cmux-tui/crates/cmux-app-host/schema/merged -- bun "$app_host_gen"
  # generated/ and schema/merged/ (the merged op index and digests the generator's --check also compares):
  # collecting only generated/ dropped schema/merged's rewrite and left app platform red on base (run 46172899166).
  changed="$(git -C "$repo" status --porcelain --untracked-files=all -- cmux-tui/crates/cmux-app-host/generated cmux-tui/crates/cmux-app-host/schema/merged | cut -c4-)"
  if [[ -n "$changed" ]]; then
    while IFS= read -r rel; do
      if frozen "$rel"; then
        git -C "$repo" checkout --quiet -- "$rel" 2>/dev/null || rm -f "$repo/$rel"
        echo "skipped (frozen): $rel (stale; bun $app_host_gen)"
      else
        echo "fixed: regenerated $rel"
      fi
    done < <(printf '%s\n' "$changed")
  fi
  # The copies the app bundles (sync-app-runtime.sh): app platform checks them against generated/,
  # and a regeneration without them left it red on base (f2a158b55281, f7fd559f9).
  app_runtime=Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform
  if [[ -f "$repo/scripts/cmux-next/sync-app-runtime.sh" ]]; then
    repair "bundled app runtime" "$app_runtime" -- scripts/cmux-next/sync-app-runtime.sh
    changed="$(git -C "$repo" status --porcelain --untracked-files=all -- "$app_runtime" | cut -c4-)"
    if [[ -n "$changed" ]]; then
      while IFS= read -r rel; do
        if frozen "$rel"; then
          git -C "$repo" checkout --quiet -- "$rel" 2>/dev/null || rm -f "$repo/$rel"
          echo "skipped (frozen): $rel (stale; scripts/cmux-next/sync-app-runtime.sh)"
        else
          echo "fixed: synced $rel"
        fi
      done < <(printf '%s\n' "$changed")
    fi
  fi
fi

# 1e3. The defaults snapshot, from the action and settings exports
# (scripts/ci/defaults_guard.py snapshot).
defaults_snapshot=schemas/defaults/cmux-next.json
if (( cargo_only )); then
  :
elif (( unverified_exports || unverified_settings )); then
  waits=()
  (( unverified_exports )) && waits+=("action")
  (( unverified_settings )) && waits+=("settings")
  echo "left: $defaults_snapshot (waits for the ${waits[*]} exports; their Mac job did not regenerate them)"
elif [[ -f "$repo/scripts/ci/defaults_guard.py" ]]; then
  before="$(cksum < "$repo/$defaults_snapshot" 2>/dev/null || true)"
  repair "defaults snapshot" "$defaults_snapshot" -- python3 scripts/ci/defaults_guard.py snapshot
  if [[ "$before" != "$(cksum < "$repo/$defaults_snapshot")" ]]; then
    if frozen "$defaults_snapshot"; then
      git -C "$repo" checkout --quiet -- "$defaults_snapshot" 2>/dev/null || rm -f "$repo/$defaults_snapshot"
      echo "skipped (frozen): $defaults_snapshot (stale; python3 scripts/ci/defaults_guard.py snapshot)"
    else
      echo "fixed: regenerated $defaults_snapshot"
    fi
  fi
fi

# 1e4. (The display suite list: derived from the suites' display skip traits wherever it is read
# (scripts/ci/display_suites.py), never committed, so there is nothing to regenerate. A committed copy
# went stale on every pull request that added a display test, since generated_files_guard.py refuses a
# new committed generated file, and on base until this step ran: 8d01c87e13c, #38773, #39410, #41801.)

# 1f. Stale namespace ratchet rows. The update only drops fixed or gone
# entries, never adds one; the lint's other findings are left to their PRs.
ratchet=scripts/lint-namespace-types-ratchet.txt
if (( ratchets )) && [[ -f "$repo/$ratchet" ]]; then
  if frozen "$ratchet"; then
    echo "skipped (frozen): $ratchet"
  else
    before="$(cksum < "$repo/$ratchet")"
    (cd "$repo" && NAMESPACE_RATCHET_UPDATE=1 bash scripts/lint-ios-package-conventions.sh >/dev/null 2>&1) || true
    [[ "$before" == "$(cksum < "$repo/$ratchet")" ]] || echo "fixed: dropped stale rows from $ratchet"
  fi
fi

# 1f'. The namespace lint's safe rewrites (an all-static enum or type becomes a
# struct with an init, as --namespace-fix writes). A pull request into
# feat-cmux-next only warns on them and its namespace autofix may have no write
# token, so one that lands with a new finding turns package-conventions-lint red
# on every later base push (#28989, #28136). The fixer only rewrites reported
# findings, never a baselined or ratcheted type; a frozen file is put back.
# The rewrites never land on the base from the push: base-autofix-land.sh sends them to a pull
# request, whose CI compiles them (8f33d7030473 broke the Release compile by landing one).
if (( ratchets )) && [[ -f "$repo/scripts/lint-ios-package-conventions.sh" ]]; then
  # Swift files an earlier step already changed keep their contents from before the fixer, so a
  # frozen one is put back to them and a rewrite in the rest is still reported.
  before_dir="$(mktemp -d "${TMPDIR:-/tmp}/base-autofix-namespace.XXXXXX")"
  while IFS= read -r path; do
    [[ "$path" == *.swift && -f "$repo/$path" ]] || continue
    mkdir -p "$before_dir/$(dirname "$path")" && cp "$repo/$path" "$before_dir/$path"
  done < <(git -C "$repo" diff --name-only -- 'Packages/*' 'ios/cmux/*')
  (cd "$repo" && bash scripts/lint-ios-package-conventions.sh --namespace-fix >/dev/null 2>&1) || true
  while IFS= read -r path; do
    [[ "$path" == *.swift ]] || continue
    if [[ -f "$before_dir/$path" ]]; then
      cmp -s "$before_dir/$path" "$repo/$path" && continue
      frozen "$path" && cp "$before_dir/$path" "$repo/$path"
    elif frozen "$path"; then
      git -C "$repo" checkout --quiet -- "$path"
    fi
    if frozen "$path"; then
      echo "skipped (frozen): $path (./scripts/lint-ios-package-conventions.sh --namespace-fix)"
    else
      echo "fixed: namespace rewrite in $path"
    fi
  done < <(git -C "$repo" diff --name-only -- 'Packages/*' 'ios/cmux/*')
  rm -rf "$before_dir"
fi

# 1g. The cloud wire clients. The generators need no installed packages.
protocol=backend/packages/protocol
if (( cloud_clients )) && [[ -f "$repo/$protocol/scripts/export-rust-client.ts" ]]; then
  repair "cloud wire clients" clients/ts/cloud cmux-tui/crates/cmux-cloud-wire/src/generated -- \
    bash -c 'cd "$1" && bun scripts/export-client.ts && bun scripts/export-rust-client.ts' _ "$protocol"
  changed="$(git -C "$repo" ls-files --modified --deleted --others --exclude-standard -- clients/ts/cloud cmux-tui/crates/cmux-cloud-wire/src/generated)"
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    if frozen "$rel"; then
      git -C "$repo" checkout --quiet -- "$rel" 2>/dev/null || rm -f "$repo/$rel"
      echo "skipped (frozen): $rel (stale; bun run catalog:client and catalog:rust in $protocol)"
    else
      echo "fixed: regenerated $rel"
    fi
  done < <(printf '%s\n' "$(sort -u < <(printf '%s\n' "$changed"))")
fi

# 1h. Webviews formatting and the inspector page, from the read-only job's patch.
inspector_page=Native/OptChat/optchat-chief/inspector/index.html
if [[ -n "$webviews_patch" && -s "$webviews_patch" ]]; then
  outside="" include=()
  while IFS=$'\t' read -r _ _ rel; do
    if [[ "$rel" == "$inspector_page" ]]; then
      if frozen "$rel"; then
        echo "skipped (frozen): $rel (stale; scripts/cmux-next/build-optchat-inspector-web.sh)"
      else
        include+=("--include=$rel")
      fi
    elif [[ "$rel" != webviews/* || "$rel" == webviews/package.json || "$rel" == webviews/bun.lock || "$rel" == */node_modules/* ]]; then
      outside+="$rel "
    elif frozen "$rel"; then
      echo "skipped (frozen): $rel (unformatted; vp fmt in webviews)"
    else
      include+=("--include=$rel")
    fi
  done < <(git -C "$repo" apply --numstat "$webviews_patch")
  if [[ -n "$outside" ]]; then
    echo "left: the webviews formatting patch reaches $outside; nothing applied (vp fmt in webviews by hand)"
  elif (( ${#include[@]} )); then
    if git -C "$repo" apply "${include[@]}" "$webviews_patch"; then
      for arg in "${include[@]}"; do
        if [[ "${arg#--include=}" == "$inspector_page" ]]; then
          echo "fixed: rebuilt $inspector_page"
        else
          echo "fixed: vp fmt ${arg#--include=}"
        fi
      done
    else
      repair_failed "webviews formatting" "the patch does not apply here"
    fi
  fi
fi

# 2. cmux-tui tree inputs: reported only; a person adds them by hand.
missing=""
(( cargo_only )) || missing="$(python3 -I "$script_dir/../ci/check_cmux_tui_tree_inputs.py" --root "$repo" 2>&1 >/dev/null | grep -E '^(blob|tree) ' || true)"
while IFS= read -r entry; do
  [[ -n "$entry" ]] && echo "left: cmux-tui tree input $entry (add it to scripts/cmux-next/cmux-tui-tree-inputs.txt by hand)"
done < <(printf '%s\n' "$missing")

# 3. The app FFI pin (reported only: Package.swift is frozen).
if (( !cargo_only )) && [[ -f "$repo/Packages/macOS/CmuxNext/Package.swift" && -x "$repo/scripts/cmux-next/check-app-ffi-pin.sh" ]]; then
  if ! (cd "$repo" && scripts/cmux-next/check-app-ffi-pin.sh >/dev/null 2>&1); then
    if frozen Packages/macOS/CmuxNext/Package.swift; then
      echo "skipped (frozen): Packages/macOS/CmuxNext/Package.swift (stale app FFI pin; the app-ffi-repin pull request carries it)"
    else
      echo "left: stale app FFI pin; repin with scripts/cmux-next/repin-app-ffi.sh once its release is published"
    fi
  fi
fi

# 4. Formatting. Each OptChat crate is its own package; plain cargo fmt keeps
# to it (--all would also format its path dependencies).
if (( fmt )) && [[ -f "$repo/cmux-tui/Cargo.toml" ]]; then
  before="$(git -C "$repo" status --porcelain -- cmux-tui)"
  # The it-binary crates' test files are formatted per crate, with that crate's edition.
  # Formatted files are good on their own: what it did before a failure stays.
  repair "cargo fmt in cmux-tui" -- bash -c 'cd cmux-tui && bash "$1"' _ "$script_dir/../ci/cmux-tui-fmt.sh"
  after="$(git -C "$repo" status --porcelain -- cmux-tui)"
  [[ "$before" == "$after" ]] || echo "fixed: cargo fmt in cmux-tui"
fi
if (( fmt )); then
  for manifest in "$repo"/Native/OptChat/*/Cargo.toml; do
    [[ -f "$manifest" ]] || continue
    crate="${manifest%/Cargo.toml}"; crate="${crate#"$repo"/}"
    before="$(git -C "$repo" status --porcelain -- "$crate")"
    # A crate rustfmt cannot parse is reported; it never stops the other repairs.
    if ! (cd "$repo/$crate" && cargo fmt 2>/dev/null); then
      echo "left: cargo fmt failed in $crate (run it there by hand)"
      continue
    fi
    after="$(git -C "$repo" status --porcelain -- "$crate")"
    [[ "$before" == "$after" ]] || echo "fixed: cargo fmt in $crate"
  done
fi

# 5. Cargo locks (scripts/cmux-next/cargo-locks.py): a lock is never frozen, and the fixer writes only Cargo.lock files.
if (( locks )); then
  if command -v cargo >/dev/null 2>&1; then
    python3 -I "$script_dir/cargo-locks.py" fix --repo "$repo" | grep -E '^(fixed|left): ' || true
  else
    echo "left: Cargo locks not checked (no cargo on PATH)"
  fi
fi

# 5c. The daemon ABI surface follows the same SDK schema as the bindings. Run after lock repair,
# using the checker's write mode: it refuses uncovered breaks and invalid compatibility fixtures.
# Keep the incoming bytes on failure, including an earlier repair or an uncommitted edit.
if (( api_compat )) && [[ -f "$repo/cmux-tui/crates/cmux-api-compat/Cargo.toml" ]]; then
  daemon_surface=cmux-tui/spec/api-compat.surface.json
  if frozen "$daemon_surface"; then
    echo "skipped (frozen): $daemon_surface"
  elif ! command -v cargo >/dev/null 2>&1; then
    echo "left: $daemon_surface not refreshed (no cargo on PATH)"
  elif [[ ! -f "$repo/$daemon_surface" ]]; then
    echo "left: $daemon_surface missing (the compatibility baseline must exist before refresh)"
  else
    abi_before="$(mktemp)" abi_log="$(mktemp)"
    cp "$repo/$daemon_surface" "$abi_before"
    if (cd "$repo/cmux-tui" && cargo_step run --locked -p cmux-api-compat --bin api-compat-check -- --write >"$abi_log" 2>&1); then
      if ! cmp -s "$abi_before" "$repo/$daemon_surface"; then
        echo "fixed: refreshed $daemon_surface"
      fi
    else
      cp "$abi_before" "$repo/$daemon_surface"
      echo "left: $daemon_surface not refreshed (api-compat-check refused; check spec/api-compat.json and spec/api-compat-fixtures.json): $(grep -m1 -E 'api-compat-check:|^error' "$abi_log" || tail -n 1 "$abi_log")"
    fi
    rm -f "$abi_before" "$abi_log"
  fi
fi

# 5b. The acpmux protocol IR and its ABI surface, after the locks the test builds with. Both are derived from acpmux's
# protocol registry, and the PR tier skips the check (scripts/ci/affected-jobs.json pull_request_skip), so a change
# that registers a method leaves them stale on feat-cmux-next until someone blesses them by hand: #56240 and #57905
# each added a method on 11-26, and `acpmux protocol IR is current` and `api-compat` stayed red in the post-merge
# batch for every pull request after them. The test writes the surface only when every ABI break has a rule in
# acpmux-abi.compat.json (cmux_api_compat::json_schema::check_files), so an uncovered break is never blessed: when
# the tests still fail, both files are put back and the break is left to a person.
if (( acpmux_ir )) && [[ -f "$repo/cmux-tui/crates/acpmux/Cargo.toml" ]]; then
  acpmux_spec=cmux-tui/crates/acpmux/spec
  acpmux_ir_files=("$acpmux_spec/acpmux-protocol.json" "$acpmux_spec/acpmux-abi.surface.json")
  if ! command -v cargo >/dev/null 2>&1; then
    echo "left: $acpmux_spec not blessed (no cargo on PATH)"
  else
    ir_log="$(mktemp)"
    if (cd "$repo/cmux-tui" && ACPMUX_PROTOCOL_BLESS=1 cargo_step test --locked -p acpmux --lib -- protocol:: >"$ir_log" 2>&1); then
      for rel in "${acpmux_ir_files[@]}"; do
        git -C "$repo" diff --quiet -- "$rel" 2>/dev/null && continue
        if frozen "$rel"; then
          git -C "$repo" checkout --quiet -- "$rel"
          echo "skipped (frozen): $rel (stale; ACPMUX_PROTOCOL_BLESS=1 cargo test -p acpmux --lib -- protocol:: in cmux-tui)"
        else
          echo "fixed: blessed $rel"
        fi
      done
    else
      git -C "$repo" checkout --quiet -- "${acpmux_ir_files[@]}" 2>/dev/null || true
      if ! grep -q 'panicked at' "$ir_log" && ! grep -q '^error: cargo .* ran past its [0-9]*s budget' "$ir_log" \
        && grep -q '^error: could not compile' "$ir_log"; then
        # A test library that never built is not an ABI break, and the one-line report hid why: run 46301641807
        # (2026-11-29) said "could not compile `acpmux` (lib test)" with no rustc error, while its base built
        # clean; the runner had lost contact with GitHub and its rustc was killed. The errors (or the signal)
        # go to the job log, and the report says which it was.
        awk '/^error(\[E[0-9]+\])?: /{show=1} show{print} /^$/{show=0}' "$ir_log" | head -n 200 >&2
        if grep -qE '^error\[E[0-9]+\]' "$ir_log"; then
          echo "left: acpmux lib test does not build, so $acpmux_spec was not blessed (see the job log): $(grep -m1 -E '^error\[E[0-9]+\]' "$ir_log")"
        else
          echo "left: acpmux lib test build stopped with no compile error, so $acpmux_spec was not blessed (killed or starved runner; the next run blesses it): $(grep -m1 -E 'signal: [0-9]+' "$ir_log" || grep -m1 '^error: could not compile' "$ir_log")"
        fi
      else
        echo "left: acpmux protocol tests fail with ACPMUX_PROTOCOL_BLESS=1 (an ABI break needs a rule in $acpmux_spec/acpmux-abi.compat.json first): $(grep -m1 -E 'panicked at|ran past its [0-9]+s budget' "$ir_log" || grep -m1 '^error' "$ir_log" || tail -n 1 "$ir_log")"
      fi
    fi
    rm -f "$ir_log"
  fi
fi

# 5b'. The wire manifests (cmux-tui/spec/wire/*.json, RFD 0048: derived from the code, so the bot writes them), from
# the same registries as the IR: acpmux's protocol and capabilities, cmux-remote-protocol's frames, cmux-transport's
# relay frame. Each protocol's own `manifest_is_current` test writes its file with CMUX_UPDATE_WIRE_MANIFEST=1. Those
# tests run only in the post-merge batch (RFD 0200 tier 3), so a pull request that adds a method or a capability
# leaves its manifest stale: #73930, #74929, d94c509488 and 162b23975c did between 12-04 and 12-06, and the batch's
# acpmux and cmux-remote-protocol manifest tests stayed red until #76146 regenerated them by hand. Writing a manifest
# judges nothing: whether a new name sits behind a new capability stays wire-lockstep's (push tier) on this commit.
wire_dir=cmux-tui/spec/wire
if (( acpmux_ir )) && [[ -d "$repo/$wire_dir" ]]; then
  if ! command -v cargo >/dev/null 2>&1; then
    echo "left: $wire_dir not regenerated (no cargo on PATH)"
  else
    # package, test target (--lib or --test NAME), the test that writes the manifest, the file it writes
    wire_repairs=(
      "acpmux|--test wire_lockstep|manifest_is_current|acpmux.json"
      "cmux-remote-protocol|--lib|wire_lockstep::wire_lockstep_manifest_is_current|cmux-remote.json"
      "cmux-transport|--test wire_lockstep|wire_lockstep_manifest_is_current|relay-frame.json"
    )
    for repair in "${wire_repairs[@]}"; do
      IFS='|' read -r wire_pkg wire_target wire_test wire_file < <(printf '%s\n' "$repair")
      rel="$wire_dir/$wire_file"
      [[ -f "$repo/$rel" && -f "$repo/cmux-tui/crates/$wire_pkg/Cargo.toml" ]] || continue
      wire_log="$(mktemp)"
      # shellcheck disable=SC2086 # wire_target is one or two words
      if (cd "$repo/cmux-tui" && CMUX_UPDATE_WIRE_MANIFEST=1 cargo_step test --locked -p "$wire_pkg" $wire_target -- --exact "$wire_test" >"$wire_log" 2>&1); then
        if ! git -C "$repo" diff --quiet -- "$rel" 2>/dev/null; then
          if frozen "$rel"; then
            git -C "$repo" checkout --quiet -- "$rel"
            echo "skipped (frozen): $rel (stale; CMUX_UPDATE_WIRE_MANIFEST=1 cargo test -p $wire_pkg $wire_target $wire_test in cmux-tui)"
          else
            echo "fixed: regenerated $rel"
          fi
        fi
      else
        git -C "$repo" checkout --quiet -- "$rel" 2>/dev/null || true
        echo "left: $rel not regenerated (CMUX_UPDATE_WIRE_MANIFEST=1 cargo test -p $wire_pkg $wire_target $wire_test failed; see the job log): $(grep -m1 -E 'panicked at|ran past its [0-9]+s budget|^error' "$wire_log" || tail -n 1 "$wire_log")"
      fi
      rm -f "$wire_log"
    done
  fi
fi

# 5b1. The CLI request fixture, from the action export the CLI encodes its requests by. The base autofix regenerates
# that export on a Mac (--generated) and lands it; this repair sees the landed export on the next run's tree, whose
# areas name it. 0ed36ace9d18 regenerated the export after #61161 dropped accounts.connect and accounts.remove, nothing
# rewrote the fixture, and ArgumentActionContractTests and `the_cli_request_fixture_is_what_the_cli_encodes` stayed
# red on feat-cmux-next. The test's writer only reads the export and the CLI's own grammar: no break to judge.
if (( cli_requests )) && [[ -f "$repo/cmux-tui/crates/cmux-tui-lib/Cargo.toml" ]]; then
  cli_requests_file=cmux-tui/spec/fixtures/cli-action-requests.json
  if ! command -v cargo >/dev/null 2>&1; then
    echo "left: $cli_requests_file not rewritten (no cargo on PATH)"
  else
    cli_log="$(mktemp)"
    if (cd "$repo/cmux-tui" && CMUX_UPDATE_CLI_ACTION_REQUESTS=1 cargo_step test --locked -p cmux-tui-lib --lib \
      action_argument_contract::the_cli_request_fixture_is_what_the_cli_encodes >"$cli_log" 2>&1); then
      if ! git -C "$repo" diff --quiet -- "$cli_requests_file"; then
        if frozen "$cli_requests_file"; then
          git -C "$repo" checkout --quiet -- "$cli_requests_file"
          echo "skipped (frozen): $cli_requests_file (stale; CMUX_UPDATE_CLI_ACTION_REQUESTS=1 cargo test -p cmux-tui-lib --lib action_argument_contract in cmux-tui)"
        else
          echo "fixed: regenerated $cli_requests_file"
        fi
      fi
    else
      git -C "$repo" checkout --quiet -- "$cli_requests_file" 2>/dev/null || true
      echo "left: $cli_requests_file not rewritten (the contract test did not run; see the job log): $(grep -m1 -E 'panicked at|^error' "$cli_log" || tail -n 1 "$cli_log")"
    fi
    rm -f "$cli_log"
  fi
fi

# 5b2. The phone's app-level API contract, after the SDK schema (1d) and the acpmux IR (5b) it is built from, and
# hostd's allow lists (cmux-mobile-host). The pull request tier skips rust-workspaces on a head its previous head
# proved (scripts/ci/head_tier.py), so #54186 changed the acpmux protocol, never ran phone_api_contract and left
# phone-api.json stale on feat-cmux-next: every later cmux-next-ios/rust run failed on it until someone regenerated it
# by hand. The test writes the surface only when every break has a rule in phone-api.compat.json
# (cmux_api_compat::json_schema::check_files), so an uncovered break is never written: when the test still fails,
# both files are put back and the break is left to a person. #73277 (the 2026-11-22 iPhone revert) removed the test
# target, so the step is gated on its file, not only the crate: else every run printed "no test target named
# `phone_api_contract`" as a left (base autofix run 48353199152).
# The missing-test case is reported below as a left, so the gate here is the flag only.
if (( phone_api )); then
  phone_api_dir=cmux-next-ios/rust/crates/cmux-mobile-api
  phone_api_files=("$phone_api_dir/phone-api.json" "$phone_api_dir/phone-api.surface.json")
  if [[ ! -f "$repo/cmux-next-ios/rust/crates/cmux-mobile-host/tests/phone_api_contract.rs" ]]; then
    # #73277 put cmux-mobile-host back to 11-22, before this test: asking cargo for it failed the step ("no test
    # target named phone_api_contract", run 48434772571). The repair comes back with the test.
    echo "left: $phone_api_dir/phone-api.json not regenerated (cmux-mobile-host has no phone_api_contract test)"
  elif ! command -v cargo >/dev/null 2>&1; then
    echo "left: $phone_api_dir/phone-api.json not regenerated (no cargo on PATH)"
  else
    phone_log="$(mktemp)"
    if (cd "$repo/cmux-next-ios/rust" && CMUX_UPDATE_PHONE_API=1 cargo_step test --locked -p cmux-mobile-host --test phone_api_contract >"$phone_log" 2>&1); then
      for rel in "${phone_api_files[@]}"; do
        git -C "$repo" diff --quiet -- "$rel" 2>/dev/null && continue
        if frozen "$rel"; then
          git -C "$repo" checkout --quiet -- "$rel"
          echo "skipped (frozen): $rel (stale; CMUX_UPDATE_PHONE_API=1 cargo test -p cmux-mobile-host --test phone_api_contract in cmux-next-ios/rust)"
        else
          echo "fixed: regenerated $rel"
        fi
      done
    else
      git -C "$repo" checkout --quiet -- "${phone_api_files[@]}" 2>/dev/null || true
      echo "left: phone_api_contract fails with CMUX_UPDATE_PHONE_API=1 (a break needs a rule in $phone_api_dir/phone-api.compat.json first): $(grep -m1 -E 'panicked at|^error' "$phone_log" || tail -n 1 "$phone_log")"
    fi
    rm -f "$phone_log"
  fi
fi

# 5c. The published settings keys (schemas/settings/published-keys.txt), after a regenerated settings schema. The
# record only grows: cmux-config's published_keys test fails on a schema row it does not list, and its writer
# (CMUX_PUBLISHED_KEYS_WRITE=1) adds the live rows and keeps every key it had. The base autofix copied a schema with
# new rows in, never the record, and the workflow's schema gate refused the whole repair after its half-hour
# regeneration: on 11-27 from 02:00Z every base tip failed `autofix feat-cmux-next` that way (run 45924857630,
# 11 new keys), as with the 37 keys #59554 recorded by hand. A removed row still fails that test (it needs a
# retired-keys.json entry), and the gate still runs it.
published_keys=schemas/settings/published-keys.txt
if [[ -f "$repo/cmux-tui/crates/cmux-config/tests/published_keys.rs" && -f "$repo/$published_keys" ]] \
  && ! git -C "$repo" diff --quiet HEAD -- schemas/settings/settings-schema.json 2>/dev/null; then
  if (( unverified_settings )); then
    echo "left: $published_keys (waits for the settings exports; their Mac job did not regenerate them)"
  elif ! command -v cargo >/dev/null 2>&1; then
    echo "left: $published_keys not checked (no cargo on PATH)"
  else
    keys_log="$(mktemp)"
    if (cd "$repo/cmux-tui" && CMUX_PUBLISHED_KEYS_WRITE=1 cargo_step test --locked -p cmux-config --test published_keys >"$keys_log" 2>&1); then
      if ! git -C "$repo" diff --quiet -- "$published_keys"; then
        if frozen "$published_keys"; then
          git -C "$repo" checkout --quiet -- "$published_keys"
          echo "skipped (frozen): $published_keys (stale; CMUX_PUBLISHED_KEYS_WRITE=1 cargo test -p cmux-config --test published_keys in cmux-tui)"
        else
          echo "fixed: recorded the regenerated settings schema's new keys in $published_keys"
        fi
      fi
    else
      git -C "$repo" checkout --quiet -- "$published_keys" 2>/dev/null || true
      echo "left: $published_keys not written (the published_keys writer failed): $(grep -m1 -E 'panicked at|^error' "$keys_log" || tail -n 1 "$keys_log")"
    fi
    rm -f "$keys_log"
  fi
fi

# 5a. The iPhone app's uniffi Swift bindings (scripts/ios-ffi-bindings.sh), after the locks it builds with. Every
# base merge that touched the FFI crate used to leave the committed copy one side's or stale, and a person rebuilt
# it by hand on a Linux box and pushed the diff. Leo: "you need to stop acting like "ok let me do that
# now" but fix the underlying problems. always. this goes for everybody".
if (( ios_ffi )) && [[ -f "$repo/scripts/ios-ffi-bindings.sh" ]]; then
  ffi_swift=cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift
  if frozen "$ffi_swift"; then
    echo "skipped (frozen): $ffi_swift (scripts/ios-ffi-bindings.sh)"
  elif ! command -v cargo >/dev/null 2>&1; then
    echo "left: $ffi_swift not regenerated (no cargo on PATH)"
  else
    ffi_log="$(mktemp)"
    if out="$(cargo_repair_step "bindings generation" bash "$repo/scripts/ios-ffi-bindings.sh" 2>"$ffi_log")"; then
      grep '^fixed: ' < <(printf '%s\n' "$out") || true
    else
      echo "left: scripts/ios-ffi-bindings.sh failed: $(tail -n 1 "$ffi_log")"
    fi
    rm -f "$ffi_log"
  fi
fi

# 6. Undeclared pull request jobs (scripts/ci/job_inputs.py fix): a job no router declares is recorded in
# scripts/ci/job-inputs-always.json as running on every pull request, with the paths its steps read, never refused.
# The fixer writes only that file. Leo, 2026-11-21: "we have auto fixers and we have the like proper
# routers ourselves."
if (( job_inputs )) && [[ -f "$script_dir/../ci/job_inputs.py" ]]; then
  if out="$(python3 -I "$script_dir/../ci/job_inputs.py" --root "$repo" fix 2>&1)"; then
    sed -n 's/^added: \(.*\)/fixed: recorded \1 as runs-always in scripts\/ci\/job-inputs-always.json/p; s/^dropped: \(.*\)/fixed: dropped \1 from scripts\/ci\/job-inputs-always.json/p' < <(printf '%s\n' "$out")
  else
    echo "left: job_inputs.py fix failed: $(tail -n 1 < <(printf '%s\n' "$out"))"
  fi
fi
while IFS= read -r name; do repair_failed "$name" "its test is missing"; done < "$missing_tests"
if ((failed)); then exit 3; fi
exit 0
