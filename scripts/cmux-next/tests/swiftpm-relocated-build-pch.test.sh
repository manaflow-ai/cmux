#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Hermetic tests verifying SwiftPM relocated .build sanitization in:
#   1. cmux-next-ios/rust/scripts/build-linux-ffi.sh:
#      - Restored .build from another checkout slot (missing or mismatched .cmux-build-path)
#        purges path-bound outputs (x86_64-unknown-linux-gnu/ModuleCache, *.pch, build.db,
#        debug.yaml) while keeping checkouts, repositories, artifacts, workspace-state.json.
#      - Warm rerun at the same checkout path with unchanged header & Swift version keeps
#        all compiled outputs AND preserves CmuxMobileLinkFFIFFI.h mtime.
#      - Changing the generated CmuxMobileLinkFFIFFI.h header or Swift version at the same
#        checkout path purges stale path/header-bound outputs while keeping checkouts warm.
#   2. .github/workflows/ios-link-ffi-linux.yml:
#      - Prepare R2 SwiftPM dependency cache step strips path-bound build outputs before
#        saving to R2 under v2 keys while keeping checkouts/repositories/artifacts/workspace-state.json.
#   3. .github/workflows/swift-linux-packages.yml:
#      - Sanitize relocated .build caches step purges relocated .build outputs across
#        Packages/**/.build and cmux-next-ios/CmuxMobileKit/.build while preserving warm
#        same-path caches and dependency checkouts.
# Runs on Linux (and skips only the Linux-only build-linux-ffi.sh execution check if non-Linux).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }

mtime_of() {
  python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"
}

# =============================================================================
# 1. cmux-next-ios/rust/scripts/build-linux-ffi.sh
# =============================================================================
if [[ "$(uname -s)" == Linux ]]; then
  fx="$TMP/slot-w19"
  mkdir -p "$fx/cmux-next-ios/rust/scripts" \
           "$fx/cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI" \
           "$fx/cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFIFFILinux" \
           "$fx/bin"
  cp "$ROOT/cmux-next-ios/rust/scripts/build-linux-ffi.sh" "$fx/cmux-next-ios/rust/scripts/"
  printf '// binding v1\n' > "$fx/cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"
  printf '// Package.swift CmuxMobileLinkFFILinuxTests\n' > "$fx/cmux-next-ios/CmuxMobileKit/Package.swift"

  cat > "$fx/bin/cargo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == build ]]; then
  tdir="${CARGO_TARGET_DIR:-$PWD/target}"
  mkdir -p "$tdir/debug"
  : > "$tdir/debug/libcmux_mobile_link_ffi.so"
  : > "$tdir/debug/libcmux_mobile_link_ffi.a"
  exit 0
fi
if [[ "${1:-}" == run ]]; then
  out=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == --out-dir ]]; then out="$2"; shift 2; continue; fi
    shift
  done
  printf '// binding v1\n' > "$out/CmuxMobileLinkFFI.swift"
  printf '/* header %s */\n' "${FAKE_HEADER_VER:-v1}" > "$out/CmuxMobileLinkFFIFFI.h"
  exit 0
fi
exit 1
SH
  cat > "$fx/bin/swift" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == --version ]]; then
  echo "Swift version ${FAKE_SWIFT_VER:-6.2.1} (swift-6.2.1-RELEASE)"
  exit 0
fi
if [[ "${1:-}" == test ]]; then
  pkg=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == --package-path ]]; then pkg="$2"; shift 2; continue; fi
    shift
  done
  # Fail if a stale slot-w8 PCH survived into swift test!
  if [[ -e "$pkg/.build/x86_64-unknown-linux-gnu/debug/stale-w8.pch" ]]; then
    echo "error: PCH was compiled with module cache path '/slot/w8/ModuleCache'" >&2
    exit 1
  fi
  mkdir -p "$pkg/.build/x86_64-unknown-linux-gnu/debug/ModuleCache"
  printf 'compiled-in-w19\n' > "$pkg/.build/x86_64-unknown-linux-gnu/debug/compiled.o"
  exit 0
