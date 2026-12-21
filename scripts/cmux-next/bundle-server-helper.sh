#!/usr/bin/env bash
# The cmux server's launchd jobs (plans/cmux-next/server.md 4.3, 9.4):
#
#   Contents/Resources/libexec/cmux-server-helper           the helper (root, launchd)
#   Contents/Library/LaunchDaemons/com.cmux.server.helper.plist
#   Contents/Library/LaunchAgents/com.cmux.server.plist     the server (`cmux host run`)
#   Contents/Library/LaunchAgents/com.cmux.launch-preread.plist  the login-time pre-read (stamp_preread)
#   Contents/Library/LaunchAgents/com.cmux.mobile-standby.plist  starting cmux from a phone (stamp_standby)
#
# Two modes:
#   bundle-server-helper.sh                 Xcode phase "Bundle server helper": compiles the
#                                           helper into the built app, then stamps it.
#   bundle-server-helper.sh --stamp <app>   writes (or removes) both plists from the
#                                           app's FINAL CFBundleIdentifier. scripts/sign-cmux-bundle.sh
#                                           runs it before signing, because nightly and RC builds
#                                           change the bundle id after the build (prepare_variant)
#                                           and release jobs install the cmux CLI after the build.
#
# The app registers the helper plist with SMAppService.daemon and the server
# plist with SMAppService.agent (ServerLaunchAgent); the user approves them once
# in System Settings > Login Items. Each plist names a per-build label
# (`<bundle id>.server-helper`, `<bundle id>.server`), so each build has its own
# jobs. The helper gets `--app <bundle id>` and serves only the app that carries
# it, signed by the helper's own team. Stable builds (com.cmuxterm.app) carry
# neither: the server actions are DEV and NIGHTLY only. Tagged DEV builds are
# signed ad hoc by scripts/reload.sh, so their helper refuses every client (by
# design); the helper path is testable only in a team-signed build.
#
# The server agent runs the bundled cmux CLI (Contents/Resources/bin/cmux, put
# there by "Bundle cmux-tui" or by install-cmux-tui-client.sh) as the frozen
# unit command `cmux host run --mode user`. A bundle without that binary gets no agent
# plist, so the app reports that the server is not in this build. The plist
# holds no environment, no secrets and no per-user path (it is sealed in a
# bundle every user of the Mac shares; launchd does not expand `~`), so it sets
# no StandardOutPath: `cmux host run` writes its own log under the server
# state folder. KeepAlive {SuccessfulExit: false} restarts the job only after
# a failure, at most once per ThrottleInterval (10 s); a CLI without `host run`
# fails, so the app registers the agent only behind the Debug Settings switch
# `server.agent.allowRegister` (off by default) until the server stack ships.
#
# The helper is compiled with swiftc from Packages/macOS/CmuxNext/Sources/
# CmuxNextServerHelper (its only package dependency, CmuxNextCompat, is compiled
# first the same way, Mutex.swift only: Atomic.swift needs swift-atomics, which
# the helper does not use) and CmuxNextServerHelperDaemon/
# main.swift, one slice per arch in $ARCHS: resolving the whole CmuxNext package
# for one small executable would fetch every remote dependency inside the phase.
# scripts/sign-cmux-bundle-helpers.sh signs it for Developer ID with no
# entitlements; here it gets the build's identity. Its identifier is
# cmux-server-helper (the file name) in both places. The plists are resources
# sealed by the app signature; they carry no signature of their own.
set -euo pipefail
# ASCII collation in every locale: the bundle-id regex below must not accept
# non-ASCII letters through a locale's character classes or ranges.
export LC_ALL=C

# Writes or removes both plists for the app at $1 from its bundle id.
# $2 = "build" (the Xcode phase): a Release build is built as com.cmuxterm.app and
# may still become NIGHTLY or RC, so it keeps the jobs; only the signing stamp
# (no $2) drops them from a stable bundle.
stamp() {
  local app="$1" phase="${2:-sign}" contents bundle_id drop=0
  contents="$app/Contents"
  # The Xcode phase uses the build's own bundle id: Xcode may write the
  # processed Info.plist after the script phases (a rebuild of an existing
  # tag found none). Signing reads the final id from the finished bundle.
  if [[ "$phase" == "build" && -n "${PRODUCT_BUNDLE_IDENTIFIER:-}" ]]; then
    bundle_id="$PRODUCT_BUNDLE_IDENTIFIER"
  else
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$contents/Info.plist")"
  fi
  [[ "$bundle_id" == "com.cmuxterm.app" && "$phase" != "build" ]] && drop=1
  if [[ "$drop" == 0 && ! "$bundle_id" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$ ]]; then
    echo "error: bundle-server-helper: bundle id '$bundle_id' is not a plain reverse-DNS name" >&2
    return 1
  fi
  stamp_helper "$contents" "$bundle_id" "$drop"
  stamp_agent "$contents" "$bundle_id" "$drop"
  stamp_preread "$contents" "$bundle_id"
  stamp_standby "$contents" "$bundle_id"
}

