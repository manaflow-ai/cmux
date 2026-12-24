#!/usr/bin/env bash
# Puts the pinned full uBlock Origin (GPL-3.0) into the app bundle at
# Contents/Resources/Extensions/ublock-origin (run by embed-cef.sh, the Xcode
# "Embed CEF" phase; the app loads it when browser.builtInAdBlocker is on,
# CEFBuiltInExtensions.swift). The copy comes from fetch-ublock.sh (pinned
# release ZIP, SHA-256 checked, cached). It carries LICENSE.txt, SOURCE.txt
# (corresponding source link) and its source receipt.
#
# No network or a failed check leaves a build without it: the app then starts
# Chromium without the built-in blocker. CMUX_NEXT_REQUIRE_UBLOCK=1 turns
# that into a build failure (release builds). CMUX_NEXT_SKIP_UBLOCK=1 skips it.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script_path="$script_dir/$(basename "${BASH_SOURCE[0]}")"
app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
dest="$app/Contents/Resources/Extensions/ublock-origin"
key_file="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ublock.input-key"

# Single-process hashing and post-rsync processing: replaces ~35-40 warm-check
# find/sort/xargs/shasum/awk forks (and 3 separate tree walks) plus ~65 cold
# locale-pruning/python3/output-sig forks with one python3 -I invocation.
ublock_cache_eval() {
  python3 -I - "$@" <<'PY'
import hashlib
import json
import os
import shutil
import sys

CHUNK = 65536
URLHAUS_REL = os.path.join("assets", "thirdparties", "urlhaus-filter", "urlhaus-filter-online.txt")


def sha256_file(path: str) -> str:
    if not os.path.isfile(path):
        return "missing"
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            buf = f.read(CHUNK)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


def input_key(src: str, dest: str, script_path: str, allowlist_path: str) -> str:
    dirs = ["."]
    links = []
    files = []
    stack = [("", src)]
    while stack:
        rel_dir, abs_dir = stack.pop()
        with os.scandir(abs_dir) as it:
            for entry in it:
                rel = f"{rel_dir}/{entry.name}" if rel_dir else entry.name
                rel_dot = f"./{rel}"
                if entry.is_symlink():
                    try:
                        target = os.readlink(entry.path)
                    except OSError:
                        target = ""
                    links.append((rel_dot, target))
                elif entry.is_dir(follow_symlinks=False):
                    dirs.append(rel_dot)
                    stack.append((rel, entry.path))
                elif entry.is_file(follow_symlinks=False):
                    files.append((rel_dot, entry.path))
    dirs.sort()
    links.sort()
    files.sort()

    h = hashlib.sha256()
    h.update(
        (
            f"v=1\nsrc={src}\ndest={dest}\nscript={sha256_file(script_path)}\n"
            f"allowlist={sha256_file(allowlist_path)}\ndirs:\n"
        ).encode("utf-8", "surrogateescape")
    )
    for d in dirs:
        h.update(d.encode("utf-8", "surrogateescape"))
        h.update(b"\n")
    h.update(b"links:\n")
    for rel_dot, target in links:
        h.update(f"{rel_dot} -> {target}\n".encode("utf-8", "surrogateescape"))
    h.update(b"files:\n")
    for rel_dot, full_path in files:
        h.update(f"{sha256_file(full_path)}  {rel_dot}\n".encode("utf-8", "surrogateescape"))
    return h.hexdigest()


def output_sig(dest: str) -> str:
    h = hashlib.sha256()
    h.update(
        (
            f"manifest={sha256_file(os.path.join(dest, 'manifest.json'))}\n"
            f"source={sha256_file(os.path.join(dest, 'SOURCE.txt'))}\n"
            f"urlhaus={sha256_file(os.path.join(dest, URLHAUS_REL))}\n"
        ).encode("utf-8", "surrogateescape")
    )
    locales_dir = os.path.join(dest, "_locales")
    if os.path.isdir(locales_dir):
        h.update(b"locales:\n")
        for name in sorted(os.listdir(locales_dir)):
            h.update(f"{name}\n".encode("utf-8", "surrogateescape"))
    else:
        h.update(b"locales=absent\n")
    return h.hexdigest()


mode = sys.argv[1]
if mode == "check":
    key_file, src, dest, script_path, allowlist_path = sys.argv[2:7]
    in_key = input_key(src, dest, script_path, allowlist_path)
    src_locales = os.path.isdir(os.path.join(src, "_locales"))
    src_urlhaus = os.path.isfile(os.path.join(src, URLHAUS_REL))
    ready = (
        os.path.isfile(key_file)
        and os.path.isfile(os.path.join(dest, "manifest.json"))
        and os.path.isfile(os.path.join(dest, "SOURCE.txt"))
        and (not src_locales or os.path.isdir(os.path.join(dest, "_locales")))
        and (not src_urlhaus or os.path.isfile(os.path.join(dest, URLHAUS_REL)))
    )
    if ready:
        try:
            cached = open(key_file, "r", encoding="utf-8", errors="replace").read().strip()
        except OSError:
            cached = ""
        if cached.startswith(in_key + " ") and cached == f"{in_key} {output_sig(dest)}":
            print("MATCH")
            raise SystemExit(0)
    print(f"MISS {in_key}")
elif mode == "postprocess":
    key_file, in_key, dest, keep_raw = sys.argv[2:6]
    keep = {line for line in keep_raw.splitlines() if line}
    with open(os.path.join(dest, "manifest.json"), encoding="utf-8") as f:
        default_locale = json.load(f).get("default_locale", "en")
    keep.add(default_locale)

    removed = 0
    locales_dir = os.path.join(dest, "_locales")
    if os.path.isdir(locales_dir):
        for entry in sorted(os.scandir(locales_dir), key=lambda e: e.name):
            if entry.is_dir(follow_symlinks=False) and entry.name not in keep:
                shutil.rmtree(entry.path)
                removed += 1

    urlhaus_path = os.path.join(dest, URLHAUS_REL)
    urlhaus_note = False
    if os.path.isfile(urlhaus_path):
        header = []
        with open(urlhaus_path, encoding="utf-8") as f:
            for line in f:
                if not line.startswith("!"):
                    break
                header.append(line)
        header.append("! cmux: the entries are removed from this bundled copy; uBlock Origin downloads the\n")
        header.append("! current list in the update cycle it starts 2 seconds after launch (bundle-ublock.sh).\n")
        with open(urlhaus_path, "w", encoding="utf-8") as f:
            f.write("".join(header))
        urlhaus_note = True

    source_txt = os.path.join(dest, "SOURCE.txt")
    change_block = (
        'cmux changes (2026-11-12): the manifest\'s "key" field (keeps the Chrome Web Store extension id),\n'
        f"and the _locales catalogs of the {removed} languages cmux does not ship are removed\n"
        "(scripts/cmux-next/bundle-ublock.sh); the browser falls back to the default locale for them.\n"
    )
    if urlhaus_note:
        change_block += (
            "cmux changes (2026-11-18): assets/thirdparties/urlhaus-filter/urlhaus-filter-online.txt keeps\n"
            "its header only (scripts/cmux-next/bundle-ublock.sh); uBlock Origin downloads the current\n"
            "list in the update cycle it starts 2 seconds after launch.\n"
        )
    with open(source_txt, encoding="utf-8") as f:
        lines = f.read().splitlines(keepends=True)
    for idx, line in enumerate(lines):
        if line.startswith("cmux changes"):
            lines[idx] = change_block
            break
    else:
        lines.append(change_block)
    with open(source_txt, "w", encoding="utf-8") as f:
        f.write("".join(lines))

    parent = os.path.dirname(key_file)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp_path = f"{key_file}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(f"{in_key} {output_sig(dest)}\n")
    os.replace(tmp_path, key_file)
    print(f"{removed} {'1' if urlhaus_note else ''}")
else:
    raise SystemExit(f"unknown mode: {mode}")
PY
}

