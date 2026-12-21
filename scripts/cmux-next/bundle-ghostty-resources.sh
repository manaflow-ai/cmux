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

sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

sha256_file() {
  if [[ -f "$1" ]]; then
    sha256_stdin < "$1"
  else
    printf 'missing\n'
  fi
}

hash_dir_tree() {
  local dir="$1" hash_cmd="sha256sum"
  if [[ -z "$dir" || ! -d "$dir" ]]; then
    printf 'absent\n'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    hash_cmd="shasum -a 256"
  fi
  {
    printf 'dirs:\n'
    (cd "$dir" && find . -type d -print0 | LC_ALL=C sort -z | tr '\0' '\n')
    printf 'links:\n'
    (cd "$dir" && find . -type l -exec sh -c 'for l do printf "%s -> %s\n" "$l" "$(readlink "$l")"; done' _ {} + 2>/dev/null | LC_ALL=C sort || true)
    printf 'files:\n'
    (cd "$dir" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sh -c 'if [ "$#" -gt 0 ]; then exec '"$hash_cmd"' "$@"; fi' _)
  } | sha256_stdin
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

ghostty_input_key() {
  {
    printf 'v=1\n'
    printf 'dest=%s\n' "$dest"
    printf 'script=%s\n' "$(sha256_file "$script_path")"
    printf 'ghostty=%s:%s\n' "$ghostty_src" "$(hash_dir_tree "$ghostty_src")"
    printf 'cmux_themes=%s:%s\n' "$cmux_themes_src" "$(hash_dir_tree "$cmux_themes_src")"
    printf 'ghostty_shell=%s:%s\n' "$ghostty_shell_src" "$(hash_dir_tree "$ghostty_shell_src")"
    printf 'terminfo=%s:%s\n' "$terminfo_src" "$(hash_dir_tree "$terminfo_src")"
    printf 'terminfo_overlay=%s:%s\n' "$terminfo_overlay_src" "$(hash_dir_tree "$terminfo_overlay_src")"
    printf 'shell=%s:%s\n' "$shell_src" "$(hash_dir_tree "$shell_src")"
    printf 'cli_path=%s:%s\n' "$cli_path_src" "$(hash_dir_tree "$cli_path_src")"
  } | sha256_stdin
}

ghostty_output_sig() {
  local sub
  {
    for sub in ghostty terminfo shell-integration cmux-cli-path; do
      if [[ -d "$dest/$sub" && ! -L "$dest/$sub" ]]; then
        printf '%s=dir:%s\n' "$sub" "$(hash_dir_tree "$dest/$sub")"
      elif [[ -e "$dest/$sub" || -L "$dest/$sub" ]]; then
        printf '%s=non-dir\n' "$sub"
      else
        printf '%s=absent\n' "$sub"
      fi
    done
  } | sha256_stdin
}

# Warm builds skip the five rsync --delete passes and both overlay loops when
# all source trees, this script, and the bundled output trees are unchanged.
# The key lives outside the app bundle so code signing sees no extra files.
input_key="$(ghostty_input_key)"
if [[ -f "$key_file" ]]; then
  cached_pair="$(cat "$key_file" 2>/dev/null || true)"
  if [[ "$cached_pair" == "$input_key $(ghostty_output_sig)" ]]; then
    echo "Ghostty resources: unchanged ($dest)"
    exit 0
  fi
fi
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
mkdir -p "$(dirname "$key_file")"
tmp_key="$(mktemp "$(dirname "$key_file")/.bundle-ghostty-resources.key.XXXXXX")"
printf '%s %s\n' "$input_key" "$(ghostty_output_sig)" > "$tmp_key"
mv -f "$tmp_key" "$key_file"
echo "bundled Ghostty resources into $dest"
