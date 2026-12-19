#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Embeds the pinned, team-signed "cmux Files (dev).app" (files-host-dev.pin.json,
# docs/cmux-files-host.md) at
#   Contents/Library/cmux Files (dev).app
# of a DEV build, where the app finds it (FilesHost) and runs its terminal daemon and acpmux
# under it, so macOS asks for Files and Folders once for every DEV build. Run from the "Embed
# cmux Remote (dev)" phase, before embed-cmux-remote-dev.sh. The bytes are never re-signed: the
# helper's code identity, and so a person's answers, must stay the same across builds.
# Dev only, by construction: it embeds only into a Debug configuration whose bundle id is
# com.cmuxterm.app.debug[.<tag>]. Every other configuration (Release: stable, NIGHTLY, RC, the
# NEXT DEV daily, bench and --release dogfood tags) and every other bundle id (staging included)
# embeds nothing and removes a stale copy; there is no override. tests/test_files_host_dev_only.py.
# No pin file or no asset (no store and no R2 read credentials) embeds nothing with one note line:
# the build then runs as before. A sha256 mismatch or a bad signature fails the build.
# CMUX_NEXT_SKIP_FILES_HOST=1 embeds nothing.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
name="cmux Files (dev).app"
dest="$app/Contents/Library/$name"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/embed-files-host-dev.stamp"
requirement='identifier "com.cmuxterm.files.dev" and anchor apple generic and certificate leaf[subject.OU] = "7WLXT3NR37"'
skip() {
  echo "note: not embedding cmux Files (dev): $1"
  rm -rf "$dest"
  rm -f "$stamp"
  exit 0
}
[[ "${CMUX_NEXT_SKIP_FILES_HOST:-0}" == "1" ]] && skip "CMUX_NEXT_SKIP_FILES_HOST=1"
[[ "${CONFIGURATION:-}" == "Debug" ]] || skip "configuration '${CONFIGURATION:-}' is not Debug (DEV builds only)"
bundle_id="${PRODUCT_BUNDLE_IDENTIFIER:-}"
[[ "$bundle_id" == "com.cmuxterm.app.debug" || "$bundle_id" == com.cmuxterm.app.debug.* ]] ||
  skip "bundle id '$bundle_id' is not a DEV build's (DEV builds only)"
[[ " ${ARCHS:-arm64} " == *" arm64 "* ]] || skip "ARCHS=${ARCHS:-} has no arm64"
pin="$SCRIPT_DIR/files-host-dev.pin.json"
[[ -f "$pin" ]] || skip "no pin file $pin"
zip="$("$SCRIPT_DIR/ensure-signed-pinned-asset.sh" "$pin" --optional)"
[[ -n "$zip" ]] || skip "the pinned cmux Files (dev) is unavailable"
# Read the zip sha256 from its verified cache stamp (0 shasum on warm builds,
# falling back to hashing the zip when no stamp exists) and compute an output
# signature over the embedded bundle so unchanged warm builds skip codesign --verify.
embed_dest_sig() {
  /usr/bin/python3 -I - "$dest" <<'PY'
import hashlib, os, stat, sys
dest = sys.argv[1]
required = [
    os.path.join(dest, "Contents", "Info.plist"),
    os.path.join(dest, "Contents", "_CodeSignature", "CodeResources"),
]
entries = []
for req in required:
    try:
        st = os.lstat(req)
    except OSError:
        sys.exit(0)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(0)
    entries.append((os.path.relpath(req, dest), st.st_size, st.st_mtime_ns))
macos_dir = os.path.join(dest, "Contents", "MacOS")
macos_count = 0
for sub in ("MacOS", "Frameworks"):
    base = os.path.join(dest, "Contents", sub)
    if not os.path.isdir(base):
        continue
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
        dirnames.sort()
        for dn in dirnames:
            if os.path.islink(os.path.join(dirpath, dn)):
                sys.exit(0)
        filenames.sort()
        for fn in filenames:
            fp = os.path.join(dirpath, fn)
            try:
                st = os.lstat(fp)
            except OSError:
                sys.exit(0)
            if not stat.S_ISREG(st.st_mode):
                sys.exit(0)
            if dirpath == macos_dir or dirpath.startswith(macos_dir + os.sep):
                macos_count += 1
            entries.append((os.path.relpath(fp, dest), st.st_size, st.st_mtime_ns))
if macos_count == 0:
    sys.exit(0)
h = hashlib.sha256()
for rel, size, mtime_ns in sorted(entries):
    h.update(f"{rel}\0{size}\0{mtime_ns}\n".encode("utf-8"))
print(h.hexdigest())
PY
}

probe_out="$(
  /usr/bin/python3 -I - "$zip" "$dest" "$stamp" <<'PY'
