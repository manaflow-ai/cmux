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
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import sys

CHUNK = 65536
URLHAUS_REL = os.path.join("assets", "thirdparties", "urlhaus-filter", "urlhaus-filter-online.txt")
PSL_REL = os.path.join("assets", "thirdparties", "publicsuffix.org", "list", "effective_tld_names.dat")
FLAGS_REL = os.path.join("img", "flags-of-the-world")
I18N_REL = os.path.join("js", "i18n.js")
FLAG_MAP_RE = re.compile(r"unicodeFlagToImageSrc\s*=\s*new\s+Map\s*\(\s*\[(.*?)\]\s*\)", re.DOTALL)
FLAG_CODE_RE = re.compile(r""",\s*['"]([a-z]{2})['"]\s*\]""")


def parse_referenced_flags(i18n_path: str) -> set[str] | None:
    if not os.path.isfile(i18n_path):
        return None
    try:
        text = open(i18n_path, "r", encoding="utf-8").read()
    except OSError:
        return None
    match = FLAG_MAP_RE.search(text)
    if not match:
        return None
    codes = set(FLAG_CODE_RE.findall(match.group(1)))
    return codes or None


def compact_locale_catalogs(locales_dir: str) -> int:
    """Strip translator-only 'description' fields and whitespace from kept _locales/*/messages.json.

    Chromium's MessageBundle loader reads only 'message' and 'placeholders'; 'description' is
    author/translator metadata ignored at runtime. Fails closed on malformed JSON.
    """
    if not os.path.isdir(locales_dir):
        return 0
    compacted = 0
    for entry in sorted(os.scandir(locales_dir), key=lambda e: e.name):
        if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
            continue
        msg_path = os.path.join(entry.path, "messages.json")
        if os.path.islink(msg_path) or not os.path.isfile(msg_path):
            continue
        try:
            with open(msg_path, "rb") as f:
                orig_bytes = f.read()
            data = json.loads(orig_bytes.decode("utf-8"))
        except (OSError, UnicodeDecodeError, ValueError):
            continue
        if not isinstance(data, dict):
            continue
        trimmed = {
            key: (
                {mk: mv for mk, mv in val.items() if mk != "description"}
                if isinstance(val, dict)
                else val
            )
            for key, val in data.items()
        }
        new_bytes = json.dumps(trimmed, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if new_bytes != orig_bytes:
            with open(msg_path, "wb") as f:
                f.write(new_bytes)
            compacted += 1
    return compacted


def strip_psl_comments(psl_path: str) -> bool:
    """Strip non-header // prose comments and blank lines from effective_tld_names.dat.

    Preserves the leading MPL-2.0 / version header block and all ===BEGIN / ===END section
    markers. Matches lib/publicsuffixlist/publicsuffixlist.js:parse(), which strips // comments
    and blank lines before building its lookup trie. Fails closed if no rule lines are found.
    """
    if os.path.islink(psl_path) or not os.path.isfile(psl_path):
        return False
    try:
        with open(psl_path, "r", encoding="utf-8") as f:
            raw = f.read()
    except (OSError, UnicodeDecodeError):
        return False
    kept: list[str] = []
    in_header = True
    has_rule = False
    for line in raw.splitlines():
        s = line.strip()
        if not s:
            continue
        if s.startswith("//"):
            if s.startswith("// ===BEGIN "):
                in_header = False
                kept.append(s)
            elif in_header or s.startswith("// ===END "):
                kept.append(s)
            continue
        in_header = False
        if "//" in s:
            s = s.split("//", 1)[0].strip()
            if not s:
                continue
        has_rule = True
        kept.append(s)
    if not has_rule:
        return False
    new_text = "\n".join(kept) + "\n"
    if new_text == raw:
        return False
    with open(psl_path, "w", encoding="utf-8") as f:
        f.write(new_text)
    return True


def list_wat_files(dest: str) -> list[str]:
    wat_files: list[str] = []
    stack = [("", dest)]
    while stack:
        rel_dir, abs_dir = stack.pop()
        try:
            it = os.scandir(abs_dir)
        except OSError:
            continue
        with it:
            for entry in it:
                rel = f"{rel_dir}/{entry.name}" if rel_dir else entry.name
                if entry.is_symlink():
                    continue
                if entry.is_dir(follow_symlinks=False):
                    stack.append((rel, entry.path))
                elif entry.is_file(follow_symlinks=False) and entry.name.endswith(".wat"):
                    wat_files.append(rel)
    wat_files.sort()
    return wat_files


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
            f"psl={sha256_file(os.path.join(dest, PSL_REL))}\n"
        ).encode("utf-8", "surrogateescape")
    )
    locales_dir = os.path.join(dest, "_locales")
    if os.path.isdir(locales_dir):
        h.update(b"locales:\n")
        for name in sorted(os.listdir(locales_dir)):
            msg_sha = sha256_file(os.path.join(locales_dir, name, "messages.json"))
            h.update(f"{name} {msg_sha}\n".encode("utf-8", "surrogateescape"))
    else:
        h.update(b"locales=absent\n")
    flags_dir = os.path.join(dest, FLAGS_REL)
    if os.path.isdir(flags_dir):
        h.update(b"flags:\n")
        for name in sorted(os.listdir(flags_dir)):
            h.update(f"{name}\n".encode("utf-8", "surrogateescape"))
    else:
        h.update(b"flags=absent\n")
    wat_files = list_wat_files(dest)
    if wat_files:
        h.update(b"wat:\n")
        for rel in wat_files:
            h.update(f"{rel}\n".encode("utf-8", "surrogateescape"))
    else:
        h.update(b"wat=absent\n")
    return h.hexdigest()