fi
exit 1
SH
  chmod +x "$fx/bin/cargo" "$fx/bin/swift"

  # Seed a legacy R2 .build cache restored from another slot (w8): has stale PCH, build.db,
  # ModuleCache, AND reusable checkouts/repositories/artifacts/workspace-state.json.
  bdir="$fx/cmux-next-ios/CmuxMobileKit/.build"
  mkdir -p "$bdir/x86_64-unknown-linux-gnu/debug/ModuleCache" \
           "$bdir/checkouts/swift-crypto" \
           "$bdir/repositories" \
           "$bdir/artifacts"
  printf 'stale-pch\n' > "$bdir/x86_64-unknown-linux-gnu/debug/stale-w8.pch"
  printf 'stale-db\n' > "$bdir/build.db"
  printf 'stale-yaml\n' > "$bdir/debug.yaml"
  printf 'keep-checkout\n' > "$bdir/checkouts/swift-crypto/README.md"
  printf '{"version":6}\n' > "$bdir/workspace-state.json"

  # Run 1 (legacy restored cache with no .cmux-build-path): purges stale outputs, keeps checkouts.
  out1="$(env -u CARGO_TARGET_DIR PATH="$fx/bin:$PATH" FAKE_HEADER_VER=v1 FAKE_SWIFT_VER=6.2.1 \
    bash "$fx/cmux-next-ios/rust/scripts/build-linux-ffi.sh" 2>&1)" || fail "run 1 failed" "$out1"
  grep -q "purging path-bound outputs" < <(printf '%s\n' "$out1") || fail "run 1 did not purge relocated legacy cache" "$out1"
  [[ ! -e "$bdir/build.db" && ! -e "$bdir/debug.yaml" ]] || fail "run 1 left stale build.db/debug.yaml"
  [[ -f "$bdir/checkouts/swift-crypto/README.md" && -f "$bdir/workspace-state.json" ]] || fail "run 1 deleted reusable checkouts/workspace-state.json"
  [[ -f "$bdir/x86_64-unknown-linux-gnu/debug/compiled.o" ]] || fail "run 1 did not run swift test"

  # Run 2 (warm same-slot rerun, unchanged header & Swift version): keeps compiled.o AND header mtime!
  hdr="$fx/cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFIFFILinux/CmuxMobileLinkFFIFFI.h"
  touch -t 202001010000 "$hdr" "$bdir/x86_64-unknown-linux-gnu/debug/compiled.o"
  m_hdr="$(mtime_of "$hdr")"
  printf 'keep-me-warm\n' > "$bdir/warm-marker.o"
  out2="$(env -u CARGO_TARGET_DIR PATH="$fx/bin:$PATH" FAKE_HEADER_VER=v1 FAKE_SWIFT_VER=6.2.1 \
    bash "$fx/cmux-next-ios/rust/scripts/build-linux-ffi.sh" 2>&1)" || fail "run 2 (warm) failed" "$out2"
  if grep -q "purging path-bound outputs" < <(printf '%s\n' "$out2"); then
    fail "run 2 unnecessarily purged warm same-slot cache" "$out2"
  fi
  [[ -f "$bdir/warm-marker.o" ]] || fail "run 2 deleted warm compiled output"
  [[ "$(mtime_of "$hdr")" == "$m_hdr" ]] || fail "run 2 rewrote unchanged CmuxMobileLinkFFIFFI.h"

  # Run 3 (generated C header changed on same slot): purges stale outputs, keeps checkouts!
  out3="$(env -u CARGO_TARGET_DIR PATH="$fx/bin:$PATH" FAKE_HEADER_VER=v2 FAKE_SWIFT_VER=6.2.1 \
    bash "$fx/cmux-next-ios/rust/scripts/build-linux-ffi.sh" 2>&1)" || fail "run 3 (header change) failed" "$out3"
  grep -q "purging path-bound outputs" < <(printf '%s\n' "$out3") || fail "run 3 did not purge after header change" "$out3"
  [[ ! -e "$bdir/warm-marker.o" ]] || fail "run 3 kept stale compiled output across header change"
  [[ -f "$bdir/checkouts/swift-crypto/README.md" ]] || fail "run 3 deleted checkouts"

  # Run 4 (relocated cache with w8 .cmux-build-path): purges stale outputs, keeps checkouts!
  printf '/cache/work/elastic/w8/work/cmux/cmux/cmux-next-ios/CmuxMobileKit/.build|old|old\n' > "$bdir/.cmux-build-path"
  printf 'stale-pch\n' > "$bdir/x86_64-unknown-linux-gnu/debug/stale-w8.pch"
  out4="$(env -u CARGO_TARGET_DIR PATH="$fx/bin:$PATH" FAKE_HEADER_VER=v2 FAKE_SWIFT_VER=6.2.1 \
    bash "$fx/cmux-next-ios/rust/scripts/build-linux-ffi.sh" 2>&1)" || fail "run 4 (slot mismatch) failed" "$out4"
  grep -q "purging path-bound outputs" < <(printf '%s\n' "$out4") || fail "run 4 did not purge on slot mismatch" "$out4"
  [[ -f "$bdir/checkouts/swift-crypto/README.md" ]] || fail "run 4 deleted checkouts"
fi

# =============================================================================
# 2. Execute workflow sanitization steps from ios-link-ffi-linux.yml & swift-linux-packages.yml
# =============================================================================
python3 - "$ROOT" "$TMP" <<'PY'
import os, subprocess, sys
from pathlib import Path

root = Path(sys.argv[1])
tmp = Path(sys.argv[2])
try:
    import yaml
except ImportError:
    sys.path.insert(0, str(root / "scripts/ci/_vendor"))
    import yaml

