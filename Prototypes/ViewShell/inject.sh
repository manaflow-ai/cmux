#!/usr/bin/env bash
# Live code patch (README.md, "Live code"): compiles the edited Swift files of the view shell
# against its Debug build's settings, links only those files into a dylib, signs it, and drops it
# into the live folder a running `cmux-view-shell --live DIR` watches. The shell interposes the
# patch's functions and redraws: no relaunch. Run it where the shell runs, or compile on a fleet
# Mac and copy the dylib into the folder (it is the same file either way).
#
#   Prototypes/ViewShell/inject.sh --live ~/.cache/cmux-view-shell/live Sources/ViewShell/Badge.swift
#
# The patch also takes, with no need to name them, every Swift file of the module the running
# build did not compile (a new file: its types and functions live only in the patch, and the
# edited files that use them link against them there) and every file changed since that build
# (an earlier patch's file, so each patch holds all of the new code and none of it goes stale).
# The build is the package's Debug build (`.build/debug`); CMUX_VIEW_SHELL_BUILD names another.
#
# CMUX_LIVE_CODE_SIGN_IDENTITY signs with that identity (a Developer ID for a signed host);
# the default is ad hoc, which an unsigned Debug shell accepts.
set -euo pipefail

package="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
live=""
files=()
while (($#)); do
  case "$1" in
    --live) live="$2"; shift 2 ;;
    *) files+=("$1"); shift ;;
  esac
done
if [[ -z "$live" || ${#files[@]} -eq 0 ]]; then
  echo "usage: inject.sh --live DIR FILE.swift..." >&2
  exit 64
fi

sources="$package/Sources/ViewShell"
target="$(uname -m)-apple-macos14.0"
work="$(mktemp -d "${TMPDIR:-/tmp}/cmux-view-shell-patch.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# No python3 or perl on the hot path (each start is tens of ms, on a loop whose floor is ~250 ms: goal
# dev-loop-ceiling, swift_inject). bash 5's clock where there is one, else date's seconds.
started="${EPOCHREALTIME:-$(date +%s)}"
patch="patch-${started%.*}-$$.dylib"
# A cache key: md5 (a small binary on macOS) where it is, else shasum (perl, slower to start).
key_of() {
  if command -v md5 >/dev/null 2>&1; then md5 -q; else shasum -a 256 | cut -c1-32; fi
}
developer="$(xcode-select -p 2>/dev/null || true)"

all=("$sources"/*.swift)
# What the running build compiled (an object per file in `ViewShell.build`) and when: a file with
# no object is new, and one newer than the executable changed since.
build="${CMUX_VIEW_SHELL_BUILD:-$package/.build/debug}"
compiled="$build/ViewShell.build"
executable="$build/cmux-view-shell"
names=()
for file in "${files[@]}"; do name="${file##*/}"; names+=("${name%.swift}"); done
if [[ -d "$compiled" && -f "$executable" ]]; then
  for file in "${all[@]}"; do
    name="${file##*/}"; name="${name%.swift}"
    why=""
    if [[ ! -f "$compiled/$name.swift.o" ]]; then why="new since the build"
    elif [[ "$file" -nt "$executable" ]]; then why="changed since the build"; fi
    [[ -n "$why" && " ${names[*]} " != *" $name "* ]] || continue
    names+=("$name")
    echo "inject.sh: also $name.swift ($why)"
  done
else
  echo "inject.sh: no Debug build at $build; the patch holds only the files named" >&2
fi
objects=()
for name in "${names[@]}"; do
  [[ "$name" == main || "$name" == LiveCode ]] && { echo "inject.sh: $name.swift holds the shell's own loop; rebuild for it" >&2; exit 65; }
  objects+=("$work/$name.o")
done

# The module's every file, as SwiftPM's Debug build compiles it, but only the patch's files' frontend jobs run
# (patch_compile.py): the driver's plan for this toolchain, these flags and this file list is kept, so neither the
# driver nor the other files' jobs run each time. Anything the plan cannot do falls back to the whole compile.
flags=(-module-name ViewShell -target "$target" -Onone -g -enable-testing -DDEBUG -DSWIFT_PACKAGE -swift-version 6)
plans="${XDG_CACHE_HOME:-$HOME/.cache}/cmux-view-shell/plans"
key="$(printf '%s\n' "${DEVELOPER_DIR:-}" "$developer" "${flags[@]}" "${all[@]}" | key_of)"
plan="$plans/$key.txt"
if [[ ! -s "$plan" ]]; then
  mkdir -p "$plans"
  (cd "$work" && xcrun swiftc -c "${all[@]}" "${flags[@]}" -###) >"$plan.$$" 2>&1 && mv "$plan.$$" "$plan" \
    || rm -f "$plan.$$"
fi
status=0
python3 "$package/patch_compile.py" --plan "$plan" --work "$work" "${names[@]}" || status=$?
if ((status == 3)); then
  echo "inject.sh: the kept compile plan does not cover ${names[*]}; compiling the whole module" >&2
  rm -f "$plan"
  (cd "$work" && xcrun swiftc -c "${all[@]}" "${flags[@]}")
elif ((status)); then
  exit "$status"
fi

# The link, the same way: the driver's plan for linking these objects is kept per toolchain, target and file set
# (patch_compile.py --link-plan writes it once, NUL-separated, with @WORK@ for this run's folder), and only its
# linker job runs here, straight from bash. `xcrun swiftc -emit-library` ran xcrun's lookup and the driver around
# that same job each time: 168 ms where the job alone takes 118 (goal dev-loop-ceiling, swift_inject on a fleet Mac).
# A plan that is not one linker job, or a job that fails, falls back to the driver (and drops the kept plan).
link_flags=(-target "$target" -module-name ViewShellPatch -Xlinker -undefined -Xlinker dynamic_lookup)
link_key="$(printf '%s\n' "${DEVELOPER_DIR:-}" "$developer" "${link_flags[@]}" "${names[@]}" | key_of)"
link_plan="$plans/link-$link_key.argv"
if [[ ! -s "$link_plan" ]]; then
  mkdir -p "$plans"
  (cd "$work" && xcrun swiftc -emit-library "${objects[@]}" -o "$work/patch.dylib" "${link_flags[@]}" -###) >"$work/link-plan.txt" 2>&1 \
    && python3 "$package/patch_compile.py" --link-plan "$work/link-plan.txt" --work "$work" --out "$link_plan.$$" \
    && mv "$link_plan.$$" "$link_plan" || rm -f "$link_plan.$$"
fi
linked=0
if [[ -s "$link_plan" ]]; then
  job=()
  while IFS= read -r -d '' arg; do job+=("${arg//@WORK@/$work}"); done <"$link_plan"
  if ((${#job[@]})) && "${job[@]}"; then linked=1; else rm -f "$link_plan"; fi
fi
if ((!linked)); then
  xcrun swiftc -emit-library "${objects[@]}" -o "$work/patch.dylib" "${link_flags[@]}"
fi
codesign --force --sign "${CMUX_LIVE_CODE_SIGN_IDENTITY:--}" "$work/patch.dylib" 2>/dev/null
mkdir -p "$live"
# Move into place in one step, so the shell never reads a half-written file.
mv "$work/patch.dylib" "$live/.$patch" && mv "$live/.$patch" "$live/$patch"
echo "inject.sh: $live/$patch (started=$started)"
