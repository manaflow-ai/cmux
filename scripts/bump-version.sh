#!/usr/bin/env bash
set -euo pipefail

# Bump MARKETING_VERSION and CURRENT_PROJECT_VERSION in the Xcode project.
# Usage:
#   ./scripts/bump-version.sh           # Auto-bump minor (0.15.0 -> 0.16.0)
#   ./scripts/bump-version.sh 0.16.0    # Set specific version
#   ./scripts/bump-version.sh patch     # Bump patch (0.15.0 -> 0.15.1)
#   ./scripts/bump-version.sh major     # Bump major (0.15.0 -> 1.0.0)

PROJECT_FILE="cmux.xcodeproj/project.pbxproj"

if [[ ! -f "$PROJECT_FILE" ]]; then
  echo "Error: $PROJECT_FILE not found. Run from repo root." >&2
  exit 1
fi

# Get current versions
CURRENT_MARKETING=$(grep -m1 'MARKETING_VERSION = ' "$PROJECT_FILE" | sed 's/.*= \(.*\);/\1/')
CURRENT_BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PROJECT_FILE" | sed 's/.*= \(.*\);/\1/')
MIN_BUILD="$CURRENT_BUILD"

echo "Current: MARKETING_VERSION=$CURRENT_MARKETING, CURRENT_PROJECT_VERSION=$CURRENT_BUILD"

# Keep Sparkle build numbers monotonic with the latest published stable appcast.
# If local build numbers have fallen behind due merges/rebases, auto-correct upward.
LATEST_RELEASE_BUILD="$(
  curl -fsSL --max-time 8 https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml 2>/dev/null \
    | sed -n 's#.*<sparkle:version>\([0-9][0-9]*\)</sparkle:version>.*#\1#p' \
    | head -n1
)"
if [[ "$LATEST_RELEASE_BUILD" =~ ^[0-9]+$ ]]; then
  if (( LATEST_RELEASE_BUILD > MIN_BUILD )); then
    MIN_BUILD="$LATEST_RELEASE_BUILD"
  fi
  echo "Latest release appcast build: $LATEST_RELEASE_BUILD"
else
  echo "Latest release appcast build: unavailable (continuing with local build baseline)"
fi

# Parse current marketing version
IFS='.' read -r MAJOR MINOR PATCH < <(printf '%s\n' "$CURRENT_MARKETING")