# Verify ios-link-ffi-linux.yml uses v2 SwiftPM cache key and strips path-bound outputs before save.
wf1 = yaml.safe_load((root / ".github/workflows/ios-link-ffi-linux.yml").read_text(encoding="utf-8"))
steps1 = wf1["jobs"]["linkage"]["steps"]
key_step = next(s for s in steps1 if s.get("id") == "r2-cache-key")
assert "ios-link-ffi-swiftpm-v2-" in key_step["run"], "ios-link-ffi-linux.yml missing v2 SwiftPM key"
prep_step = next(s for s in steps1 if s.get("id") == "r2-swiftpm-prep")
ws1 = tmp / "wf1"
b1 = ws1 / "cmux-next-ios/CmuxMobileKit/.build"
(b1 / "x86_64-unknown-linux-gnu/debug/ModuleCache").mkdir(parents=True)
(b1 / "x86_64-unknown-linux-gnu/debug/ModuleCache/a.pcm").write_text("pcm")
(b1 / "build.db").write_text("db")
(b1 / "checkouts/swift-crypto").mkdir(parents=True)
(b1 / "checkouts/swift-crypto/ok").write_text("ok")
(b1 / "workspace-state.json").write_text("{}")
subprocess.run(["bash", "-c", prep_step["run"]], cwd=ws1, check=True)
assert not (b1 / "x86_64-unknown-linux-gnu").exists(), "prep step left arch outputs"
assert not (b1 / "build.db").exists(), "prep step left build.db"
assert (b1 / "checkouts/swift-crypto/ok").is_file(), "prep step deleted checkouts"
assert (b1 / "workspace-state.json").is_file(), "prep step deleted workspace-state.json"

# Verify swift-linux-packages.yml Sanitize relocated .build caches step.
wf2 = yaml.safe_load((root / ".github/workflows/swift-linux-packages.yml").read_text(encoding="utf-8"))
steps2 = next(j["steps"] for j in wf2["jobs"].values() if any(st.get("name") == "Sanitize relocated .build caches" for st in j.get("steps") or []))
san_step = next(s for s in steps2 if s.get("name") == "Sanitize relocated .build caches")
stamp_step = next(s for s in steps2 if s.get("name") == "Stamp .build paths before save")
ws2 = tmp / "wf2"
bin2 = tmp / "wf2-bin"
bin2.mkdir()
(bin2 / "swift").write_text("#!/usr/bin/env bash\necho 'Swift version 6.2.1'\n")
(bin2 / "swift").chmod(0o755)
pkg_b = ws2 / "Packages/Shared/Demo/.build"
(pkg_b / "x86_64-unknown-linux-gnu/debug").mkdir(parents=True)
(pkg_b / "x86_64-unknown-linux-gnu/debug/old.pch").write_text("pch")
(pkg_b / "checkouts/dep").mkdir(parents=True)
(pkg_b / "checkouts/dep/f").write_text("ok")
(pkg_b / ".cmux-build-path").write_text("/cache/work/elastic/w8/work/cmux/cmux/Packages/Shared/Demo/.build|Swift version 6.2.1\n")
env2 = dict(os.environ, PATH=f"{bin2}:{os.environ.get('PATH', '')}")
subprocess.run(["bash", "-c", san_step["run"]], cwd=ws2, env=env2, check=True)
assert not (pkg_b / "x86_64-unknown-linux-gnu").exists(), "sanitize step left relocated pch"
assert (pkg_b / "checkouts/dep/f").is_file(), "sanitize step deleted checkouts"
# Same-path warm rerun preserves new outputs.
(pkg_b / "x86_64-unknown-linux-gnu/debug").mkdir(parents=True)
(pkg_b / "x86_64-unknown-linux-gnu/debug/warm.o").write_text("o")
subprocess.run(["bash", "-c", stamp_step["run"]], cwd=ws2, env=env2, check=True)
subprocess.run(["bash", "-c", san_step["run"]], cwd=ws2, env=env2, check=True)
assert (pkg_b / "x86_64-unknown-linux-gnu/debug/warm.o").is_file(), "same-path rerun purged warm outputs"
print("WORKFLOW STEPS VERIFIED OK")
PY

# =============================================================================
# 3. scripts/cmux-next/stale-pcm-retry-needed.sh recognizes Clang PCH module-cache-path mismatch
# =============================================================================
pch_log="$TMP/pch.log"
printf "error: PCH was compiled with module cache path '/work/w8/pkg/.build/ModuleCache/9F05HIR0BNBV', but the path is currently '/work/w19/pkg/.build/ModuleCache/9F05HIR0BNBV'\n" > "$pch_log"
bash "$ROOT/scripts/cmux-next/stale-pcm-retry-needed.sh" "$pch_log" || fail "stale-pcm-retry-needed.sh missed PCH module cache path error"
printf "Sources/App.swift:1: error: cannot find 'x' in scope\n" > "$pch_log"
if bash "$ROOT/scripts/cmux-next/stale-pcm-retry-needed.sh" "$pch_log"; then
  fail "stale-pcm-retry-needed.sh falsely matched ordinary compile error"
fi

echo "PASS: swiftpm relocated .build PCH sanitization"
