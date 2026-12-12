#!/bin/bash
# Read-only: why does the installed NIGHTLY fail `codesign --verify --deep --strict` for this step's user?
# Prints owners, modes, ACLs, flags, xattrs, unreadable entries, files newer than the seal, and codesign's own words.
A="${1:-/Applications/cmux NIGHTLY.app}"
set +e
echo "== host $(hostname) user $(id) umask $(umask) date $(date -u +%FT%TZ)"
ls -ldeO@ /Applications "$A" "$A/Contents" "$A/Contents/Info.plist" "$A/Contents/_CodeSignature" "$A/Contents/_CodeSignature/CodeResources" "$A/Contents/Frameworks" "$A/Contents/Library" "$A/Contents/Library"/* "$A/Contents/Frameworks/"*Alerts*.app "$A/Contents/Frameworks/"*Alerts*.app/Contents/Info.plist 2>&1
echo "== stat"
for f in "$A" "$A/Contents/Info.plist" "$A/Contents/_CodeSignature/CodeResources" "$A/Contents/Frameworks/"*Alerts*.app/Contents/Info.plist "$A/Contents/Library"/*; do stat -f '%Sm %SB %Su:%Sg %Sp %N' "$f"; done 2>&1
echo "== version"; /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$A/Contents/Info.plist" 2>&1
echo "== owners (count by user:group)"; find "$A" -exec stat -f '%Su:%Sg' {} + 2>/dev/null | sort | uniq -c
echo "== not world-readable or dir not world-searchable (first 30)"; find "$A" \( ! -perm -o+r -o \( -type d ! -perm -o+x \) \) 2>&1 | head -30
echo "== unreadable by this user (first 30)"; find "$A" \( -type f ! -readable -o -type d ! -executable \) 2>&1 | head -30; find "$A" -type f 2>&1 | while IFS= read -r f; do [ -r "$f" ] || echo "unreadable: $f"; done | head -30
echo "== ACL entries"; ls -leR "$A" 2>/dev/null | grep -E '^ [0-9]+: ' | sort | uniq -c | head
echo "== xattrs (names, counts)"; xattr -lr "$A" 2>/dev/null | awk -F: '{print $(NF-1)}' | sort | uniq -c | head -20
echo "== newer than seal (first 40)"; find "$A" -newer "$A/Contents/_CodeSignature/CodeResources" 2>&1 | head -40
echo "== codesign"; /usr/bin/codesign --verify --deep --strict -vvvv "$A" 2>&1 | tail -40; echo "rc=${PIPESTATUS[0]}"
echo "== nested helpers"; for h in "$A/Contents/Frameworks/"*.app "$A/Contents/Library/"*.app; do printf '%s: ' "$h"; /usr/bin/codesign --verify --strict "$h" 2>&1 | tail -1; echo; done
echo "== processes touching the bundle"; ps -axo user,pid,lstart,command | grep -i 'NIGHTLY' | grep -v grep | head -20
echo "== recent installs (unified log, 6h)"; /usr/bin/log show --last 6h --style compact --predicate 'eventMessage CONTAINS "cmux NIGHTLY.app" AND (eventMessage CONTAINS[c] "install" OR eventMessage CONTAINS[c] "rename" OR eventMessage CONTAINS[c] "replace")' 2>/dev/null | tail -30
exit 0