# Starts a plist at $1.tmp with Label $2, BundleProgram $3 (relative to the app
# bundle, as SMAppService requires) and AssociatedBundleIdentifiers [$4].
plist_begin() {
  plutil -create xml1 "$1.tmp"
  plutil -insert Label -string "$2" "$1.tmp"
  plutil -insert BundleProgram -string "$3" "$1.tmp"
  plutil -insert AssociatedBundleIdentifiers -array "$1.tmp"
  plutil -insert AssociatedBundleIdentifiers -string "$4" -append "$1.tmp"
  plutil -insert ProgramArguments -array "$1.tmp"
}

plist_commit() {
  plutil -lint "$1.tmp" >/dev/null
  mv -f "$1.tmp" "$1"
}

stamp_helper() {
  local contents="$1" bundle_id="$2" drop="$3" helper plist label
  helper="$contents/Resources/libexec/cmux-server-helper"
  plist="$contents/Library/LaunchDaemons/com.cmux.server.helper.plist"
  if [[ "$drop" == 1 || ! -e "$helper" ]]; then
    rm -f "$helper" "$plist"
    rmdir "$contents/Library/LaunchDaemons" 2>/dev/null || true
    echo "bundle-server-helper: no server helper in $bundle_id"
    return 0
  fi
  label="$bundle_id.server-helper"
  mkdir -p "$(dirname "$plist")"
  plist_begin "$plist" "$label" "Contents/Resources/libexec/cmux-server-helper" "$bundle_id"
  plutil -insert ProgramArguments -string "cmux-server-helper" -append "$plist.tmp"
  plutil -insert ProgramArguments -string "--app" -append "$plist.tmp"
  plutil -insert ProgramArguments -string "$bundle_id" -append "$plist.tmp"
  plutil -insert MachServices -dictionary "$plist.tmp"
  plutil -insert "MachServices.${label//./\\.}" -bool YES "$plist.tmp"
  plist_commit "$plist"
  echo "bundle-server-helper: $label"
}

stamp_agent() {
  local contents="$1" bundle_id="$2" drop="$3" program="Contents/Resources/bin/cmux" plist label
  plist="$contents/Library/LaunchAgents/com.cmux.server.plist"
  if [[ "$drop" == 1 || ! -f "${contents%/Contents}/$program" ]]; then
    rm -f "$plist"
    rmdir "$contents/Library/LaunchAgents" 2>/dev/null || true
    echo "bundle-server-helper: no server agent in $bundle_id"
    return 0
  fi
  label="$bundle_id.server"
  mkdir -p "$(dirname "$plist")"
  plist_begin "$plist" "$label" "$program" "$bundle_id"
  plutil -insert ProgramArguments -string "$program" -append "$plist.tmp"
  plutil -insert ProgramArguments -string host -append "$plist.tmp"
  plutil -insert ProgramArguments -string run -append "$plist.tmp"
  # The mode is an argument: launchd passes a plist environment to every child
  # of the job, including the user's shells.
  plutil -insert ProgramArguments -string --mode -append "$plist.tmp"
  plutil -insert ProgramArguments -string user -append "$plist.tmp"
  plutil -insert RunAtLoad -bool YES "$plist.tmp"
  # Restart only after a failure: a clean exit (the host was disabled) stays
  # down. ThrottleInterval spaces restarts of a failing binary.
  plutil -insert KeepAlive -dictionary "$plist.tmp"
  plutil -insert KeepAlive.SuccessfulExit -bool NO "$plist.tmp"
  plutil -insert ThrottleInterval -integer 10 "$plist.tmp"
  # Standard, not Background: the job hosts the user's terminals and app
  # servers, which must not run under background CPU and I/O limits. Same as
  # cmux-server-core's app_service_agent_plist, which writes this plist byte for
  # byte (golden: cmux-tui/crates/cmux-server-core/tests/fixtures/app-service-agent.plist).
  plutil -insert ProcessType -string Standard "$plist.tmp"
  plist_commit "$plist"
  echo "bundle-server-helper: $label"
}

