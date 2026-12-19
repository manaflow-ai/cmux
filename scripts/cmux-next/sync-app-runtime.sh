#!/usr/bin/env bash
# Copies the app platform files the Swift module CmuxNextApps still needs
# from their owners into Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform:
#   first-party-apps/<name>/{cmux-app.v2.json (else cmux-app.json),dist/,assets/,catalog/} -> first-party/<name>/
#     (only apps with a BUNDLED marker: whole packages, because the App points the
#     local daemon's app supervisor at this directory as CMUX_APPS_FIRST_PARTY_DIR;
#     they are installed for everyone and hideable)
#   samples/apps/<name>/{cmux-app.json,assets/}              -> samples/<name>/ (demo transport and
#     store icons; a sample with a NOT_BUNDLED file stays out)
# and, as build output (gitignored, never committed; Leo, 2026-10-21: "don't commit generatable
# files"), the App Store packages the App hands its daemon as CMUX_APPS_DIRS, in store/:
#   samples/apps/<name>/{cmux-app.v2.json,dist/,assets/,catalog/} -> store/<name>/ (apps with a STORE
#     marker: the App Store examples)
#   first-party-apps/<name>/{manifest v2,dist/,assets/,catalog/,screenshots/} -> store/<name>/ (a STORE
#     marker and no BUNDLED one: first-party store apps such as the widgets, listed, never installed by default)
# Every app build path writes store/ before it compiles: scripts/cmux-next/build-web-bundles.sh runs
# `--store` (dev reloads, CI, nightly and release builds), its `--verify` (the Xcode build phase) runs
# `--store --check`, and scripts/cmux-next/check-app-bundle.sh fails a built app that lacks a package.
# The app supervisor in the daemon runs apps and validates manifests (step 3),
# so the client bundles no runtime, schema, fixtures or sample code.
# The app platform lead owns the sources (plans/cmux-next/app-platform.md); never edit the copies.
#   (no flag)        write every copy, store/ included
#   --check          exit 1 when a committed copy differs from its source (store/ is not looked at)
#   --store          write store/ only
#   --store --check  exit 1 when store/ is missing or differs from its sources
# CMUX_APP_SAMPLES_DIR and CMUX_APP_FIRST_PARTY_DIR override the source
# directories, CMUX_APP_PLATFORM_DIR the destination (tests).
# Usage: scripts/cmux-next/sync-app-runtime.sh [--store] [--check]
set -euo pipefail
# From the script's own place, not the working directory: the Xcode build phase runs it too.
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
samples="${CMUX_APP_SAMPLES_DIR:-$root/samples/apps}"
first_party="${CMUX_APP_FIRST_PARTY_DIR:-$root/first-party-apps}"
dest="${CMUX_APP_PLATFORM_DIR:-$root/Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform}"
mode="sync"
scope="all"
for arg in "$@"; do
  case "$arg" in
    --check) mode="check" ;;
    --store) scope="store" ;;
    *) echo "usage: $0 [--store] [--check]" >&2; exit 2 ;;
  esac
done

# Fast-path for --store --check (every Xcode "Verify web bundles" phase) and unsigned --store
# (every warm build-web-bundles.sh reload): compare source trees directly against $dest/store in
# one Python pass without creating a temp dir, cp -R copying all packages, or spawning diff/python
# per app. Falls through to the full stage + write path whenever store/ needs updating or signing.
if [[ "$scope" == "store" && ( "$mode" == "check" || -z "${CMUX_STORE_SIGNING_KEY_FILE:-}" ) ]]; then
  store_fast_rc=0
  python3 -I - "$mode" "$samples" "$first_party" "$dest/store" <<'PYSTORE' || store_fast_rc=$?
import json
import os
import sys
from pathlib import Path

mode, samples_dir, first_party_dir, dest_store_arg = sys.argv[1:5]
samples = Path(samples_dir)
first_party = Path(first_party_dir)
dest_store = Path(dest_store_arg)

expected_dirs = set()
expected_files = {}
seen_apps = set()

def collect_tree(src_root: Path, dst_prefix: str) -> bool:
    expected_dirs.add(dst_prefix)
    for cur, dirs, files in os.walk(src_root, followlinks=False):
        cur_path = Path(cur)
        rel_cur = cur_path.relative_to(src_root).as_posix()
        base_rel = dst_prefix if rel_cur == "." else f"{dst_prefix}/{rel_cur}"
        for d in dirs:
            dp = cur_path / d
            if dp.is_symlink():
                return False
            expected_dirs.add(f"{base_rel}/{d}")
        for f in files:
            fp = cur_path / f
            if fp.is_symlink() or not fp.is_file():
                return False
            expected_files[f"{base_rel}/{f}"] = fp
    return True

