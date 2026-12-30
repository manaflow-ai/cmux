#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
script="$repo_root/scripts/cmux-next/swift-isolation-typecheck.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

init_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config user.name test
  git -C "$dir" config user.email test@example.com
}

make_fake_swift() {
  local bin_dir="$1" body="$2"
  mkdir -p "$bin_dir"
  cat > "$bin_dir/swift" <<SWIFT_EOF
#!/usr/bin/env bash
cat >/dev/null
echo "\$*" >> "\$FAKE_CALLS"
$body
SWIFT_EOF
  chmod +x "$bin_dir/swift"
}

# 1. Warm umbrella fails in shared dep Core -> fails fast in 1 swift build (no fallback to A, B),
#    while unrelated error in Sources/Unrelated.swift still falls back to A, B.
t1="$tmp/t1"
init_repo "$t1"
pkg="$t1/Packages/macOS/Demo"
mkdir -p "$pkg/Sources/Core" "$pkg/Sources/A" "$pkg/Sources/B" "$pkg/Sources/App"
touch "$pkg/Package.swift" "$pkg/Sources/Core/Core.swift" "$pkg/Sources/A/A.swift" "$pkg/Sources/B/B.swift" "$pkg/Sources/App/App.swift"
cat > "$pkg/ci-target-graph.json" <<'JSON'
{
  "targets": {
    "Core": {"kind": "regular", "targets": []},
    "A": {"kind": "regular", "targets": ["Core"]},
    "B": {"kind": "regular", "targets": ["Core"]},
    "App": {"kind": "regular", "targets": ["A", "B"]}
  }
}
JSON
git -C "$t1" add .
git -C "$t1" commit -q -m "base"
base1="$(git -C "$t1" rev-parse HEAD)"
echo "// edit A" > "$pkg/Sources/A/A.swift"
echo "// edit B" > "$pkg/Sources/B/B.swift"
git -C "$t1" add .
git -C "$t1" commit -q -m "touch A and B"
mkdir -p "$pkg/.build/out/Products/Debug/App.swiftmodule"
echo "$base1" > "$pkg/.build/.cmux-ci-built-ref"

make_fake_swift "$t1/bin" '
case "$*" in
  *"--target App"*)
    echo "Packages/macOS/Demo/Sources/Core/Core.swift:12:5: error: actor isolation violation" >&2
    exit 1
    ;;
esac
exit 0
'
calls1="$t1/calls1"
set +e
out1="$(cd "$t1" && PATH="$t1/bin:$PATH" FAKE_CALLS="$calls1" CMUX_MAC_ROOT="$t1" bash "$script" "$base1" 2>&1)"
rc1=$?
set -e
[ "$rc1" -ne 0 ] || { echo "FAIL t1a: expected failure, got 0"; echo "$out1"; exit 1; }
[ "$(wc -l < "$calls1")" -eq 1 ] || { echo "FAIL t1a: expected 1 swift build call, got:"; cat "$calls1"; exit 1; }
printf '%s\n' "$out1" | grep -q "typecheck skipped: A (dependency Core already failed to compile in App)" || { echo "FAIL t1a: missing skip A"; echo "$out1"; exit 1; }
printf '%s\n' "$out1" | grep -q "typecheck skipped: B (dependency Core already failed to compile in App)" || { echo "FAIL t1a: missing skip B"; echo "$out1"; exit 1; }

# 1b. Unrelated error in warm umbrella still falls back to A and B and passes.
make_fake_swift "$t1/bin" '
case "$*" in
  *"--target App"*)
    echo "Sources/Unrelated.swift:1:1: error: downstream" >&2
    exit 1
    ;;
esac
exit 0
'
calls1b="$t1/calls1b"
out1b="$(cd "$t1" && PATH="$t1/bin:$PATH" FAKE_CALLS="$calls1b" CMUX_MAC_ROOT="$t1" bash "$script" "$base1" 2>&1)"
[ "$(wc -l < "$calls1b")" -eq 3 ] || { echo "FAIL t1b: expected 3 calls (App, A, B), got:"; cat "$calls1b"; exit 1; }
printf '%s\n' "$out1b" | grep -q "Warm umbrella fallback" || { echo "FAIL t1b: missing fallback warning"; echo "$out1b"; exit 1; }

# 2. Sequential builds: A fails in shared dep Core -> B (depends on Core) is skipped, independent C still builds.
t2="$tmp/t2"
init_repo "$t2"
pkg2="$t2/Packages/macOS/Demo2"
mkdir -p "$pkg2/Sources/Core" "$pkg2/Sources/A" "$pkg2/Sources/B" "$pkg2/Sources/C"
touch "$pkg2/Package.swift" "$pkg2/Sources/Core/Core.swift" "$pkg2/Sources/A/A.swift" "$pkg2/Sources/B/B.swift" "$pkg2/Sources/C/C.swift"
cat > "$pkg2/ci-target-graph.json" <<'JSON'
{
  "targets": {
    "Core": {"kind": "regular", "targets": []},
    "A": {"kind": "regular", "targets": ["Core"]},
    "B": {"kind": "regular", "targets": ["Core"]},
    "C": {"kind": "regular", "targets": []}
  }
}
JSON
git -C "$t2" add .
git -C "$t2" commit -q -m "base"
base2="$(git -C "$t2" rev-parse HEAD)"
make_fake_swift "$t2/bin" '
case "$*" in
  *"--target A"*)
    echo "Packages/macOS/Demo2/Sources/Core/Core.swift:7:3: error: missing await" >&2
    exit 1
    ;;