# The login-time pre-read (app.backgroundReady = warmAtLogin, off by default):
# Contents/Library/LaunchAgents/com.cmux.launch-preread.plist runs the bundled
# Contents/Resources/bin/cmux-launch-preread (placed by "Bundle cmux-tui")
# once at load, which is login once the app registered it
# (BackgroundReadyPrereadAgent, only while the setting says so). It reads the
# app's code into the page cache, bounded by bytes and time, and exits, so
# no KeepAlive: nothing stays running. Background CPU and low-priority I/O,
# and Nice, so it never competes with the person's own login. Label
# `<bundle id>.launch-preread` (cmux-background-ready's preread_agent_label):
# each build has its own. Every channel carries it when the reader is
# bundled (it is opt-in, so stable too); a bundle without the reader gets no
# plist and the app reports the pre-read is not in this build. No
# StandardOutPath: the reader writes its one line to the system log too.
stamp_preread() {
  local contents="$1" bundle_id="$2" program="Contents/Resources/bin/cmux-launch-preread" plist label
  plist="$contents/Library/LaunchAgents/com.cmux.launch-preread.plist"
  if [[ ! -f "${contents%/Contents}/$program" ]]; then
    rm -f "$plist"
    rmdir "$contents/Library/LaunchAgents" 2>/dev/null || true
    echo "bundle-server-helper: no launch pre-read in $bundle_id"
    return 0
  fi
  label="$bundle_id.launch-preread"
  mkdir -p "$(dirname "$plist")"
  plist_begin "$plist" "$label" "$program" "$bundle_id"
  plutil -insert ProgramArguments -string "$program" -append "$plist.tmp"
  plutil -insert RunAtLoad -bool YES "$plist.tmp"
  plutil -insert ProcessType -string Background "$plist.tmp"
  plutil -insert LowPriorityIO -bool YES "$plist.tmp"
  plutil -insert Nice -integer 10 "$plist.tmp"
  plist_commit "$plist"
  echo "bundle-server-helper: $label"
}

# Starting cmux from a phone (mobile.startFromPhone, off by default; cmux-next-ios PROTOCOL.md and
# SECURITY.md "Starting cmux from a phone"): Contents/Library/LaunchAgents/com.cmux.mobile-standby.plist
# runs the bundled Contents/Resources/bin/cmux-mobile-host as `standby --bundle-id <bundle id>` at load
# (login, once the app registered it: MobileStandbyAgent, only while the setting applies) and after a
# failure. The helper holds only the standby key in
# ~/Library/Application Support/cmux-mobile-standby/<bundle id>; it keeps this Mac listed for paired
# phones while the app is not open and starts the app hidden (open -g -j) for a paired phone's signed
# request. Its folder empty (the setting off), it holds no socket. Background, so it never competes
# with the person's work. Label `<bundle id>.mobile-standby`: each build has its own, and every
# channel carries it when hostd is bundled (it is opt-in). No StandardOutPath: the helper logs to the
# system log and records each wake in its folder.
stamp_standby() {
  local contents="$1" bundle_id="$2" program="Contents/Resources/bin/cmux-mobile-host" plist label
  plist="$contents/Library/LaunchAgents/com.cmux.mobile-standby.plist"
  if [[ ! -f "${contents%/Contents}/$program" ]]; then
    rm -f "$plist"
    rmdir "$contents/Library/LaunchAgents" 2>/dev/null || true
    echo "bundle-server-helper: no mobile standby helper in $bundle_id"
    return 0
  fi
  label="$bundle_id.mobile-standby"
  mkdir -p "$(dirname "$plist")"
  plist_begin "$plist" "$label" "$program" "$bundle_id"
  plutil -insert ProgramArguments -string "$program" -append "$plist.tmp"
  plutil -insert ProgramArguments -string standby -append "$plist.tmp"
  plutil -insert ProgramArguments -string --bundle-id -append "$plist.tmp"
  plutil -insert ProgramArguments -string "$bundle_id" -append "$plist.tmp"
  plutil -insert RunAtLoad -bool YES "$plist.tmp"
  plutil -insert KeepAlive -dictionary "$plist.tmp"
  plutil -insert KeepAlive.SuccessfulExit -bool NO "$plist.tmp"
  plutil -insert ThrottleInterval -integer 10 "$plist.tmp"
  plutil -insert ProcessType -string Background "$plist.tmp"
  plist_commit "$plist"
  echo "bundle-server-helper: $label"
}

if [[ "${1:-}" == "--stamp" ]]; then
  stamp "${2:?usage: bundle-server-helper.sh --stamp <app>}"
  exit 0
fi

app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
helper="$app/Contents/Resources/libexec/cmux-server-helper"

root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
sources="$root/Packages/macOS/CmuxNext/Sources"
sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