if samples.is_dir():
    for entry in sorted(samples.iterdir(), key=lambda x: x.name):
        if entry.name.startswith(".") or not entry.is_dir():
            continue
        if not ((entry / "STORE").is_file() and (entry / "cmux-app.v2.json").is_file()):
            continue
        name = entry.name
        seen_apps.add(name)
        expected_dirs.add(name)
        mf = entry / "cmux-app.v2.json"
        if mf.is_symlink():
            sys.exit(10)
        expected_files[f"{name}/cmux-app.v2.json"] = mf
        for part in ("dist", "assets", "catalog"):
            pdir = entry / part
            if pdir.is_dir():
                if pdir.is_symlink() or not collect_tree(pdir, f"{name}/{part}"):
                    sys.exit(10)

if first_party.is_dir():
    for entry in sorted(first_party.iterdir(), key=lambda x: x.name):
        if entry.name.startswith(".") or not entry.is_dir():
            continue
        if not ((entry / "STORE").is_file() and not (entry / "BUNDLED").is_file()):
            continue
        name = entry.name
        if name in seen_apps:
            print(f"sync-app-runtime: first-party-apps/{name} and samples/apps/{name} are both App Store packages named {name}", file=sys.stderr)
            sys.exit(2)
        seen_apps.add(name)
        expected_dirs.add(name)
        mf_v2 = entry / "cmux-app.v2.json"
        mf_v1 = entry / "cmux-app.json"
        if mf_v2.is_file():
            mf = mf_v2
        elif mf_v1.is_file():
            try:
                with mf_v1.open(encoding="utf-8") as fh:
                    doc = json.load(fh)
            except (OSError, ValueError):
                doc = None
            if not (isinstance(doc, dict) and type(doc.get("manifestVersion")) is int and doc["manifestVersion"] == 2):
                print(f"sync-app-runtime: {entry}/ has a STORE marker but no manifest v2", file=sys.stderr)
                sys.exit(2)
            mf = mf_v1
        else:
            print(f"sync-app-runtime: {entry}/ has a STORE marker but no manifest v2", file=sys.stderr)
            sys.exit(2)
        if mf.is_symlink():
            sys.exit(10)
        expected_files[f"{name}/cmux-app.v2.json"] = mf
        for part in ("dist", "assets", "catalog", "screenshots"):
            pdir = entry / part
            if pdir.is_dir():
                if pdir.is_symlink() or not collect_tree(pdir, f"{name}/{part}"):
                    sys.exit(10)

if not dest_store.is_dir() or dest_store.is_symlink():
    if mode == "check":
        print(f"sync-app-runtime: {dest_store} is missing", file=sys.stderr)
    sys.exit(10)

actual_dirs = set()
actual_files = {}
for cur, dirs, files in os.walk(dest_store, followlinks=False):
    cur_path = Path(cur)
    rel_cur = cur_path.relative_to(dest_store).as_posix()
    for d in dirs:
        dp = cur_path / d
        if dp.is_symlink():
            sys.exit(10)
        rel = d if rel_cur == "." else f"{rel_cur}/{d}"
        actual_dirs.add(rel)
    for f in files:
        if mode == "check" and f == "STORE.sig":
            continue
        fp = cur_path / f
        if fp.is_symlink() or not fp.is_file():
            sys.exit(10)
        rel = f if rel_cur == "." else f"{rel_cur}/{f}"
        actual_files[rel] = fp

if actual_dirs != expected_dirs or set(actual_files.keys()) != set(expected_files.keys()):
    sys.exit(10)

for rel, src_path in expected_files.items():
    dst_path = actual_files[rel]
    try:
        if src_path.stat().st_size != dst_path.stat().st_size:
            sys.exit(10)
        if src_path.read_bytes() != dst_path.read_bytes():
            sys.exit(10)
    except OSError:
        sys.exit(10)

sys.exit(0)
PYSTORE
  if [[ "$store_fast_rc" -eq 0 ]]; then
    if [[ "$mode" == "check" ]]; then
      echo "sync-app-runtime: store packages up to date"
    else
      echo "sync-app-runtime: store packages unchanged"
    fi
    exit 0
  elif [[ "$store_fast_rc" -eq 2 ]]; then
    exit 1
  elif [[ "$mode" == "check" ]]; then
    echo "sync-app-runtime: the App Store packages (AppPlatform/store) are missing or stale; run scripts/cmux-next/sync-app-runtime.sh --store" >&2
    exit 1
  fi