mode = sys.argv[1]
if mode == "check":
    key_file, src, dest, script_path, allowlist_path = sys.argv[2:7]
    in_key = input_key(src, dest, script_path, allowlist_path)
    src_locales = os.path.isdir(os.path.join(src, "_locales"))
    src_urlhaus = os.path.isfile(os.path.join(src, URLHAUS_REL))
    src_psl = os.path.isfile(os.path.join(src, PSL_REL))
    ready = (
        os.path.isfile(key_file)
        and os.path.isfile(os.path.join(dest, "manifest.json"))
        and os.path.isfile(os.path.join(dest, "SOURCE.txt"))
        and (not src_locales or os.path.isdir(os.path.join(dest, "_locales")))
        and (not src_urlhaus or os.path.isfile(os.path.join(dest, URLHAUS_REL)))
        and (not src_psl or os.path.isfile(os.path.join(dest, PSL_REL)))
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

    # Keep only the country flag PNGs referenced by js/i18n.js (unicodeFlagToImageSrc);
    # fail closed (prune nothing) if upstream changes the map format.
    removed_flags = 0
    flags_dir = os.path.join(dest, FLAGS_REL)
    referenced_flags = parse_referenced_flags(os.path.join(dest, I18N_REL))
    if referenced_flags is not None and os.path.isdir(flags_dir):
        for entry in sorted(os.scandir(flags_dir), key=lambda e: e.name):
            if (
                not entry.is_symlink()
                and entry.is_file(follow_symlinks=False)
                and entry.name.endswith(".png")
                and entry.name[:-4] not in referenced_flags
            ):
                os.unlink(entry.path)
                removed_flags += 1

    # Remove WebAssembly text source (.wat) files that sit beside their compiled .wasm binary;
    # Chromium loads only the .wasm files at runtime.
    removed_wat = 0
    for rel in list_wat_files(dest):
        wat_path = os.path.join(dest, rel)
        wasm_path = wat_path[:-4] + ".wasm"
        if not os.path.islink(wasm_path) and os.path.isfile(wasm_path):
            os.unlink(wat_path)
            removed_wat += 1

    compacted_locales = compact_locale_catalogs(locales_dir)
    psl_stripped = strip_psl_comments(os.path.join(dest, PSL_REL))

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
    if removed_flags or removed_wat:
        parts = []
        if removed_flags:
            parts.append(f"{removed_flags} unreferenced img/flags-of-the-world/*.png files")
        if removed_wat:
            parts.append(f"{removed_wat} compiled-to-wasm .wat text sources")
        change_block += (
            f"cmux changes (2026-12-27): {' and '.join(parts)} are removed\n"
            "(scripts/cmux-next/bundle-ublock.sh); the flags js/i18n.js references and the compiled\n"
            ".wasm binaries are kept.\n"
        )
    if compacted_locales or psl_stripped:
        parts = []
        if compacted_locales:
            parts.append(
                f"{compacted_locales} kept _locales/*/messages.json catalogs omit translator-only"
                ' "description" fields and whitespace'
            )
        if psl_stripped:
            parts.append(
                f"{PSL_REL} omits non-header // comments and blank lines"
                " (keeping the MPL-2.0 header and section markers)"
            )
        change_block += (
            f"cmux changes (2026-12-28): {' and '.join(parts)}\n"
            "(scripts/cmux-next/bundle-ublock.sh); runtime i18n strings and parsed public suffix\n"
            "rules are unchanged.\n"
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
    print(
        f"{removed} {'1' if urlhaus_note else '0'} {removed_flags} {removed_wat}"
        f" {compacted_locales} {'1' if psl_stripped else '0'}"
    )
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
read -r removed urlhaus_note removed_flags removed_wat compacted_locales psl_stripped < <(printf '%s\n' "$post_result")
summary="$removed locale catalogs removed"
[[ "$urlhaus_note" == 1 ]] && summary="$summary, URLhaus list entries removed"
(( removed_flags > 0 )) && summary="$summary, $removed_flags unreferenced flags removed"
(( removed_wat > 0 )) && summary="$summary, $removed_wat .wat sources removed"
(( compacted_locales > 0 )) && summary="$summary, $compacted_locales locale catalogs compacted"
[[ "$psl_stripped" == 1 ]] && summary="$summary, public suffix list comments stripped"
echo "bundled uBlock Origin from $src ($summary)"
