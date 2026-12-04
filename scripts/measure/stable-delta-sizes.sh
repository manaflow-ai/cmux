#!/usr/bin/env bash
# Stable Mac update sizes: the Sparkle deltas release.yml builds (cmux#68135), measured on published releases.
#
#   scripts/measure/stable-delta-sizes.sh [NEW_TAG] [BASES]
#
# release.yml's "Generate Sparkle appcast" builds deltas from the DMGs of the last STABLE_DELTA_BASES (3)
# stable releases, and their sizes show only in that release's step summary. This builds the same deltas with
# the same scripts (drop-previous-nightlies-with-other-sparkle-key.sh, then sparkle_generate_appcast.sh with
# SPARKLE_PREBUILD_ONLY_DIR: BinaryDelta, no key) for a release already published: NEW_TAG (default the newest
# stable release) from each of the BASES stable releases before it. It prints each delta's bytes beside the full
# DMG's and writes artifacts/stable-deltas/stable-delta-sizes.json. Public release assets only: no key, no
# upload, no publish. Leo, 2026-11-29: "and are we doing hte incremental downloads for ios and mac app?"
#
#   cmux-ci run --class isolated --script scripts/measure/stable-delta-sizes.sh --ref SHA \
#     --artifact artifacts/stable-deltas/stable-delta-sizes.json
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
new_tag="${1:-}"
bases="${2:-3}"
[[ "$bases" =~ ^[1-9][0-9]*$ ]] || { echo "BASES must be a positive number, got '$bases'" >&2; exit 2; }
out="$root/artifacts/stable-deltas"
work="$(mktemp -d "${TMPDIR:-/tmp}/stable-deltas.XXXXXX")"
trap 'for m in "$work"/mnt.*; do [[ -d "$m" ]] && hdiutil detach -quiet "$m" 2>/dev/null; done; rm -rf "$work"' EXIT
mkdir -p "$out" "$work/new" "$work/previous" "$work/deltas"

