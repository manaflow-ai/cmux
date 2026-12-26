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
# Writes or removes all four launchd plists in a single python3 -I call using
# stdlib plistlib (byte-for-byte identical to Apple XML1 plutil output and
# cmux-server-core's golden app-service-agent.plist), replacing ~41 sequential
# plutil forks and ~41 disk read-parse-write round-trips per build/signing pass.
# Unchanged plists are left untouched to preserve mtimes on warm rebuilds.
stamp() {
  local app="$1" phase="${2:-sign}"
  python3 -I - "$app" "$phase" "${PRODUCT_BUNDLE_IDENTIFIER:-}" <<'PY'
import os
import plistlib
import re
import sys

app, phase, env_bundle_id = sys.argv[1], sys.argv[2], sys.argv[3]
contents = os.path.join(app, "Contents")

if phase == "build" and env_bundle_id:
    bundle_id = env_bundle_id
else:
    info_path = os.path.join(contents, "Info.plist")
    with open(info_path, "rb") as f:
        info = plistlib.load(f)
    bundle_id = info.get("CFBundleIdentifier")
    if not isinstance(bundle_id, str) or not bundle_id:
        sys.stderr.write(f"error: bundle-server-helper: CFBundleIdentifier missing in {info_path}\n")
        raise SystemExit(1)

drop = (bundle_id == "com.cmuxterm.app" and phase != "build")
if not drop and not re.match(r"^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$", bundle_id):
    sys.stderr.write(
        f"error: bundle-server-helper: bundle id '{bundle_id}' is not a plain reverse-DNS name\n"
    )
    raise SystemExit(1)


def remove_if_exists(path: str) -> None:
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


def rmdir_if_empty(path: str) -> None:
    try:
        os.rmdir(path)
    except OSError:
        pass


def write_plist_if_changed(path: str, payload: dict) -> None:
    data = plistlib.dumps(payload, fmt=plistlib.FMT_XML, sort_keys=True)
    try:
        if not os.path.islink(path):
            with open(path, "rb") as f:
                if f.read() == data:
                    return
    except OSError:
        pass
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)


daemons_dir = os.path.join(contents, "Library", "LaunchDaemons")
agents_dir = os.path.join(contents, "Library", "LaunchAgents")

# 1. Server helper LaunchDaemon (DEV and NIGHTLY only; stable drops it at sign).
helper_bin = os.path.join(contents, "Resources", "libexec", "cmux-server-helper")
helper_plist = os.path.join(daemons_dir, "com.cmux.server.helper.plist")
if drop or not os.path.exists(helper_bin):
    remove_if_exists(helper_bin)
    remove_if_exists(helper_plist)
    rmdir_if_empty(daemons_dir)
    print(f"bundle-server-helper: no server helper in {bundle_id}")
else:
    label = f"{bundle_id}.server-helper"
    write_plist_if_changed(
        helper_plist,
        {
            "Label": label,
            "BundleProgram": "Contents/Resources/libexec/cmux-server-helper",
            "AssociatedBundleIdentifiers": [bundle_id],
            "ProgramArguments": ["cmux-server-helper", "--app", bundle_id],
            "MachServices": {label: True},
        },
    )
    print(f"bundle-server-helper: {label}")

# 2. Server LaunchAgent (DEV and NIGHTLY only; requires bundled bin/cmux).
server_program = "Contents/Resources/bin/cmux"
server_plist = os.path.join(agents_dir, "com.cmux.server.plist")
if drop or not os.path.isfile(os.path.join(app, server_program)):
    remove_if_exists(server_plist)
    rmdir_if_empty(agents_dir)
    print(f"bundle-server-helper: no server agent in {bundle_id}")
else:
    label = f"{bundle_id}.server"
    write_plist_if_changed(
        server_plist,
        {
            "Label": label,
            "BundleProgram": server_program,
            "AssociatedBundleIdentifiers": [bundle_id],
            "ProgramArguments": [server_program, "host", "run", "--mode", "user"],
            "RunAtLoad": True,
            "KeepAlive": {"SuccessfulExit": False},
            "ThrottleInterval": 10,
            "ProcessType": "Standard",
        },
    )
    print(f"bundle-server-helper: {label}")

# 3. Login-time pre-read LaunchAgent (every channel when reader is bundled).
preread_program = "Contents/Resources/bin/cmux-launch-preread"
preread_plist = os.path.join(agents_dir, "com.cmux.launch-preread.plist")
if not os.path.isfile(os.path.join(app, preread_program)):
    remove_if_exists(preread_plist)
    rmdir_if_empty(agents_dir)
    print(f"bundle-server-helper: no launch pre-read in {bundle_id}")
