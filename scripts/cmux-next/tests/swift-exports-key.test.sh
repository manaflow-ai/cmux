#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
key_script="$repo_root/scripts/cmux-next/swift-exports-key.py"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

git -C "$tmp" init -q
git -C "$tmp" config user.name test
git -C "$tmp" config user.email test@example.com
mkdir -p "$tmp/Packages/macOS/CmuxNext/Sources/Core" "$tmp/Packages/iOS/CmuxMobile" "$tmp/plans/cmux-next" "$tmp/scripts/ci"
printf 'public let a = 1\n' > "$tmp/Packages/macOS/CmuxNext/Sources/Core/A.swift"
printf 'public let ios = 1\n' > "$tmp/Packages/iOS/CmuxMobile/Ios.swift"
printf '{}\n' > "$tmp/plans/cmux-next/action-surfaces.json"
printf '27.2\n' > "$tmp/scripts/ci/xcode-pins.txt"
git -C "$tmp" add -A
git -C "$tmp" commit -q -m init

k0="$(python3 "$key_script" "$tmp" --source)"

# 1. Editing Packages/iOS does NOT change the macOS swift-exports source key (uncommitted or committed).
printf 'public let ios = 2\n' > "$tmp/Packages/iOS/CmuxMobile/Ios.swift"
k_ios_dirty="$(python3 "$key_script" "$tmp" --source)"
[ "$k0" = "$k_ios_dirty" ] || { echo "FAIL: dirty Packages/iOS changed source key"; exit 1; }
git -C "$tmp" add -A && git -C "$tmp" commit -q -m "ios edit"
k_ios_committed="$(python3 "$key_script" "$tmp" --source)"
[ "$k0" = "$k_ios_committed" ] || { echo "FAIL: committed Packages/iOS changed source key"; exit 1; }

# 2. Editing an output does NOT change --source.
printf '{"changed": true}\n' > "$tmp/plans/cmux-next/action-surfaces.json"
[ "$k0" = "$(python3 "$key_script" "$tmp" --source)" ] || { echo "FAIL: output edit changed source key"; exit 1; }

# 3. Editing a macOS Swift source changes --source, and dirty vs staged vs committed produce the exact same key.
printf 'public let a = 2\n' > "$tmp/Packages/macOS/CmuxNext/Sources/Core/A.swift"
k_dirty="$(python3 "$key_script" "$tmp" --source)"
[ "$k0" != "$k_dirty" ] || { echo "FAIL: macOS Swift edit did not change source key"; exit 1; }
git -C "$tmp" add Packages/macOS/CmuxNext/Sources/Core/A.swift
k_staged="$(python3 "$key_script" "$tmp" --source)"
[ "$k_dirty" = "$k_staged" ] || { echo "FAIL: dirty ($k_dirty) != staged ($k_staged)"; exit 1; }
git -C "$tmp" commit -q -m "mac edit"
k_committed="$(python3 "$key_script" "$tmp" --source)"
[ "$k_dirty" = "$k_committed" ] || { echo "FAIL: dirty ($k_dirty) != committed ($k_committed)"; exit 1; }

# 4. Deleting a tracked file in the worktree changes --source.
rm "$tmp/Packages/macOS/CmuxNext/Sources/Core/A.swift"
k_deleted="$(python3 "$key_script" "$tmp" --source)"
[ "$k_committed" != "$k_deleted" ] || { echo "FAIL: deleted file did not change source key"; exit 1; }

echo "PASS swift-exports-key"