esac
exit 0
'
calls2="$t2/calls2"
set +e
out2="$(cd "$t2" && PATH="$t2/bin:$PATH" FAKE_CALLS="$calls2" CMUX_MAC_ROOT="$t2" TYPECHECK_TARGETS="Packages/macOS/Demo2:A Packages/macOS/Demo2:B Packages/macOS/Demo2:C" bash "$script" "$base2" 2>&1)"
rc2=$?
set -e
[ "$rc2" -ne 0 ] || { echo "FAIL t2: expected failure, got 0"; echo "$out2"; exit 1; }
[ "$(wc -l < "$calls2")" -eq 2 ] || { echo "FAIL t2: expected 2 calls (A and C, skipping B), got:"; cat "$calls2"; exit 1; }
grep -q -- "--target A" "$calls2" || { echo "FAIL t2: missing A call"; exit 1; }
! grep -q -- "--target B" "$calls2" || { echo "FAIL t2: B should have been skipped"; exit 1; }
grep -q -- "--target C" "$calls2" || { echo "FAIL t2: C should have built"; exit 1; }
printf '%s\n' "$out2" | grep -q "typecheck skipped: B (dependency Core already failed to compile)" || { echo "FAIL t2: missing skip message for B"; echo "$out2"; exit 1; }

# 3. Stale giant umbrella guard: when >8 unrelated targets in GiantApp are dirty since .cmux-ci-built-ref
#    (or Package.swift changed), do NOT collapse into GiantApp; when only leaf A & B changed, DO collapse.
t3="$tmp/t3"
init_repo "$t3"
pkg3="$t3/Packages/macOS/Demo3"
mkdir -p "$pkg3/Sources/A" "$pkg3/Sources/B" "$pkg3/Sources/SharedBig" "$pkg3/Sources/GiantApp"
touch "$pkg3/Package.swift" "$pkg3/Sources/A/A.swift" "$pkg3/Sources/B/B.swift" "$pkg3/Sources/SharedBig/S.swift" "$pkg3/Sources/GiantApp/App.swift"
python3 - "$pkg3" <<'PY'
import json, os, sys
pkg = sys.argv[1]
targets = {
    "A": {"kind": "regular", "targets": []},
    "B": {"kind": "regular", "targets": []},
    "SharedBig": {"kind": "regular", "targets": []},
}
extras = []
for i in range(15):
    name = f"Extra{i}"
    extras.append(name)
    os.makedirs(os.path.join(pkg, "Sources", name), exist_ok=True)
    open(os.path.join(pkg, "Sources", name, "F.swift"), "w").close()
    targets[name] = {"kind": "regular", "targets": ["SharedBig"]}
targets["GiantApp"] = {"kind": "regular", "targets": ["A", "B", "SharedBig", *extras]}
with open(os.path.join(pkg, "ci-target-graph.json"), "w") as fh:
    json.dump({"targets": targets}, fh)
PY
git -C "$t3" add .
git -C "$t3" commit -q -m "base"
built_ref="$(git -C "$t3" rev-parse HEAD)"

# Commit 2: dirty SharedBig (dirties 15 unrelated Extra* targets in GiantApp).
echo "// churn" > "$pkg3/Sources/SharedBig/S.swift"
git -C "$t3" add .
git -C "$t3" commit -q -m "churn shared"
pr_base="$(git -C "$t3" rev-parse HEAD)"

# Commit 3: PR only touches A and B.
echo "// pr a" > "$pkg3/Sources/A/A.swift"
echo "// pr b" > "$pkg3/Sources/B/B.swift"
git -C "$t3" add .
git -C "$t3" commit -q -m "pr leaf edits"

mkdir -p "$pkg3/.build/out/Products/Debug/GiantApp.swiftmodule"
make_fake_swift "$t3/bin" "exit 0"

# 3a. Stale .cmux-ci-built-ref (before SharedBig churn) -> refuses GiantApp, builds A and B only.
echo "$built_ref" > "$pkg3/.build/.cmux-ci-built-ref"
calls3a="$t3/calls3a"
out3a="$(cd "$t3" && PATH="$t3/bin:$PATH" FAKE_CALLS="$calls3a" CMUX_MAC_ROOT="$t3" bash "$script" "$pr_base" 2>&1)"
[ "$(wc -l < "$calls3a")" -eq 2 ] || { echo "FAIL t3a: expected 2 calls (A, B), got:"; cat "$calls3a"; echo "$out3a"; exit 1; }
! grep -q -- "--target GiantApp" "$calls3a" || { echo "FAIL t3a: stale GiantApp should not collapse"; exit 1; }

# 3b. Fresh .cmux-ci-built-ref (at pr_base, only A and B dirty) -> collapses into 1 GiantApp build.
echo "$pr_base" > "$pkg3/.build/.cmux-ci-built-ref"
calls3b="$t3/calls3b"
out3b="$(cd "$t3" && PATH="$t3/bin:$PATH" FAKE_CALLS="$calls3b" CMUX_MAC_ROOT="$t3" bash "$script" "$pr_base" 2>&1)"
[ "$(wc -l < "$calls3b")" -eq 1 ] || { echo "FAIL t3b: expected 1 GiantApp call, got:"; cat "$calls3b"; echo "$out3b"; exit 1; }
grep -q -- "--target GiantApp" "$calls3b" || { echo "FAIL t3b: fresh GiantApp should collapse"; exit 1; }

echo "PASS swift-isolation-typecheck-failfast"
