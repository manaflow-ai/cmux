#!/usr/bin/env bash
# Merges the arm64 and x86_64 CEF artifacts (ensure-cef.sh --arch) into one
# universal "Chromium Embedded Framework.framework" for the universal app, and
# prints the merged directory on stdout.
#
#   merge-cef-universal.sh <arm64_dist> <x86_64_dist> <cache_root>
#
# Every file of the framework:
#   - Mach-O in both dists      -> lipo -create of the two
#   - in one dist only          -> copied (arch-named files such as
#                                  v8_context_snapshot.<arch>.bin)
#   - identical in both         -> copied once
#   - property lists that differ only in the Xcode and SDK the arch was
#     built with (DT* keys, BuildMachineOSBuild) -> the arm64 copy
#   - different, not Mach-O     -> the arm64 copy when the name is in
#                                  ALLOWED_DIFFERENT (caches the engine
#                                  rebuilds), otherwise the merge fails
#
# The result, <cache_root>/<arm64 dist name>-universal-<key>, is
# content-addressed by the two artifact checksums and this script's bytes
# (never a path: each fleet step checks out under its own directory), built in
# a private temporary directory and renamed into place, so concurrent builds
# and later checkouts share it. Only the framework and CMUX-ARTIFACT.json are
# in it: the shim is built from each arch's own dist (embed-cef.sh).
#
# Each entry is ~0.67 GiB, so the cache is bounded where it is written: a use
# touches the entry's .merged, and every run then removes the entries past the
# CMUX_CEF_UNIVERSAL_KEEP (default 3) most recently used, and any entry unused
# for 7 days. An entry used in the last hour is never removed (a build copies
# it out within minutes of its use), and removal renames an entry out of its
# name before deleting it, so no build ever sees half of one.
set -euo pipefail

arm="${1:?usage: merge-cef-universal.sh <arm64_dist> <x86_64_dist> <cache_root>}"
x86="${2:?usage: merge-cef-universal.sh <arm64_dist> <x86_64_dist> <cache_root>}"
root="${3:?usage: merge-cef-universal.sh <arm64_dist> <x86_64_dist> <cache_root>}"
FW="Chromium Embedded Framework.framework"
ALLOWED_DIFFERENT="${CMUX_CEF_MERGE_ALLOWED_DIFFERENT:-gpu_shader_cache.bin}"

for dist in "$arm" "$x86"; do
  [[ -d "$dist/$FW" && -f "$dist/.verified" ]] || { echo "error: $dist is not a verified CEF dist" >&2; exit 1; }
done
# Compute cache key, check/touch/prune on hit, or perform APFS-CoW + lipo merge
# on miss in one python3 -I process (1 execve vs 9+ incl. 2 Perl shasum on hit).
exec /usr/bin/python3 -I - "$arm" "$x86" "$root" "$FW" "$ALLOWED_DIFFERENT" "${BASH_SOURCE[0]}" "${CMUX_CEF_UNIVERSAL_KEEP:-3}" <<'PY'
import hashlib
import os
import shutil
import sys
import time

arm, x86, root, fw_name, allowed_str, script_path, keep_str = sys.argv[1:8]
keep = max(1, int(keep_str))
allowed = set(allowed_str.split())

MACHO = {
    b"\xcf\xfa\xed\xfe",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xfe\xed\xfa\xce",
    b"\xca\xfe\xba\xbe",
}
IN_USE, MAX_AGE, STALE_TMP = 3600, 7 * 86400, 86400


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


with open(os.path.join(arm, ".verified"), "rb") as f:
    arm_verified = f.read()
with open(os.path.join(x86, ".verified"), "rb") as f:
    x86_verified = f.read()

kh = hashlib.sha256()
kh.update(arm_verified)
kh.update(b"\n")
kh.update(x86_verified)
kh.update(b"\n")
kh.update(allowed_str.encode("utf-8", "surrogateescape") + b"\n")
kh.update(f"{sha_file(script_path)}  -\n".encode("ascii"))
key = kh.hexdigest()[:16]

arm_base = os.path.basename(os.path.normpath(arm))
final_name = f"{arm_base}-universal-{key}"
final = os.path.join(root, final_name)


def prune() -> None:
    try:
        def age(entry: str):
            for path in (os.path.join(entry, ".merged"), entry):
                try:
                    return time.time() - os.stat(path).st_mtime
                except OSError:
                    pass
            return None

        def remove(name: str) -> None:
            path = os.path.join(root, name)
            gone = os.path.join(root, f".deleting.{name}.{os.getpid()}")
            try:
                os.rename(path, gone)
            except OSError:
                return
            if (age(gone) or 0) < IN_USE:
                try:
                    os.rename(gone, path)
                    return
                except OSError:
                    pass
            shutil.rmtree(gone, ignore_errors=True)

        def alive(pid: str) -> bool:
            try:
                os.kill(int(pid), 0)
            except ProcessLookupError:
                return False
            except (ValueError, OSError):
                return True
            return True

        entries = []
        with os.scandir(root) as it:
            for entry in it:
                name = entry.name
                path = entry.path
                if name.startswith(".merging.") and (age(path) or 0) > STALE_TMP:
                    shutil.rmtree(path, ignore_errors=True)
                elif name.startswith(".deleting.") and not alive(name.rsplit(".", 1)[-1]):
                    shutil.rmtree(path, ignore_errors=True)
                elif not name.startswith(".") and name != final_name and "-universal-" in name and entry.is_dir():
                    entry_age = age(path)
                    if entry_age is not None:
                        entries.append((entry_age, name))
        for index, (entry_age, name) in enumerate(sorted(entries)):
            if entry_age > IN_USE and (index >= keep - 1 or entry_age > MAX_AGE):
                remove(name)
    except Exception:
        pass