import hashlib, os, re, stat, sys
zip_path, dest, stamp_path = sys.argv[1], sys.argv[2], sys.argv[3]
want = ""
try:
    zst = os.lstat(zip_path)
    if stat.S_ISREG(zst.st_mode):
        with open(zip_path + ".verified", encoding="utf-8") as vfh:
            parts = vfh.read().strip().split()
            if (
                len(parts) == 3
                and re.fullmatch(r"[0-9a-f]{64}", parts[0])
                and parts[1] == str(zst.st_size)
                and parts[2] == str(zst.st_mtime_ns)
            ):
                want = parts[0]
except OSError:
    pass
if not want:
    h = hashlib.sha256()
    with open(zip_path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    want = h.hexdigest()

def calc_dest_sig():
    required = [
        os.path.join(dest, "Contents", "Info.plist"),
        os.path.join(dest, "Contents", "_CodeSignature", "CodeResources"),
    ]
    entries = []
    for req in required:
        try:
            st = os.lstat(req)
        except OSError:
            return ""
        if not stat.S_ISREG(st.st_mode):
            return ""
        entries.append((os.path.relpath(req, dest), st.st_size, st.st_mtime_ns))
    macos_dir = os.path.join(dest, "Contents", "MacOS")
    macos_count = 0
    for sub in ("MacOS", "Frameworks"):
        base = os.path.join(dest, "Contents", sub)
        if not os.path.isdir(base):
            continue
        for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
            dirnames.sort()
            for dn in dirnames:
                if os.path.islink(os.path.join(dirpath, dn)):
                    return ""
            filenames.sort()
            for fn in filenames:
                fp = os.path.join(dirpath, fn)
                try:
                    st = os.lstat(fp)
                except OSError:
                    return ""
                if not stat.S_ISREG(st.st_mode):
                    return ""
                if dirpath == macos_dir or dirpath.startswith(macos_dir + os.sep):
                    macos_count += 1
                entries.append((os.path.relpath(fp, dest), st.st_size, st.st_mtime_ns))
    if macos_count == 0:
        return ""
    dh = hashlib.sha256()
    for rel, size, mtime_ns in sorted(entries):
        dh.update(f"{rel}\0{size}\0{mtime_ns}\n".encode("utf-8"))
    return dh.hexdigest()

dest_sig = calc_dest_sig()
state = "miss"
try:
    with open(stamp_path, encoding="utf-8") as sfh:
        cur = sfh.read().strip()
    if dest_sig and cur == f"{want} {dest_sig}":
        state = "hit"
    elif cur == want:
        state = "legacy"
except OSError:
    pass
print(want)
print(state)
print(dest_sig)
PY
)"
{
  IFS= read -r want || true
  IFS= read -r warm_state || true
  IFS= read -r warm_sig || true
} < <(printf '%s\n' "$probe_out")
if [[ "$warm_state" == "hit" ]]; then
  echo "note: cmux Files (dev) already embedded ($want)"
  exit 0
elif [[ "$warm_state" == "legacy" ]] && codesign --verify --strict "$dest" 2>/dev/null; then
  if [[ -n "$warm_sig" ]]; then
    mkdir -p "$(dirname "$stamp")"
    printf '%s %s\n' "$want" "$warm_sig" > "$stamp.tmp.$$"
    mv -f "$stamp.tmp.$$" "$stamp"
  fi
  echo "note: cmux Files (dev) already embedded ($want)"
  exit 0
fi
rm -rf "$dest"
mkdir -p "$app/Contents/Library"
ditto -x -k "$zip" "$app/Contents/Library"
[[ -d "$dest" ]] || { echo "error: $zip has no $name" >&2; exit 1; }
# The pin's sha256 already fixes the bytes. On macOS also check the team requirement the launcher
# stages with (cmux-signed-bundle checks it again at run time); the fleet's Linux cross-build
# `codesign` verifies the signature but cannot evaluate a requirement, as for the sibling helpers.
if [[ "$(uname -s)" == Darwin ]]; then
  codesign --verify --strict --deep -R "=$requirement" "$dest" ||
    { rm -rf "$dest"; echo "error: the embedded cmux Files (dev) is not signed as $requirement" >&2; exit 1; }
else
  codesign --verify --strict --deep "$dest" ||
    { rm -rf "$dest"; echo "error: the embedded cmux Files (dev)'s signature does not verify" >&2; exit 1; }
fi
mkdir -p "$(dirname "$stamp")"
new_sig="$(embed_dest_sig)"
if [[ -n "$new_sig" ]]; then
  printf '%s %s\n' "$want" "$new_sig" > "$stamp.tmp.$$"
else
  printf '%s\n' "$want" > "$stamp.tmp.$$"
fi
mv -f "$stamp.tmp.$$" "$stamp"
echo "note: embedded cmux Files (dev) sha256 $want"