else:
    label = f"{bundle_id}.launch-preread"
    write_plist_if_changed(
        preread_plist,
        {
            "Label": label,
            "BundleProgram": preread_program,
            "AssociatedBundleIdentifiers": [bundle_id],
            "ProgramArguments": [preread_program],
            "RunAtLoad": True,
            "ProcessType": "Background",
            "LowPriorityIO": True,
            "Nice": 10,
        },
    )
    print(f"bundle-server-helper: {label}")

# 4. Mobile standby LaunchAgent (every channel when cmux-mobile-host is bundled).
standby_program = "Contents/Resources/bin/cmux-mobile-host"
standby_plist = os.path.join(agents_dir, "com.cmux.mobile-standby.plist")
if not os.path.isfile(os.path.join(app, standby_program)):
    remove_if_exists(standby_plist)
    rmdir_if_empty(agents_dir)
    print(f"bundle-server-helper: no mobile standby helper in {bundle_id}")
else:
    label = f"{bundle_id}.mobile-standby"
    write_plist_if_changed(
        standby_plist,
        {
            "Label": label,
            "BundleProgram": standby_program,
            "AssociatedBundleIdentifiers": [bundle_id],
            "ProgramArguments": [standby_program, "standby", "--bundle-id", bundle_id],
            "RunAtLoad": True,
            "KeepAlive": {"SuccessfulExit": False},
            "ThrottleInterval": 10,
            "ProcessType": "Background",
        },
    )
    print(f"bundle-server-helper: {label}")
PY
}
if [[ "${1:-}" == "--stamp" ]]; then
  stamp "${2:?usage: bundle-server-helper.sh --stamp <app>}"
  exit 0
fi

app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
helper="$app/Contents/Resources/libexec/cmux-server-helper"

root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
sources="$root/Packages/macOS/CmuxNext/Sources"


if [[ -n "${TARGET_TEMP_DIR:-}" ]]; then
  work="$TARGET_TEMP_DIR/server-helper"
else
  tmp_work_root="$(mktemp -d)"
  trap 'rm -rf "$tmp_work_root"' EXIT
  work="$tmp_work_root/server-helper"
fi
mkdir -p "$work"
min_macos="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
optimize="-Osize"
link_flags=(-Xlinker -dead_strip)
if [[ "${CONFIGURATION:-Debug}" == "Debug" ]]; then
  optimize="-Onone"
  link_flags=()
fi
swift_flags=(
  -swift-version 6
  -enable-upcoming-feature NonisolatedNonsendingByDefault
  -enable-upcoming-feature InferIsolatedConformances
  -enable-upcoming-feature ExistentialAny
  -enable-upcoming-feature InternalImportsByDefault
  "$optimize"
)

archs="${ARCHS:-$(uname -m)}"
swiftc_ver="$(xcrun swiftc --version 2>&1 || true)"
sdk_ver="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
build_key="$(
  python3 -I - "$archs" "$min_macos" "$optimize" "${BASH_SOURCE[0]}" "$swiftc_ver" "$sdk_ver" "$sources" <<'PY'
import glob
import hashlib
import os
import sys

archs, min_macos, optimize, script_path, swiftc_ver, sdk_ver, sources = sys.argv[1:8]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


h = hashlib.sha256()
h.update(
    f"v1\narchs={archs}\nmin={min_macos}\nopt={optimize}\nscript={sha_file(script_path)}\n".encode()
)
if swiftc_ver:
    h.update((swiftc_ver + "\n").encode())
if sdk_ver:
    h.update((sdk_ver + "\n").encode())
h.update(f"compat={sha_file(os.path.join(sources, 'CmuxNextCompat', 'Mutex.swift'))}\n".encode())
for path in sorted(glob.glob(os.path.join(sources, "CmuxNextServerHelper", "*.swift"))):
    h.update(f"helper={os.path.basename(path)}:{sha_file(path)}\n".encode())
h.update(f"daemon={sha_file(os.path.join(sources, 'CmuxNextServerHelperDaemon', 'main.swift'))}\n".encode())
print(h.hexdigest())
PY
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
      ${link_flags[@]+"${link_flags[@]}"} \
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

bundle_key="v2|${build_key}|${helper}|${CODE_SIGNING_ALLOWED:-YES}|${EXPANDED_CODE_SIGN_IDENTITY:-}"
bundle_stamp="$work/bundle-helper.stamp"
if [[ ! -x "$helper" || ! -f "$bundle_stamp" || "$(cat "$bundle_stamp" 2>/dev/null || true)" != "$bundle_key" ]]; then
  rm -f "$bundle_stamp"
  mkdir -p "$(dirname "$helper")"
  rm -f "$helper"
  cp -c "$cached_bin" "$helper" 2>/dev/null || cp "$cached_bin" "$helper"
  chmod 0755 "$helper"
  if [[ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --identifier cmux-server-helper --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$helper" >/dev/null
  fi
  printf '%s\n' "$bundle_key" > "$bundle_stamp.tmp.$$" && mv -f "$bundle_stamp.tmp.$$" "$bundle_stamp"
fi
stamp "$app" build