merged_marker = os.path.join(final, ".merged")
if os.path.isfile(merged_marker):
    try:
        os.utime(merged_marker, None)
    except OSError:
        pass
    prune()
    print(final)
    sys.exit(0)

import ctypes
import ctypes.util
import filecmp
import plistlib
import subprocess
import tempfile

os.makedirs(root, exist_ok=True)
tmp = tempfile.mkdtemp(prefix=".merging.", dir=root)

_clonefile = None
if sys.platform == "darwin":
    try:
        _libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
        _cf = _libc.clonefile
        _cf.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32)
        _cf.restype = ctypes.c_int
        _clonefile = _cf
    except (OSError, AttributeError):
        _clonefile = None

CLONE_NOFOLLOW = 0x0001


def macho(path: str) -> bool:
    with open(path, "rb") as handle:
        return handle.read(4) in MACHO


def same_plist(a: str, x: str) -> bool:
    if not a.endswith(".plist"):
        return False
    try:
        with open(a, "rb") as fa, open(x, "rb") as fx:
            pa, px = plistlib.load(fa), plistlib.load(fx)
    except Exception:
        return False

    def strip(p):
        return {k: v for k, v in p.items() if not (k.startswith("DT") or k == "BuildMachineOSBuild")}

    return isinstance(pa, dict) and isinstance(px, dict) and strip(pa) == strip(px)


def scan_files(base: str) -> set[str]:
    found: set[str] = set()
    stack = [("", base)]
    while stack:
        rel_dir, cur_dir = stack.pop()
        with os.scandir(cur_dir) as it:
            for entry in it:
                rel = f"{rel_dir}/{entry.name}" if rel_dir else entry.name
                if entry.is_dir(follow_symlinks=False):
                    stack.append((rel, entry.path))
                else:
                    found.add(rel)
    return found


def copy_cow(source: str, target: str) -> None:
    os.makedirs(os.path.dirname(target), exist_ok=True)
    if _clonefile is not None and _clonefile(os.fsencode(source), os.fsencode(target), CLONE_NOFOLLOW) == 0:
        return
    shutil.copy2(source, target, follow_symlinks=False)


try:
    print(f"==> merging CEF arm64 + x86_64 into {final}", file=sys.stderr)
    arm_fw = os.path.join(arm, fw_name)
    x86_fw = os.path.join(x86, fw_name)
    out_fw = os.path.join(tmp, fw_name)

    arm_files, x86_files = scan_files(arm_fw), scan_files(x86_fw)
    errors: list[str] = []
    merged = 0
    for rel in sorted(arm_files | x86_files):
        target = os.path.join(out_fw, rel)
        a, x = os.path.join(arm_fw, rel), os.path.join(x86_fw, rel)
        if rel not in x86_files or rel not in arm_files:
            copy_cow(a if rel in arm_files else x, target)
        elif os.path.islink(a) or os.path.islink(x):
            if not (os.path.islink(a) and os.path.islink(x) and os.readlink(a) == os.readlink(x)):
                errors.append(f"symlink differs: {rel}")
            copy_cow(a, target)
        elif macho(a) and macho(x):
            os.makedirs(os.path.dirname(target), exist_ok=True)
            subprocess.run(["lipo", "-create", a, x, "-output", target], check=True)
            shutil.copymode(a, target)
            merged += 1
        elif filecmp.cmp(a, x, shallow=False) or same_plist(a, x):
            copy_cow(a, target)
        elif os.path.basename(rel) in allowed:
            print(f"note: {rel} differs between arches; keeping the arm64 copy", file=sys.stderr)
            copy_cow(a, target)
        else:
            errors.append(f"differs and is not Mach-O: {rel}")
    if errors:
        print("error: cannot merge the CEF arches:\n  " + "\n  ".join(errors), file=sys.stderr)
        sys.exit(1)
    print(f"==> lipo-merged {merged} Mach-O files", file=sys.stderr)

    artifact_json = os.path.join(arm, "CMUX-ARTIFACT.json")
    if os.path.isfile(artifact_json):
        copy_cow(artifact_json, os.path.join(tmp, "CMUX-ARTIFACT.json"))

    arm_line = arm_verified.decode("utf-8", "surrogateescape").rstrip("\n")
    x86_line = x86_verified.decode("utf-8", "surrogateescape").rstrip("\n")
    with open(os.path.join(tmp, ".merged"), "w", encoding="utf-8", errors="surrogateescape") as mf:
        mf.write(f"{arm_line}\n{x86_line}\n")

    try:
        os.rename(tmp, final)
        tmp = ""
    except OSError:
        if not os.path.isfile(merged_marker):
            print(f"error: {final} exists but is incomplete", file=sys.stderr)
            sys.exit(1)
finally:
    if tmp and os.path.exists(tmp):
        shutil.rmtree(tmp, ignore_errors=True)

try:
    os.utime(merged_marker, None)
except OSError:
    pass
prune()
print(final)
PY
