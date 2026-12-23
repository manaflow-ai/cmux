#!/usr/bin/env bash
# Xcode "Bundle Ghostty resources" phase of the cmux-next target: copies the
# Ghostty themes, terminfo (plus cmux's overlay), and shell integration into
# <app>/Contents/Resources, where GhosttyRuntime points GHOSTTY_RESOURCES_DIR.
#
# Ghostty's files come from ghostty-next, the Ghostty that GhosttyNextKit and
# libghostty-vt build from (the cmux-tui daemon embeds the same shell
# integration scripts). The cmux-next app ships no Ghostty CLI helper yet.
# Sources, in order:
#   ghostty-next/zig-out/share/{ghostty,terminfo}  (a local zig build), else
#   Resources/ghostty/{themes,terminfo}             (checked in),
#   Resources/cmux-themes (cmux's own themes, added to ghostty/themes),
#   Resources/terminfo-overlay, ghostty-next/src/shell-integration,
#   Resources/shell-integration.
set -euo pipefail

script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
dest="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
share="${SRCROOT:?}/ghostty-next/zig-out/share"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ghostty-resources.stamp"
key_file="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ghostty-resources.input-key"
on_exit() {
  status=$?
  if (( status == 0 )); then
    mkdir -p "$(dirname "$stamp")"
    printf 'completed\n' > "$stamp"
  fi
  exit "$status"
}
trap on_exit EXIT
rm -f "$stamp"

# Single-process tree hashing: replaces 11x hash_dir_tree subshells (~154
# find/sort/xargs/shasum/awk forks and 33 tree walks on every warm build) with
# one python3 -I call using os.scandir + C hashlib.sha256.
ghostty_cache_eval() {
  python3 -I - "$@" <<'PY'
import hashlib
import os
import sys

CHUNK = 65536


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


def hash_dir_tree(root: str) -> str:
    if not root or not os.path.isdir(root):
        return "absent"
    dirs = ["."]
    links = []
    files = []
    stack = [("", root)]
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
    h.update(b"dirs:\n")
    for d in dirs:
        h.update(d.encode("utf-8", "surrogateescape"))
        h.update(b"\n")
    h.update(b"links:\n")
    for rel_dot, target in links:
        h.update(f"{rel_dot} -> {target}\n".encode("utf-8", "surrogateescape"))
    h.update(b"files:\n")
    for rel_dot, full_path in files:
        fh = hashlib.sha256()
        with open(full_path, "rb") as f:
            while True:
                buf = f.read(CHUNK)
                if not buf:
                    break
                fh.update(buf)
        h.update(f"{fh.hexdigest()}  {rel_dot}\n".encode("utf-8", "surrogateescape"))
    return h.hexdigest()


def output_sig(dest: str) -> str:
    h = hashlib.sha256()
    for sub in ("ghostty", "terminfo", "shell-integration", "cmux-cli-path"):
        p = os.path.join(dest, sub)
        if os.path.isdir(p) and not os.path.islink(p):
            line = f"{sub}=dir:{hash_dir_tree(p)}\n"
        elif os.path.lexists(p):
            line = f"{sub}=non-dir\n"
        else:
            line = f"{sub}=absent\n"
        h.update(line.encode("utf-8", "surrogateescape"))
    return h.hexdigest()


mode = sys.argv[1]
if mode == "check":
    key_file, script_path, dest = sys.argv[2], sys.argv[3], sys.argv[4]
    names = ("ghostty", "cmux_themes", "ghostty_shell", "terminfo", "terminfo_overlay", "shell", "cli_path")
    srcs = sys.argv[5 : 5 + len(names)]
    ih = hashlib.sha256()
    ih.update(f"v=1\ndest={dest}\nscript={sha256_file(script_path)}\n".encode("utf-8", "surrogateescape"))
    for name, src_dir in zip(names, srcs):
        ih.update(f"{name}={src_dir}:{hash_dir_tree(src_dir)}\n".encode("utf-8", "surrogateescape"))
    in_key = ih.hexdigest()
    if os.path.isfile(key_file):
        try:
            cached = open(key_file, "r", encoding="utf-8", errors="replace").read().strip()
        except OSError:
            cached = ""
        if cached.startswith(in_key + " ") and cached == f"{in_key} {output_sig(dest)}":
            print("MATCH")
            raise SystemExit(0)
    print(f"MISS {in_key}")
elif mode == "write":
    key_file, in_key, dest = sys.argv[2], sys.argv[3], sys.argv[4]
    parent = os.path.dirname(key_file)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp_path = f"{key_file}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(f"{in_key} {output_sig(dest)}\n")
    os.replace(tmp_path, key_file)
else:
    raise SystemExit(f"unknown mode: {mode}")
PY
}