fi

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

copy() { # source relative-destination
  local from="$1" to="$stage/$2"
  [[ -e "$from" ]] || { echo "sync-app-runtime: missing $from" >&2; exit 1; }
  mkdir -p "$(dirname "$to")"
  cp -R "$from" "$to"
}

# The committed copies: the sample manifests and the BUNDLED first-party apps. The scope tables
# (generated/scopes.json, schema/v2/scope-classes.json) are not copied: the daemon compiles them in
# (cmux-pane-protocol scope_class.rs, cmux-extension-sdk build.rs) and nothing in the app read the copies, so
# a scope change rides the daemon's hot apply instead of needing a new app.
stage_committed() {
  local app name
  mkdir -p "$stage/samples"
  if [[ -d "$samples" ]]; then
    for app in "$samples"/*/; do
      name="$(basename "$app")"
      [[ -f "$app/cmux-app.json" ]] || continue
      [[ -f "$app/NOT_BUNDLED" ]] && continue
      copy "$app/cmux-app.json" "samples/$name/cmux-app.json"
      [[ -d "$app/assets" ]] && copy "$app/assets" "samples/$name/assets"
    done
  fi
  mkdir -p "$stage/first-party"
  if [[ -d "$first_party" ]]; then
    for app in "$first_party"/*/; do
      name="$(basename "$app")"
      [[ -f "$app/BUNDLED" ]] || continue
      [[ -f "$app/cmux-app.json" || -f "$app/cmux-app.v2.json" ]] || continue
      # The supervisor reads the v2 manifest in its first-party directory; the v1 file goes only without one.
      if [[ -f "$app/cmux-app.v2.json" ]]; then
        copy "$app/cmux-app.v2.json" "first-party/$name/cmux-app.v2.json"
      else
        copy "$app/cmux-app.json" "first-party/$name/cmux-app.json"
      fi
      [[ -d "$app/dist" ]] && copy "$app/dist" "first-party/$name/dist"
      [[ -d "$app/assets" ]] && copy "$app/assets" "first-party/$name/assets"
      [[ -d "$app/catalog" ]] && copy "$app/catalog" "first-party/$name/catalog"
    done
  fi
  # Empty directories do not survive git; keep a marker in each.
  find "$stage" -type d -empty -exec touch {}/.keep \;
}

# The App Store packages (build output): whole packages, because the App hands this folder to its
# daemon as CMUX_APPS_DIRS; they list as apps the person installs, never installed by default.
stage_store() {
  local app name
  mkdir -p "$stage/store"
  # App Store examples (samples/apps/<name> with a STORE marker).
  if [[ -d "$samples" ]]; then
    for app in "$samples"/*/; do
      name="$(basename "$app")"
      [[ -f "$app/STORE" && -f "$app/cmux-app.v2.json" ]] || continue
      copy "$app/cmux-app.v2.json" "store/$name/cmux-app.v2.json"
      for part in dist assets catalog; do
        [[ -d "$app/$part" ]] && copy "$app/$part" "store/$name/$part"
      done
    done
  fi
  # First-party store apps (first-party-apps/<name> with a STORE marker and no BUNDLED one, such as the
  # widgets): listed in the App Store and installed with one click, never by default. Their manifest
  # v2 is cmux-app.v2.json, else a cmux-app.json with manifestVersion 2 (what `cmux ext dev` reads).
  if [[ -d "$first_party" ]]; then
    for app in "$first_party"/*/; do
      name="$(basename "$app")"
      [[ -f "$app/STORE" && ! -f "$app/BUNDLED" ]] || continue
      if [[ -e "$stage/store/$name" ]]; then
        echo "sync-app-runtime: first-party-apps/$name and samples/apps/$name are both App Store packages named $name" >&2
        exit 1
      fi
      if [[ -f "$app/cmux-app.v2.json" ]]; then
        copy "$app/cmux-app.v2.json" "store/$name/cmux-app.v2.json"
      elif [[ -f "$app/cmux-app.json" ]] && python3 -I -c 'import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(1)
sys.exit(0 if isinstance(doc, dict) and type(doc.get("manifestVersion")) is int and doc["manifestVersion"] == 2 else 1)' "$app/cmux-app.json"; then
        copy "$app/cmux-app.json" "store/$name/cmux-app.v2.json"
      else
        echo "sync-app-runtime: $app has a STORE marker but no manifest v2" >&2
        exit 1
      fi
      for part in dist assets catalog screenshots; do
        [[ -d "$app/$part" ]] && copy "$app/$part" "store/$name/$part"
      done
    done
  fi
  return 0 # the last `[[ -d ]] &&` above may be false: not a failure under set -e
}

