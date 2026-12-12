#!/usr/bin/env bash
# base-autofix-repair.sh uses the package-dump job's dump (PACKAGE_DUMP_DIR) while REPO's Package.swift files are
# the ones it was dumped from, and dumps again otherwise. The jobs that hold the push token run on cmux-need-secret
# runners with no Docker since 2026-12-07: the CI target graph failed "permission denied while
# trying to connect to the docker API" (run 48203340246), so the container runs in a job that holds no secret.
# guard-inputs: scripts/cmux-next/base-autofix-repair.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-repair.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

repo="$tmp/repo"
mkdir -p "$repo/Packages/macOS/CmuxNext" "$repo/Packages/Dep"
printf '// next v1\n' > "$repo/Packages/macOS/CmuxNext/Package.swift"
printf '// dep v1\n' > "$repo/Packages/Dep/Package.swift"
printf 'not a manifest\n' > "$repo/README.md"
git -C "$repo" init -q
git -C "$repo" add -A

# A fake dump: counts its calls and prints what the manifest says now.
cat > "$tmp/dump" <<'DUMP'
#!/usr/bin/env bash
echo x >> "$FAKE_DUMPS"
printf '{"name":"%s"}\n' "$(head -1 "$1/Packages/macOS/CmuxNext/Package.swift")"
DUMP
# The repair itself only records the package dump it was handed.
cat > "$tmp/autofix" <<'AUTOFIX'
#!/usr/bin/env bash
prev=
for a; do [[ "$prev" == --package-dump ]] && cp "$a" "$FAKE_GOT"; prev="$a"; done
exit 0
AUTOFIX
chmod +x "$tmp/dump" "$tmp/autofix"
export CMUX_BASE_AUTOFIX_DUMP="$tmp/dump" CMUX_BASE_AUTOFIX_SCRIPT="$tmp/autofix" FAKE_DUMPS="$tmp/dumps" FAKE_GOT="$tmp/got.json"
dumps() { wc -l < "$tmp/dumps" 2>/dev/null | tr -d ' ' || echo 0; }

# --dump writes the dump and the manifests' key, and runs no repair.
"$script" --dump "$repo" "$tmp/out" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; fail "--dump failed"; }
grep -q 'next v1' "$tmp/out/package-dump.json" || fail "--dump wrote no dump"
[[ -s "$tmp/out/manifests.key" ]] || fail "--dump wrote no manifests key"
[[ ! -e "$tmp/got.json" ]] || fail "--dump ran the repair"
[[ "$(dumps)" == 1 ]] || fail "--dump should dump once"

# Same manifests: the repair gets the job's dump and dumps nothing itself (no Docker needed).
: > "$tmp/dumps"
printf 'other change\n' >> "$repo/README.md"
GRAPH=true PACKAGE_DUMP_DIR="$tmp/out" "$script" "$repo" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; fail "the repair failed"; }
[[ "$(dumps)" == 0 ]] || fail "the repair dumped again though its manifests match: $(cat "$tmp/log")"
grep -q 'next v1' "$tmp/got.json" || fail "the job's dump did not reach the repair"
grep -q 'from the package-dump job' "$tmp/log" || fail "the repair should say whose dump it used"

# A moved tip that changed a local dependency's manifest: the repair dumps again.
printf '// dep v2\n' > "$repo/Packages/Dep/Package.swift"
GRAPH=true PACKAGE_DUMP_DIR="$tmp/out" "$script" "$repo" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; fail "the repair failed"; }
[[ "$(dumps)" == 1 ]] || fail "a changed manifest should be dumped again"
grep -q 'from other manifests; dumping here' "$tmp/log" || fail "the repair should say why it dumped again"

# No package-dump job result (it failed): the repair dumps as before.
: > "$tmp/dumps"
GRAPH=true PACKAGE_DUMP_DIR="$tmp/missing" "$script" "$repo" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; fail "the repair failed"; }
[[ "$(dumps)" == 1 ]] || fail "a missing job dump should be dumped here"

# Without PACKAGE_DUMP_DIR nothing changes.
: > "$tmp/dumps"
GRAPH=true "$script" "$repo" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; fail "the repair failed"; }
[[ "$(dumps)" == 1 ]] || fail "no PACKAGE_DUMP_DIR should dump here"
grep -q 'package-dump job' "$tmp/log" && fail "no PACKAGE_DUMP_DIR should say nothing of the job"

echo "ok: base-autofix-repair uses the package-dump job's dump while its manifests match"
