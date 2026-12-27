#!/usr/bin/env bash
# bundle-ublock.sh keeps uBlock's _locales catalogs for the languages CEF keeps
# (cef-locale-allowlist.sh) plus the manifest's default_locale, removes the rest,
# and writes the GPL modification notice. fetch-ublock.sh is stubbed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/scripts" "$tmp/src" "$tmp/build/cmux.app/Contents/Resources"
cp "$here/bundle-ublock.sh" "$here/cef-locale-allowlist.sh" "$tmp/scripts/"
printf '#!/usr/bin/env bash\necho %q\n' "$tmp/src" > "$tmp/scripts/fetch-ublock.sh"
chmod +x "$tmp/scripts/"*.sh
echo '{"name": "uBlock Origin", "default_locale": "en"}' > "$tmp/src/manifest.json"
printf '%s\n' "uBlock Origin 1.0 (https://github.com/gorhill/uBlock), GPL-3.0." \
  "cmux changes: the manifest's \"key\" field only (keeps the Chrome Web Store extension id)." \
  "Bundled libraries keep their own licenses." > "$tmp/src/SOURCE.txt"
for locale in en en_GB de pt_BR zh_TW fi he eo no; do
  mkdir -p "$tmp/src/_locales/$locale"
  echo '{}' > "$tmp/src/_locales/$locale/messages.json"
done

urlhaus_rel="assets/thirdparties/urlhaus-filter/urlhaus-filter-online.txt"
mkdir -p "$tmp/src/$(dirname "$urlhaus_rel")"
printf '%s\n' "! Title: Online Malicious URL Blocklist" "! Expires: 12 hours (update frequency)" \
  "1.2.3.4" "||raw.githubusercontent.com/evil/payload.exe" "! a later comment" > "$tmp/src/$urlhaus_rel"
echo "license" > "$tmp/src/$(dirname "$urlhaus_rel")/LICENSE.md"

mkdir -p "$tmp/src/js/wasm" "$tmp/src/img/flags-of-the-world" "$tmp/src/lib/lz4"
cat > "$tmp/src/js/i18n.js" <<'JS'
const unicodeFlagToImageSrc = new Map([
    [ '🇩🇪', 'de' ], [ '🇫🇷', 'fr' ], [ '🇺🇸', 'us' ],
]);
JS
for cc in de fr us xx zz; do
  printf 'png-%s' "$cc" > "$tmp/src/img/flags-of-the-world/$cc.png"
done
echo "flags readme" > "$tmp/src/img/flags-of-the-world/README"
echo "(module)" > "$tmp/src/js/wasm/biditrie.wat"
printf '\0asm' > "$tmp/src/js/wasm/biditrie.wasm"
echo "wasm readme" > "$tmp/src/js/wasm/README.md"
# A .wat without a sibling .wasm must be kept (fail closed).
echo "(module)" > "$tmp/src/lib/lz4/standalone.wat"