# same A B [SKIP]: A and B hold the same files, apart from the top-level entry SKIP.
same() {
  local a="$1" b="$2" skip="${3:-}" name ok=0
  [[ -d "$b" ]] || { echo "sync-app-runtime: $b is missing" >&2; return 1; }
  while IFS= read -r name; do
    [[ -n "$name" && "$name" != "$skip" ]] || continue
    if ! diff -r -x STORE.sig "$a/$name" "$b/$name" >/dev/null 2>&1; then
      diff -rq -x STORE.sig "$a/$name" "$b/$name" >&2 || true
      ok=1
    fi
  done < <({ ls -A "$a"; ls -A "$b"; } | sort -u)
  return "$ok"
}

if [[ "$scope" == "all" ]]; then
  stage_committed
fi
stage_store
# cmux's own store packages get STORE.sig (store-package-sign.py) when the build holds the store key
# (CMUX_STORE_SIGNING_KEY_FILE, CI secret CMUX_STORE_SIGNING_KEY); unsigned ones list as Unverified.
# --check never signs, and `same` leaves STORE.sig out of its comparison.
if [[ "$mode" != "check" && -n "${CMUX_STORE_SIGNING_KEY_FILE:-}" ]]; then
  for app in "$stage/store"/*/; do
    [[ -d "$app" ]] || continue
    python3 "$root/scripts/cmux-next/store-package-sign.py" --key "$CMUX_STORE_SIGNING_KEY_FILE" "$app"
  done
fi

if [[ "$mode" == "check" && "$scope" == "store" ]]; then
  if ! same "$stage/store" "$dest/store"; then
    echo "sync-app-runtime: the App Store packages (AppPlatform/store) are missing or stale; run scripts/cmux-next/sync-app-runtime.sh --store" >&2
    exit 1
  fi
  echo "sync-app-runtime: store packages up to date"
  exit 0
fi
if [[ "$mode" == "check" ]]; then
  # store/ is build output: whatever a build left there is not compared with git's copies.
  if ! same "$stage" "$dest" store 2>/dev/null; then
    # Name each copy by the source a person edits: a change made only in the copy (cmux#69333's
    # cloud.machine.place) is overwritten by the next sync, and base autofix runs that sync on its own.
    echo "sync-app-runtime: a committed copy in CmuxNextApps/Resources/AppPlatform differs from its source:" >&2
    rel_dest="${dest#"$root"/}"
    { diff -rq -x STORE.sig -x store "$stage" "$dest" 2>/dev/null || true; } | while IFS= read -r line; do
      case "$line" in
        "Files $stage/"*) rel="${line#"Files $stage/"}"; rel="${rel%% and *}" ;;
        "Only in $stage"*) rel="${line#"Only in $stage"}"; rel="${rel#/}"; rel="${rel/: //}"; rel="${rel#/}" ;;
        "Only in $dest"*) rel="${line#"Only in $dest"}"; rel="${rel#/}"; rel="${rel/: //}"; rel="${rel#/}"
          echo "  $rel_dest/$rel has no source (a copy only; remove it, or add it under its source)" >&2; continue ;;
        *) echo "  $line" >&2; continue ;;
      esac
      case "$rel" in
        first-party/*) src="first-party-apps/${rel#first-party/}" ;;
        samples/*) src="samples/apps/${rel#samples/}" ;;
        *) src="$rel" ;;
      esac
      echo "  $rel_dest/$rel: edit the source $src, never the copy" >&2
    done
    echo "sync-app-runtime: then run scripts/cmux-next/sync-app-runtime.sh to rewrite the copies" >&2
    exit 1
  fi
  echo "sync-app-runtime: up to date"
  exit 0
fi
if [[ "$scope" == "store" ]]; then
  # Unchanged packages (STORE.sig included) are left as they are: a rewrite gives store/ new
  # mtimes, and Xcode then re-plans the CmuxNext package and recopies every resource bundle.
  if [[ -d "$dest/store" ]] && diff -rq "$stage/store" "$dest/store" >/dev/null 2>&1; then
    echo "sync-app-runtime: store packages unchanged"
    exit 0
  fi
  mkdir -p "$dest"
  rm -rf "$dest/store"
  cp -R "$stage/store" "$dest/store"
  echo "sync-app-runtime: wrote $dest/store"
  exit 0
fi
rm -rf "$dest"
mkdir -p "$(dirname "$dest")"
cp -R "$stage" "$dest"
echo "sync-app-runtime: wrote $dest"