# Determine new marketing version
if [[ $# -eq 0 ]] || [[ "$1" == "minor" ]]; then
  NEW_MARKETING="$MAJOR.$((MINOR + 1)).0"
elif [[ "$1" == "patch" ]]; then
  NEW_MARKETING="$MAJOR.$MINOR.$((PATCH + 1))"
elif [[ "$1" == "major" ]]; then
  NEW_MARKETING="$((MAJOR + 1)).0.0"
elif [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  NEW_MARKETING="$1"
else
  echo "Usage: $0 [version|minor|patch|major]" >&2
  echo "  version: specific version like 0.16.0" >&2
  echo "  minor: bump minor version (default)" >&2
  echo "  patch: bump patch version" >&2
  echo "  major: bump major version" >&2
  exit 1
fi

# Always increment build number, and never go backwards relative to published releases.
NEW_BUILD=$((MIN_BUILD + 1))

echo "New:     MARKETING_VERSION=$NEW_MARKETING, CURRENT_PROJECT_VERSION=$NEW_BUILD"

# Update project file
sed -i '' "s/MARKETING_VERSION = $CURRENT_MARKETING;/MARKETING_VERSION = $NEW_MARKETING;/g" "$PROJECT_FILE"
sed -i '' "s/CURRENT_PROJECT_VERSION = $CURRENT_BUILD;/CURRENT_PROJECT_VERSION = $NEW_BUILD;/g" "$PROJECT_FILE"

# Verify
UPDATED_MARKETING=$(grep -m1 'MARKETING_VERSION = ' "$PROJECT_FILE" | sed 's/.*= \(.*\);/\1/')
UPDATED_BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PROJECT_FILE" | sed 's/.*= \(.*\);/\1/')

if [[ "$UPDATED_MARKETING" != "$NEW_MARKETING" ]] || [[ "$UPDATED_BUILD" != "$NEW_BUILD" ]]; then
  echo "Error: Version update failed!" >&2
  exit 1
fi

echo "Updated $PROJECT_FILE successfully."

# On cmux-next, cmux-tui/Cargo.toml [workspace.package].version is the single source of truth
# checked by scripts/cmux-next/check-version-surfaces.sh, and cmux-server-core::manifest::CMUX_VERSION
# is pinned equal to it by a Rust test. Keep them and any workspace-inherited Cargo.lock entries in sync.
if [[ -f "cmux-tui/Cargo.toml" ]]; then
  python3 - "$NEW_MARKETING" <<'PY'
import re
import subprocess
import sys
from pathlib import Path

new_version = sys.argv[1]
root = Path.cwd()
workspace_toml = root / "cmux-tui" / "Cargo.toml"
text = workspace_toml.read_text(encoding="utf-8")
sec = re.search(r'(?ms)^\[workspace\.package\]\s*$(.*?)(?=^\[|\Z)', text)
if not sec:
    raise SystemExit("bump-version.sh: could not locate [workspace.package] in cmux-tui/Cargo.toml")
ver = re.search(r'(?m)^(version\s*=\s*")([^"]+)(")', sec.group(1))
if not ver:
    raise SystemExit("bump-version.sh: could not locate version in [workspace.package] of cmux-tui/Cargo.toml")
old_version = ver.group(2)
if old_version != new_version:
    start = sec.start(1) + ver.start(2)
    end = sec.start(1) + ver.end(2)
    workspace_toml.write_text(text[:start] + new_version + text[end:], encoding="utf-8")
    print(f"Updated cmux-tui/Cargo.toml [workspace.package] version: {old_version} -> {new_version}")
    browser_host_toml = root / "cmux-tui" / "crates" / "cmux-browser-host" / "Cargo.toml"
    if browser_host_toml.is_file():
        btext = browser_host_toml.read_text(encoding="utf-8")
        bupdated, bcount = re.subn(
            r'(?ms)^\[package\.metadata\.cmux-release\]\nrevision\s*=\s*\d+\n',
            '',
            btext,
        )
        if bcount:
            browser_host_toml.write_text(bupdated, encoding="utf-8")
            print(f"Dropped [package.metadata.cmux-release] revision from {browser_host_toml.relative_to(root)}")

server_manifest = root / "cmux-tui" / "crates" / "cmux-server-core" / "src" / "manifest" / "mod.rs"
if server_manifest.is_file():
    stext = server_manifest.read_text(encoding="utf-8")
    updated, count = re.subn(
        r'(?m)^(pub const CMUX_VERSION: &str = ")[^"]+(";)$',
        rf'\g<1>{new_version}\g<2>',
        stext,
    )
    if count != 1:
        raise SystemExit(f"bump-version.sh: expected 1 CMUX_VERSION constant in {server_manifest.relative_to(root)}, found {count}")
    if updated != stext:
        server_manifest.write_text(updated, encoding="utf-8")
        print(f"Updated {server_manifest.relative_to(root)} CMUX_VERSION -> {new_version}")

# Find tracked workspace member crates under cmux-tui/ that inherit version.workspace = true
inherited = set()
tracked = subprocess.run(
    ["git", "-C", str(root), "ls-files", "-z", "cmux-tui/*/Cargo.toml", "cmux-tui/*/*/Cargo.toml", "cmux-tui/*/*/*/Cargo.toml", "cmux-tui/Cargo.toml"],
    check=True, capture_output=True, text=True,
).stdout.split("\0")
for rel in tracked:
    if not rel:
        continue
    p = root / rel
    if not p.is_file():
        continue
    body = p.read_text(encoding="utf-8")
    pkg_match = re.search(r'(?ms)^\[package\]\s*$(.*?)(?=^\[|\Z)', body)
    if not pkg_match:
        continue
    pkg_block = pkg_match.group(1)
    if re.search(r'(?m)^version\.workspace\s*=\s*true\b', pkg_block):
        name_match = re.search(r'(?m)^name\s*=\s*"([^"]+)"', pkg_block)
        if name_match:
            inherited.add(name_match.group(1))

locks = [
    root / rel
    for rel in subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "*Cargo.lock", "Cargo.lock"],
        check=True, capture_output=True, text=True,
    ).stdout.split("\0")
    if rel and Path(rel).name == "Cargo.lock"
]

pkg_re = re.compile(r'(?ms)(^\[\[package\]\]\n)(.*?)(?=^\[\[package\]\]\n|\Z)')
for lock in sorted(set(locks)):
    ltext = lock.read_text(encoding="utf-8")
    changed = [0]
    def replace_pkg(match: re.Match, counter=changed) -> str:
        header, block = match.group(1), match.group(2)
        if re.search(r'(?m)^source\s*=', block):
            return match.group(0)
        nm = re.search(r'(?m)^name\s*=\s*"([^"]+)"', block)
        if not nm or nm.group(1) not in inherited:
            return match.group(0)
        new_block, n = re.subn(
            r'(?m)^(version\s*=\s*")[^"]+(")',
            rf'\g<1>{new_version}\g<2>',
            block,
            count=1,
        )
        if n and new_block != block:
            counter[0] += 1
            return header + new_block
        return match.group(0)
    updated = pkg_re.sub(replace_pkg, ltext)
    if changed[0]:
        lock.write_text(updated, encoding="utf-8")
        print(f"Updated {changed[0]} workspace crate(s) in {lock.relative_to(root)} -> {new_version}")
PY
fi
