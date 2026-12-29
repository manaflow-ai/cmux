# shellcheck shell=bash
# Re-seal a copy of a signed cmux app ad hoc, so it runs after its Info.plist or its code changed. One procedure
# for every copy that must launch the same way: side-instance.sh make (its new identity, and its swapped binary with
# --swap) and swap-binary.sh seal (both arms of a launch A/B, the unchanged nightly included, so the arms differ only
# by the change).
#
#   cmux_adhoc_seal APP SIGNED ENTITLEMENTS_OUT
#
# APP is the copy; SIGNED is the signed app it came from (its entitlements are read there: a swapped executable
# carries none). The outer bundle is re-signed ad hoc (or with CMUX_SIDE_SIGN_IDENTITY, below), and so is every bare team-signed executable it ships outside
# Contents/MacOS and the frameworks (cmux_adhoc_seal_tools: the daemon in Contents/Resources/bin among them). Nested
# bundles (frameworks, helper apps) keep their own signatures. An ad hoc signature may carry only unrestricted
# entitlements: one that needs the team's provisioning profile (the Keychain group, application-identifier, any
# com.apple.developer key) gets the copy killed at launch, so those go, with the profile, and are written to
# ENTITLEMENTS_OUT. The copy then has no Keychain items of the original's group.
# Returns non-zero when the sealed copy does not verify.
cmux_adhoc_seal() {
  local app="$1" signed="$2" entitlements="$3"
  rm -f "$app/Contents/embedded.provisionprofile"
  python3 - "$app" "$signed" "$entitlements" <<'PY' || return 1
from __future__ import annotations
import concurrent.futures
import os
import plistlib
import stat
import subprocess
import sys
import tempfile

app, signed, entitlements_out = sys.argv[1], sys.argv[2], sys.argv[3]
NESTED_SUFFIXES = (".app", ".framework", ".appex", ".xpc", ".bundle")


def team_id(path: str) -> str:
    res = subprocess.run(["codesign", "-dv", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if res.returncode != 0:
        return "not set"
    for line in (res.stderr + "\n" + res.stdout).splitlines():
        if line.startswith("TeamIdentifier=") and line != "TeamIdentifier=not set":
            return line[len("TeamIdentifier="):]
    return "not set"


def unrestricted_entitlements(path: str) -> bytes:
    res = subprocess.run(["codesign", "-d", "--entitlements", ":-", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    data = res.stdout
    kept = {
        k: v
        for k, v in (plistlib.loads(data) if data.strip() else {}).items()
        if k.startswith("com.apple.security.")
    }
    return plistlib.dumps(kept)


def collect_bare_executables(app_path: str) -> list[str]:
    contents = os.path.join(app_path, "Contents")
    if not os.path.isdir(contents):
        return []
    tools: list[str] = []
    for dirpath, dirs, files in os.walk(contents):
        rel = os.path.relpath(dirpath, contents)
        # Prune MacOS, Frameworks, and any nested bundle so we never walk thousands of framework/resource files.
        kept_dirs = []
        for d in dirs:
            if rel == "." and d in ("MacOS", "Frameworks"):
                continue
            if d.endswith(NESTED_SUFFIXES):
                continue
            kept_dirs.append(d)
        dirs[:] = kept_dirs
        for name in files:
            full = os.path.join(dirpath, name)
            try:
                st = os.lstat(full)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode) and (st.st_mode & stat.S_IXUSR):
                tools.append(full)
    tools.sort()
    return tools


def collect_frameworks(app_path: str) -> list[str]:
    fw_dir = os.path.join(app_path, "Contents", "Frameworks")
    if not os.path.isdir(fw_dir):
        return []
    return sorted(
        os.path.join(fw_dir, name)
        for name in os.listdir(fw_dir)
        if name.endswith(".framework") and os.path.isdir(os.path.join(fw_dir, name))
    )


def clear_xattrs() -> None:
    try:
        subprocess.run(["xattr", "-cr", app], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass


def write_outer_entitlements() -> None:
    data = unrestricted_entitlements(signed)
    with open(entitlements_out, "wb") as fh:
        fh.write(data)


def verify_framework(fw: str) -> tuple[str, bool]:
    res = subprocess.run(["codesign", "--verify", fw], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return fw, res.returncode == 0


def sign_framework(fw: str) -> None:
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", fw], stdout=sys.stderr, stderr=sys.stderr)


def resign_tool(tool: str) -> str | None:
    ent_bytes = unrestricted_entitlements(tool)
    fd, ent_path = tempfile.mkstemp(prefix="cmux-adhoc-ent.")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(ent_bytes)
        try:
            st = os.stat(tool)
            os.chmod(tool, st.st_mode | stat.S_IWUSR)
        except OSError:
            pass
        sign_res = subprocess.run(
            ["codesign", "--force", "--sign", "-", "--timestamp=none", "--entitlements", ent_path, tool],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        out = (sign_res.stdout or "").strip()
    finally:
        try:
            os.unlink(ent_path)
        except OSError:
            pass
    # A team-signed tool still verifies, so verifying is not enough: its Team ID must be gone.
    if team_id(tool) != "not set":
        return f"adhoc-seal: {tool} keeps its team signature after the ad hoc seal: {out or 'codesign printed nothing'}"
    verify_res = subprocess.run(["codesign", "--verify", tool], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if verify_res.returncode != 0:
        return f"adhoc-seal: {tool} does not verify after its ad hoc seal"
    return None


frameworks = collect_frameworks(app)
tools = collect_bare_executables(app)
workers = max(2, min(8, (os.cpu_count() or 4)))

# Phase 1: run xattr strip, outer entitlement extraction, framework signature checks, and bare-tool
# Team ID probes concurrently. All writes to code signatures wait until xattr -cr has finished.
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    fut_xattr = pool.submit(clear_xattrs)
    fut_ent = pool.submit(write_outer_entitlements)
    fut_fws = [pool.submit(verify_framework, fw) for fw in frameworks]
    fut_teams = [(tool, pool.submit(team_id, tool)) for tool in tools]

    fut_xattr.result()
    fut_ent.result()
    unsigned_fws = [fw for fut in fut_fws for fw, ok in [fut.result()] if not ok]
    team_tools = [tool for tool, fut in fut_teams if fut.result() != "not set"]

    # Phase 2: re-sign any unsigned frameworks and every team-signed bare tool in parallel.
    if unsigned_fws or team_tools:
        fw_sign_futs = [pool.submit(sign_framework, fw) for fw in unsigned_fws]
        tool_sign_futs = [pool.submit(resign_tool, tool) for tool in team_tools]
        for fut in fw_sign_futs:
            fut.result()
        errors = [err for fut in tool_sign_futs if (err := fut.result())]
        if errors:
            for err in errors:
                print(err, file=sys.stderr)
            sys.exit(1)
PY
  # CMUX_SIDE_SIGN_IDENTITY (a SHA-1, with CMUX_SIDE_SIGN_KEYCHAIN holding it): the outer seal uses that stable,
  # team-less identity instead of ad hoc, so the copy's designated requirement (bundle id and certificate) is the
  # same at every rebuild and a Screen Recording grant keeps applying (loop.py slot_sign_identity: a warm slot's
  # self-signed certificate). It has no Team ID, so the copy still reads as unsigned to the daemon's trust. A
  # failed identity seal falls back to ad hoc, said on stderr: a copy that launches beats none.
  local identity="${CMUX_SIDE_SIGN_IDENTITY:-}" keychain=()
  [[ -n "${CMUX_SIDE_SIGN_KEYCHAIN:-}" ]] && keychain=(--keychain "$CMUX_SIDE_SIGN_KEYCHAIN")
  if [[ -n "$identity" && "$identity" != "-" ]]; then
    if ! codesign --force --sign "$identity" ${keychain[@]+"${keychain[@]}"} --timestamp=none --entitlements "$entitlements" "$app" 2>/dev/null; then
      echo "adhoc-seal: sealing $app with identity $identity failed; sealed ad hoc (a rebuild drops its Screen Recording grant)" >&2
      identity=""
    fi
  fi
  if [[ -z "$identity" || "$identity" == "-" ]]; then
    codesign --force --sign - --timestamp=none --entitlements "$entitlements" "$app" 2>&1 | grep -v 'replacing existing signature' >&2 || true
  fi
  codesign --verify --strict "$app"
}

# CODE's own entitlements, the unrestricted (com.apple.security.*) ones only, as a plist on stdout.
cmux_adhoc_unrestricted_entitlements() {
  codesign -d --entitlements :- "$1" 2>/dev/null | python3 -c '
import plistlib, sys
data = sys.stdin.buffer.read()
kept = {k: v for k, v in (plistlib.loads(data) if data.strip() else {}).items() if k.startswith("com.apple.security.")}
sys.stdout.buffer.write(plistlib.dumps(kept))'
}

# Re-signs ad hoc each bare executable of APP that still carries a Team ID (the bundled daemon `bin/cmux` and its
# tools). The app and the daemon it starts must agree on how the app proves itself (cmux-tui server/app_trust.rs):
# a team-signed daemon accepts only a caller with the team's signature, and an ad hoc app has none, so it offers
# the install key (FrontendInstallKeyStores.forApp) that only an unsigned daemon takes. With the daemon left
# team-signed no app connection was ever verified, the `credential` family never registered, and every Cloud list
# in the copy failed "needs the cmux Mac app connected" (Cloud MVP readback runs 46219856555 and 46221666526,
# cmux#66148). Code inside a nested bundle (.app, .framework, .appex, .xpc, .bundle) is left to its bundle's seal.
cmux_adhoc_seal_tools() {
  local app="$1"
  python3 - "$app" <<'PY'
from __future__ import annotations
import concurrent.futures
import os
import plistlib
import stat
import subprocess
import sys
import tempfile

app = sys.argv[1]
NESTED_SUFFIXES = (".app", ".framework", ".appex", ".xpc", ".bundle")


def team_id(path: str) -> str:
    res = subprocess.run(["codesign", "-dv", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if res.returncode != 0:
        return "not set"
    for line in (res.stderr + "\n" + res.stdout).splitlines():
        if line.startswith("TeamIdentifier=") and line != "TeamIdentifier=not set":
            return line[len("TeamIdentifier="):]
    return "not set"


def unrestricted_entitlements(path: str) -> bytes:
    res = subprocess.run(["codesign", "-d", "--entitlements", ":-", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    data = res.stdout
    kept = {
        k: v
        for k, v in (plistlib.loads(data) if data.strip() else {}).items()
        if k.startswith("com.apple.security.")
    }
    return plistlib.dumps(kept)


def collect_bare_executables(app_path: str) -> list[str]:
    contents = os.path.join(app_path, "Contents")
    if not os.path.isdir(contents):
        return []
    tools: list[str] = []
    for dirpath, dirs, files in os.walk(contents):
        rel = os.path.relpath(dirpath, contents)
        dirs[:] = [
            d
            for d in dirs
            if not (rel == "." and d in ("MacOS", "Frameworks")) and not d.endswith(NESTED_SUFFIXES)
        ]
        for name in files:
            full = os.path.join(dirpath, name)
            try:
                st = os.lstat(full)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode) and (st.st_mode & stat.S_IXUSR):
                tools.append(full)
    tools.sort()
    return tools


def resign_tool(tool: str) -> str | None:
    ent_bytes = unrestricted_entitlements(tool)
    fd, ent_path = tempfile.mkstemp(prefix="cmux-adhoc-ent.")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(ent_bytes)
        try:
            st = os.stat(tool)
            os.chmod(tool, st.st_mode | stat.S_IWUSR)
        except OSError:
            pass
        sign_res = subprocess.run(
            ["codesign", "--force", "--sign", "-", "--timestamp=none", "--entitlements", ent_path, tool],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        out = (sign_res.stdout or "").strip()
    finally:
        try:
            os.unlink(ent_path)
        except OSError:
            pass
    if team_id(tool) != "not set":
        return f"adhoc-seal: {tool} keeps its team signature after the ad hoc seal: {out or 'codesign printed nothing'}"
    verify_res = subprocess.run(["codesign", "--verify", tool], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if verify_res.returncode != 0:
        return f"adhoc-seal: {tool} does not verify after its ad hoc seal"
    return None


tools = collect_bare_executables(app)
if not tools:
    sys.exit(0)
workers = max(2, min(8, (os.cpu_count() or 4)))
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    team_tools = [tool for tool, fut in [(t, pool.submit(team_id, t)) for t in tools] if fut.result() != "not set"]
    errors = [err for err in pool.map(resign_tool, team_tools) if err]
if errors:
    for err in errors:
        print(err, file=sys.stderr)
    sys.exit(1)
PY
}

# CODE's Team ID as `codesign -dv` names it, or "not set" for an ad hoc file and for one codesign cannot read (an
# unsigned script: left as it is). Read whole into a variable: no pipe for a caller's pipefail to fail.
cmux_adhoc_team() {
  local info line
  info="$(codesign -dv "$1" 2>&1)" || { echo "not set"; return 0; }
  while IFS= read -r line; do
    if [[ "$line" == TeamIdentifier=* && "$line" != "TeamIdentifier=not set" ]]; then
      echo "${line#TeamIdentifier=}"; return 0
    fi
  done < <(printf '%s\n' "$info")
  echo "not set"
}
