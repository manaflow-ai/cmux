#!/usr/bin/env bash
# Reuse the Android half of the Swift + Kotlin CI build when its Rust inputs match.
# GitHub retains Actions artifacts for seven days. A source build is always valid.
set -euo pipefail

cd "$(dirname "$0")/../.."
source_sha=be6e10eb0d5fd97319d097aa660f6082d4ab7832
# https://github.com/manaflow-ai/cmux/actions/runs/49747216956
artifact=16975183351
digest=81ff650116aa08be1746ca62b3816fa1013368e01888191ef2f676634342bee7
out="${CMUX_ANDROID_FFI_OUT:-$PWD/cmux-next-android/.generated/ffi}"

unavailable() {
  echo "$1. Run cmux-next-android/scripts/build-shared-ffi.sh on an Android build host." >&2
  exit 1
}

# Use the Apple pin checker's dependency walk, including any new path dependency.
inputs=(cmux-tui/Cargo.toml cmux-tui/Cargo.lock)
paths=$(scripts/cmux-next/check-mobile-ffi-pin.sh --list-inputs)
while IFS= read -r path; do inputs+=("$path"); done <<< "$paths"
git cat-file -e "$source_sha^{commit}" 2>/dev/null ||
  unavailable "The artifact's source commit is missing from this checkout"
git diff --quiet "$source_sha" -- "${inputs[@]}" ||
  unavailable "The checkout differs from the artifact's shared Rust sources"
untracked=$(git ls-files --others --exclude-standard -- "${inputs[@]}")
[[ -z "$untracked" ]] || unavailable "Untracked files in the shared Rust sources"

mkdir -p "$out"
archive="$out/$digest.zip"
if [[ ! -f "$archive" ]]; then
  part=$(mktemp "$out/artifact.XXXXXX")
  trap 'unlink "$part"' EXIT
  # A redirect failure can include a temporary signed URL on stderr.
  gh api "repos/manaflow-ai/cmux/actions/artifacts/$artifact/zip" > "$part" 2>/dev/null ||
    unavailable "The Android artifact is inaccessible or expired"
  mv "$part" "$archive"
  trap - EXIT
fi

# Check the pinned digest before extracting anything. Keep the other mobile
# library and any build receipts outside the three destination files intact.
python3 -I - "$archive" "$digest" "$out" <<'PY'
import hashlib
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

archive = Path(sys.argv[1])
if hashlib.sha256(archive.read_bytes()).hexdigest() != sys.argv[2]:
    raise SystemExit(f"Checksum mismatch for {archive}. Discard this cache entry before retrying.")
out = Path(sys.argv[3])
kotlin = "com/cmuxterm/mobile/ffi/cmux_mobile_ffi.kt"
files = {f"uniffi-kotlin/{kotlin}": f"kotlin/{kotlin}"}
for abi in ("arm64-v8a", "x86_64"):
    lib = f"{abi}/libcmux_mobile_ffi.so"
    files[f"jniLibs/{lib}"] = f"jni/{lib}"

with ZipFile(archive) as source, TemporaryDirectory(dir=out) as tmp:
    for member, dest in files.items():
        path = out / dest
        path.parent.mkdir(parents=True, exist_ok=True)
        staged = Path(tmp) / member.replace("/", "-")
        staged.write_bytes(source.read(member))
        staged.replace(path)
        print(path)
PY