ghostty_src=""
if [[ -d "$share/ghostty" ]]; then
  ghostty_src="$share/ghostty"
elif [[ -d "$SRCROOT/Resources/ghostty" ]]; then
  ghostty_src="$SRCROOT/Resources/ghostty"
fi
cmux_themes_src=""
[[ -d "$SRCROOT/Resources/cmux-themes" ]] && cmux_themes_src="$SRCROOT/Resources/cmux-themes"
ghostty_shell_src=""
[[ -d "$SRCROOT/ghostty-next/src/shell-integration" ]] && ghostty_shell_src="$SRCROOT/ghostty-next/src/shell-integration"
terminfo_src=""
if [[ -d "$share/terminfo" ]]; then
  terminfo_src="$share/terminfo"
elif [[ -d "$SRCROOT/Resources/ghostty/terminfo" ]]; then
  terminfo_src="$SRCROOT/Resources/ghostty/terminfo"
fi
terminfo_overlay_src=""
[[ -d "$SRCROOT/Resources/terminfo-overlay" ]] && terminfo_overlay_src="$SRCROOT/Resources/terminfo-overlay"
shell_src=""
[[ -d "$SRCROOT/Resources/shell-integration" ]] && shell_src="$SRCROOT/Resources/shell-integration"
cli_path_src=""
[[ -d "$SRCROOT/Resources/cmux-cli-path" ]] && cli_path_src="$SRCROOT/Resources/cmux-cli-path"

# Warm builds skip the five rsync --delete passes and both overlay loops when
# all source trees, this script, and the bundled output trees are unchanged.
# The key lives outside the app bundle so code signing sees no extra files.
cache_status="$(ghostty_cache_eval check "$key_file" "$script_path" "$dest" \
  "$ghostty_src" "$cmux_themes_src" "$ghostty_shell_src" \
  "$terminfo_src" "$terminfo_overlay_src" "$shell_src" "$cli_path_src")"
if [[ "$cache_status" == "MATCH" ]]; then
  echo "Ghostty resources: unchanged ($dest)"
  exit 0
fi
input_key="${cache_status#MISS }"
rm -f "$key_file"

# Keep all declared resource directories present even when a source tree is
# unavailable, so the dependency-analysis output is stable for optional hosts.
for sub in ghostty terminfo shell-integration cmux-cli-path; do
  if [[ -e "$dest/$sub" && ! -d "$dest/$sub" ]] || [[ -L "$dest/$sub" ]]; then
    rm -f "$dest/$sub"
  fi
  mkdir -p "$dest/$sub"
done

sync_dir() {
  local src="$1" dst="$2"
  # File-system synchronized groups can materialize a same-named resource
  # before this legacy script runs. Replace that placeholder with the
  # directory this phase owns.
  if [[ -e "$dst" && ! -d "$dst" ]]; then
    rm -f "$dst"
  fi
  mkdir -p "$dst"
  rsync -a --delete "$src/" "$dst/"
}

if [[ -d "$share/ghostty" ]]; then
  sync_dir "$share/ghostty" "$dest/ghostty"
elif [[ -d "$SRCROOT/Resources/ghostty" ]]; then
  sync_dir "$SRCROOT/Resources/ghostty" "$dest/ghostty"