auth=()
[[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
# Published stable releases with a Mac DMG, newest version first (previous_stable_dmgs.py's rule, without gh).
curl -fsSL --retry 3 "${auth[@]+"${auth[@]}"}" "https://api.github.com/repos/$repo/releases?per_page=100" >"$work/releases.json"
python3 - "$work/releases.json" >"$work/tags" <<'PY'
import json, re, sys
stable = re.compile(r"^v(\d+(?:\.\d+)*)$")
rows = [r["tag_name"] for r in json.load(open(sys.argv[1]))
        if stable.match(r["tag_name"]) and not r.get("draft") and not r.get("prerelease")
        and any(a["name"] == "cmux-macos.dmg" for a in r.get("assets", []))]
rows.sort(key=lambda t: tuple(int(p) for p in t[1:].split(".")), reverse=True)
print("\n".join(rows))
PY
[[ -n "$new_tag" ]] || new_tag="$(head -n 1 "$work/tags")"
base_tags=()
while IFS= read -r tag; do base_tags+=("$tag"); done < <(awk -v t="$new_tag" 'found && n < '"$bases"' { print; n++ } $0 == t { found = 1 }' "$work/tags")
[[ ${#base_tags[@]} -gt 0 ]] || { echo "no stable release before $new_tag with cmux-macos.dmg" >&2; exit 1; }
echo "new: $new_tag; bases: ${base_tags[*]}"

fetch() { curl -fsSL --retry 4 --retry-delay 10 -o "$2" "https://github.com/$repo/releases/download/$1/cmux-macos.dmg"; }
fetch "$new_tag" "$work/new/cmux-macos.dmg"
for tag in ${base_tags[@]+"${base_tags[@]}"}; do fetch "$tag" "$work/previous/cmux-macos-$tag.dmg"; done

# CFBundleVersion, SUPublicEDKey and CFBundleShortVersionString of the app in a DMG, tab-separated.
app_facts() {
  local m app plist
  m="$(mktemp -d "$work/mnt.XXXXXX")"
  hdiutil attach -nobrowse -readonly -noverify -mountpoint "$m" "$1" >/dev/null
  app="$(find "$m" -maxdepth 1 -name '*.app' -type d -print -quit)"
  plist="$app/Contents/Info.plist"
  [[ -f "$plist" ]] || { echo "no app Info.plist in $1" >&2; hdiutil detach -quiet "$m" || true; return 1; }
  printf '%s\t%s\t%s\n' "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null)" \
    "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist" 2>/dev/null)" \
    "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)"
  hdiutil detach -quiet "$m" || true
}
IFS=$'\t' read -r new_build new_key new_short < <(app_facts "$work/new/cmux-macos.dmg")
base_builds=()
for tag in ${base_tags[@]+"${base_tags[@]}"}; do
  IFS=$'\t' read -r build _ _ < <(app_facts "$work/previous/cmux-macos-$tag.dmg")
  base_builds+=("$build")
done

# release.yml's order: drop bases with another Sparkle key, then prebuild the deltas.
[[ -z "$new_key" ]] || bash scripts/ci/drop-previous-nightlies-with-other-sparkle-key.sh "$work/previous" "$new_key" || true
kept="$(find "$work/previous" -maxdepth 1 -name '*.dmg' | wc -l | tr -d ' ')"
started=$SECONDS
if [[ "$kept" != 0 ]]; then
  SPARKLE_PREBUILD_ONLY_DIR="$work/deltas" SPARKLE_PREVIOUS_ARCHIVES_DIR="$work/previous" SPARKLE_MAXIMUM_DELTAS="$kept" \
    ./scripts/sparkle_generate_appcast.sh "$work/new/cmux-macos.dmg" "$new_tag"
fi
seconds=$((SECONDS - started))

full=$(wc -c <"$work/new/cmux-macos.dmg" | tr -d ' ')
rows=()
for i in "${!base_tags[@]}"; do
  tag="${base_tags[$i]}" build="${base_builds[$i]}"
  if [[ ! -f "$work/previous/cmux-macos-$tag.dmg" ]]; then
    rows+=("$tag	$build	dropped	-1"); continue
  fi
  delta="$(find "$work/deltas" -maxdepth 1 -name "*${new_build}-${build}.delta" -print -quit)"
  if [[ -n "$delta" ]]; then rows+=("$tag	$build	$(basename "$delta")	$(wc -c <"$delta" | tr -d ' ')")
  else rows+=("$tag	$build	none	-1"); fi
done
cat >"$work/report.py" <<'PY'
import json, sys
new_tag, new_short, new_build, full, seconds, host, out = sys.argv[1:8]
full = int(full)
bases = []
for line in sys.stdin.read().splitlines():
    tag, build, delta, size = line.split("\t")
    size = int(size)
    bases.append({"tag": tag, "build": build, "delta": delta if size >= 0 else None,
                  "delta_bytes": size if size >= 0 else None,
                  "why_none": None if size >= 0 else ("other Sparkle key" if delta == "dropped" else "BinaryDelta made none"),
                  "percent_of_full": round(100 * size / full, 1) if size >= 0 else None})
doc = {"schema": "cmux.stable-delta-sizes.v1", "new_tag": new_tag, "new_version": new_short, "new_build": new_build,
       "full_dmg_bytes": full, "delta_seconds": int(seconds), "host": host, "bases": bases}
with open(out, "w") as f:
    json.dump(doc, f, indent=2)
print(f"## Stable Sparkle deltas to {new_tag} ({new_short}, build {new_build})\n")
print(f"Full DMG: {full:,} B ({full / 1e6:.1f} MB). Deltas built in {seconds} s on {host}.\n")
print("| From | Build | Delta | Of full |\n|---|---|---:|---:|")
for b in bases:
    n = b["delta_bytes"]
    size = f"{n:,} B ({n / 1e6:.1f} MB)" if n is not None else b["why_none"]
    pct = f"{b['percent_of_full']}%" if n is not None else "-"
    print(f"| {b['tag']} | {b['build']} | {size} | {pct} |")
PY
printf '%s\n' ${rows[@]+"${rows[@]}"} | python3 "$work/report.py" "$new_tag" "$new_short" "$new_build" "$full" "$seconds" \
  "$(hostname -s)" "$out/stable-delta-sizes.json"