out="$(TARGET_BUILD_DIR="$tmp/build" WRAPPER_NAME=cmux.app "$tmp/scripts/bundle-ublock.sh")"
dest="$tmp/build/cmux.app/Contents/Resources/Extensions/ublock-origin"
kept="$(cd "$dest/_locales" && ls | tr '\n' ' ')"
[[ "$kept" == "de en en_GB pt_BR zh_TW " ]] || { echo "FAIL: kept $kept" >&2; exit 1; }
[[ "$out" == *"(4 locale catalogs removed, "* ]] || { echo "FAIL: output $out" >&2; exit 1; }
grep -q "^cmux changes (2026-11-12): the manifest's \"key\" field" "$dest/SOURCE.txt" || { echo "FAIL: SOURCE.txt names no dated change" >&2; exit 1; }
grep -q "catalogs of the 4 languages cmux does not ship are removed" "$dest/SOURCE.txt" || { echo "FAIL: SOURCE.txt does not name the locale removal" >&2; exit 1; }
! grep -q "field only" "$dest/SOURCE.txt" || { echo "FAIL: SOURCE.txt still says the key is the only change" >&2; exit 1; }
grep -q "Bundled libraries keep their own licenses." "$dest/SOURCE.txt" || { echo "FAIL: the rest of SOURCE.txt was lost" >&2; exit 1; }
[[ ! -e "$dest/CMUX-MODIFICATIONS.txt" ]] || { echo "FAIL: a second notice file" >&2; exit 1; }
grep -q "field only" "$tmp/src/SOURCE.txt" || { echo "FAIL: the cached SOURCE.txt was modified" >&2; exit 1; }
[[ -f "$tmp/src/_locales/fi/messages.json" ]] || { echo "FAIL: the cached source copy was modified" >&2; exit 1; }
# The URLhaus list keeps its header (uBlock still reads it from the package, so filtering starts
# without the network) and loses its entries; the cached copy and the list's license are untouched.
urlhaus="$dest/$urlhaus_rel"
[[ -f "$urlhaus" ]] || { echo "FAIL: the URLhaus list file is gone (the first launch would wait on its download)" >&2; exit 1; }
grep -q "^! Title: Online Malicious URL Blocklist$" "$urlhaus" || { echo "FAIL: the URLhaus header was lost" >&2; exit 1; }
grep -q "^! Expires: 12 hours" "$urlhaus" || { echo "FAIL: the URLhaus header was lost" >&2; exit 1; }
! grep -qv '^!' "$urlhaus" || { echo "FAIL: the bundled URLhaus list still has entries" >&2; exit 1; }
! grep -q "a later comment" "$urlhaus" || { echo "FAIL: kept lines past the header" >&2; exit 1; }
grep -q "payload.exe" "$tmp/src/$urlhaus_rel" || { echo "FAIL: the cached URLhaus list was modified" >&2; exit 1; }
[[ -f "$(dirname "$urlhaus")/LICENSE.md" ]] || { echo "FAIL: the URLhaus license is gone" >&2; exit 1; }
grep -q "^cmux changes (2026-11-18): assets/thirdparties/urlhaus-filter/urlhaus-filter-online.txt keeps" "$dest/SOURCE.txt" || { echo "FAIL: SOURCE.txt does not name the URLhaus change" >&2; exit 1; }
[[ "$out" == *"URLhaus list entries removed"* ]] || { echo "FAIL: output $out" >&2; exit 1; }
echo "ok bundle-ublock keeps only the URLhaus list header"
echo "ok bundle-ublock keeps the CEF languages and the default locale"

# Unreferenced flag PNGs and compiled-to-wasm .wat text sources are pruned; referenced flags,
# READMEs, .wasm binaries, standalone .wat files, and cached source copies stay intact.
kept_flags="$(cd "$dest/img/flags-of-the-world" && ls | tr '\n' ' ')"
[[ "$kept_flags" == "README de.png fr.png us.png " ]] || { echo "FAIL: kept flags $kept_flags" >&2; exit 1; }
[[ -f "$tmp/src/img/flags-of-the-world/xx.png" ]] || { echo "FAIL: cached source flag was modified" >&2; exit 1; }
[[ ! -e "$dest/js/wasm/biditrie.wat" ]] || { echo "FAIL: compiled-to-wasm biditrie.wat was not removed" >&2; exit 1; }
[[ -f "$dest/js/wasm/biditrie.wasm" && -f "$dest/js/wasm/README.md" ]] || { echo "FAIL: wasm binary or README was removed" >&2; exit 1; }
[[ -f "$dest/lib/lz4/standalone.wat" ]] || { echo "FAIL: standalone .wat without sibling .wasm was removed" >&2; exit 1; }
[[ -f "$tmp/src/js/wasm/biditrie.wat" ]] || { echo "FAIL: cached source .wat was modified" >&2; exit 1; }
grep -q "^cmux changes (2026-12-27): 2 unreferenced img/flags-of-the-world/\*\.png files and 1 compiled-to-wasm \.wat text sources are removed" "$dest/SOURCE.txt" || { echo "FAIL: SOURCE.txt does not name flag/.wat pruning" >&2; exit 1; }
[[ "$out" == *"2 unreferenced flags removed, 1 .wat sources removed"* ]] || { echo "FAIL: output $out" >&2; exit 1; }

# Fail-closed: if js/i18n.js does not declare unicodeFlagToImageSrc, keep every flag PNG.
printf 'export const i18n = {};\n' > "$tmp/src/js/i18n.js"
rm -f "$tmp/build/bundle-ublock.input-key"
TARGET_BUILD_DIR="$tmp/build" WRAPPER_NAME=cmux.app "$tmp/scripts/bundle-ublock.sh" >/dev/null
kept_flags_fc="$(cd "$dest/img/flags-of-the-world" && ls | tr '\n' ' ')"
[[ "$kept_flags_fc" == "README de.png fr.png us.png xx.png zz.png " ]] || { echo "FAIL: fail-closed flags $kept_flags_fc" >&2; exit 1; }
echo "ok bundle-ublock prunes unreferenced flags and compiled-to-wasm .wat sources"