if [[ "${CMUX_NEXT_SKIP_UBLOCK:-}" == 1 ]]; then
  rm -rf "$dest"
  rm -f "$key_file"
  echo "uBlock Origin: skipped (CMUX_NEXT_SKIP_UBLOCK=1)"
  exit 0
fi
if ! src="$("$script_dir/fetch-ublock.sh")" || [[ ! -f "$src/manifest.json" ]]; then
  rm -rf "$dest"
  rm -f "$key_file"
  if [[ "${CMUX_NEXT_REQUIRE_UBLOCK:-}" == 1 ]]; then
    echo "error: the built-in uBlock Origin could not be staged (scripts/cmux-next/fetch-ublock.sh)" >&2
    exit 1
  fi
  echo "warning: built-in uBlock Origin not bundled (fetch-ublock.sh failed); Chromium starts without it" >&2
  exit 0
fi

# Warm builds skip rsync, locale pruning, and the three python3 rewrites when
# neither the fetched uBlock tree, this script, nor the bundled output changed.
# The key lives outside the app bundle so code signing sees no extra files.
cache_status="$(ublock_cache_eval check "$key_file" "$src" "$dest" "$script_path" "$script_dir/cef-locale-allowlist.sh")"
if [[ "$cache_status" == "MATCH" ]]; then
  echo "uBlock Origin: unchanged ($dest)"
  exit 0
fi
input_key="${cache_status#MISS }"
rm -f "$key_file"

mkdir -p "$dest"
/usr/bin/rsync -aI --delete "$src/" "$dest/"
# uBlock ships 72 _locales catalogs (3.8 MB); keep the ones CEF keeps for cmux's 21 languages
# (cef-locale-allowlist.sh), so its UI speaks the language Chromium does. Chromium reads the
# browser locale's catalog and falls back to the manifest's default_locale, which is always kept.
# shellcheck source=scripts/cmux-next/cef-locale-allowlist.sh
source "$script_dir/cef-locale-allowlist.sh"
keep="$(cef_locale_allowlist)"
post_result="$(ublock_cache_eval postprocess "$key_file" "$input_key" "$dest" "$keep")"
read -r removed urlhaus_note < <(printf '%s\n' "$post_result")
echo "bundled uBlock Origin from $src ($removed locale catalogs removed${urlhaus_note:+, URLhaus list entries removed})"