hash_file() {
  sha256_stdin < "$1"
}

if [[ -n "${TARGET_TEMP_DIR:-}" ]]; then
  work="$TARGET_TEMP_DIR/server-helper"
else
  tmp_work_root="$(mktemp -d)"
  trap 'rm -rf "$tmp_work_root"' EXIT
  work="$tmp_work_root/server-helper"
fi
mkdir -p "$work"
min_macos="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
optimize="-O"
[[ "${CONFIGURATION:-Debug}" == "Debug" ]] && optimize="-Onone"
swift_flags=(
  -swift-version 6
  -enable-upcoming-feature NonisolatedNonsendingByDefault
  -enable-upcoming-feature InferIsolatedConformances
  -enable-upcoming-feature ExistentialAny
  -enable-upcoming-feature InternalImportsByDefault
  "$optimize"
)

archs="${ARCHS:-$(uname -m)}"
build_key="$(
  {
    printf 'v1\narchs=%s\nmin=%s\nopt=%s\nscript=%s\n' \
      "$archs" "$min_macos" "$optimize" "$(hash_file "${BASH_SOURCE[0]}")"
    xcrun swiftc --version 2>&1 || true
    xcrun --sdk macosx --show-sdk-version 2>/dev/null || true
    printf 'compat=%s\n' "$(hash_file "$sources/CmuxNextCompat/Mutex.swift")"
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      printf 'helper=%s:%s\n' "$(basename "$f")" "$(hash_file "$f")"
    done < <(for f in "$sources"/CmuxNextServerHelper/*.swift; do printf '%s\n' "$f"; done | LC_ALL=C sort)
    printf 'daemon=%s\n' "$(hash_file "$sources/CmuxNextServerHelperDaemon/main.swift")"
  } | sha256_stdin
)"
cached_bin="$work/cmux-server-helper-$build_key"
if [[ ! -f "$cached_bin" ]]; then
  rm -f "$work"/cmux-server-helper-*
  slices=()
  for arch in $archs; do
    out="$work/$arch"
    rm -rf "$out"
    mkdir -p "$out"
    target="$arch-apple-macos$min_macos"
    xcrun swiftc "${swift_flags[@]}" -target "$target" -parse-as-library \
      -module-name CmuxNextCompat -emit-module -emit-module-path "$out/CmuxNextCompat.swiftmodule" \
      -emit-library -static -o "$out/libCmuxNextCompat.a" \
      "$sources"/CmuxNextCompat/Mutex.swift
    xcrun swiftc "${swift_flags[@]}" -target "$target" -parse-as-library \
      -I "$out" \
      -module-name CmuxNextServerHelper -emit-module -emit-module-path "$out/CmuxNextServerHelper.swiftmodule" \
      -emit-library -static -o "$out/libCmuxNextServerHelper.a" \
      "$sources"/CmuxNextServerHelper/*.swift
    xcrun swiftc "${swift_flags[@]}" -target "$target" -module-name cmux_server_helper \
      -I "$out" -L "$out" -lCmuxNextServerHelper -lCmuxNextCompat \
      -o "$out/cmux-server-helper" "$sources/CmuxNextServerHelperDaemon/main.swift"
    slices+=("$out/cmux-server-helper")
  done
  staged_bin="$cached_bin.tmp.$$"
  if [[ "${#slices[@]}" -eq 1 ]]; then
    cp "${slices[0]}" "$staged_bin"
  else
    lipo -create -output "$staged_bin" "${slices[@]}"
  fi
  chmod 0755 "$staged_bin"
  mv -f "$staged_bin" "$cached_bin"
fi

bundle_key="$(
  printf 'v1\nbin=%s\nhelper=%s\nsign_allowed=%s\nsign_id=%s\n' \
    "$build_key" "$helper" "${CODE_SIGNING_ALLOWED:-YES}" "${EXPANDED_CODE_SIGN_IDENTITY:-}" | sha256_stdin
)"
bundle_stamp="$work/bundle-helper.stamp"
if [[ ! -x "$helper" || ! -f "$bundle_stamp" || "$(cat "$bundle_stamp" 2>/dev/null || true)" != "$bundle_key" ]]; then
  rm -f "$bundle_stamp"
  mkdir -p "$(dirname "$helper")"
  rm -f "$helper"
  cp "$cached_bin" "$helper"
  chmod 0755 "$helper"
  if [[ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --identifier cmux-server-helper --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$helper" >/dev/null
  fi
  printf '%s\n' "$bundle_key" > "$bundle_stamp.tmp.$$" && mv -f "$bundle_stamp.tmp.$$" "$bundle_stamp"
fi
stamp "$app" build