else
  rm -rf "$dest/ghostty"
  echo "warning: no Ghostty resources found; themes will not resolve"
fi
# cmux's own themes sit next to Ghostty's, so `theme = <name>` and every
# picker find them. They never replace a Ghostty theme of the same name.
if [[ -d "$SRCROOT/Resources/cmux-themes" ]]; then
  mkdir -p "$dest/ghostty/themes"
  theme_list="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ghostty-resources.cmux-themes.list"
  if [[ -f "$theme_list" ]]; then
    while IFS= read -r relative; do
      [[ -n "$relative" ]] && rm -f "$dest/ghostty/themes/$relative"
    done < "$theme_list"
  fi
  : > "$theme_list"
  while IFS= read -r relative; do
    printf '%s\n' "$relative" >> "$theme_list"
  done < <(cd "$SRCROOT/Resources/cmux-themes" && find . -type f -print | sed 's#^\./##')
  rsync -a --ignore-existing "$SRCROOT/Resources/cmux-themes/" "$dest/ghostty/themes/"
else
  theme_list="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ghostty-resources.cmux-themes.list"
  if [[ -f "$theme_list" ]]; then
    while IFS= read -r relative; do
      [[ -n "$relative" ]] && rm -f "$dest/ghostty/themes/$relative"
    done < "$theme_list"
    rm -f "$theme_list"
  fi
fi

if [[ -d "$SRCROOT/ghostty-next/src/shell-integration" ]]; then
  sync_dir "$SRCROOT/ghostty-next/src/shell-integration" "$dest/ghostty/shell-integration"
else
  rm -rf "$dest/ghostty/shell-integration"
  echo "warning: no ghostty-next/src/shell-integration; shells start without Ghostty's integration"
fi

if [[ -d "$share/terminfo" ]]; then
  sync_dir "$share/terminfo" "$dest/terminfo"
elif [[ -d "$SRCROOT/Resources/ghostty/terminfo" ]]; then
  sync_dir "$SRCROOT/Resources/ghostty/terminfo" "$dest/terminfo"
else
  rm -rf "$dest/terminfo"
fi
if [[ -d "$SRCROOT/Resources/terminfo-overlay" ]]; then
  mkdir -p "$dest/terminfo"
  overlay_list="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ghostty-resources.terminfo-overlay.list"
  if [[ -f "$overlay_list" ]]; then
    while IFS= read -r relative; do
      [[ -n "$relative" ]] && rm -f "$dest/terminfo/$relative"
    done < "$overlay_list"
  fi
  : > "$overlay_list"
  while IFS= read -r relative; do
    printf '%s\n' "$relative" >> "$overlay_list"
  done < <(cd "$SRCROOT/Resources/terminfo-overlay" && find . -type f -print | sed 's#^\./##')
  rsync -a "$SRCROOT/Resources/terminfo-overlay/" "$dest/terminfo/"
else
  overlay_list="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-ghostty-resources.terminfo-overlay.list"
  if [[ -f "$overlay_list" ]]; then
    while IFS= read -r relative; do
      [[ -n "$relative" ]] && rm -f "$dest/terminfo/$relative"
    done < "$overlay_list"
    rm -f "$overlay_list"
  fi
fi

if [[ -d "$SRCROOT/Resources/shell-integration" ]]; then
  sync_dir "$SRCROOT/Resources/shell-integration" "$dest/shell-integration"
else
  rm -rf "$dest/shell-integration"
fi
# Keeps the bundled `cmux` first on PATH after the user's startup files
# (BundledCLIEnvironment.swift).
if [[ -d "$SRCROOT/Resources/cmux-cli-path" ]]; then
  sync_dir "$SRCROOT/Resources/cmux-cli-path" "$dest/cmux-cli-path"
else
  rm -rf "$dest/cmux-cli-path"
fi
ghostty_cache_eval write "$key_file" "$input_key" "$dest"
echo "bundled Ghostty resources into $dest"
