#!/usr/bin/env bash
# Relaunch restore of a cmux NEXT build on a fleet Mac with a console session (cmuxterm-hq#7149 row L5;
# scripts/ci/relaunch_restore_check.py does the driving): seed workspaces, a terminal process with scrollback and an
# agent chat, Quit and Keep Sessions, relaunch, and time quit to usable with every probe equal.
#   cmux-ci run --class exclusive --measurement --label measure --display \
#     --script scripts/measure/relaunch-restore.sh --ref <sha> [--arg=dmg=nightly|URL|build] [--arg=rounds=3] \
#     [--arg=fronts=chat] [--arg=config=bench] --artifact .build/relaunch-restore/report.tgz --timeout 1800
#   dmg=nightly  the newest build the NIGHTLY feed offers (default); dmg=https://... one DMG
#   dmg=build    a tagged app built from this checkout (scripts/reload.sh, config=bench by default: Release
#                optimization with the debug.* commands; config=Release or config=Debug), so a PR's base and head
#                are measured by the same harness: one step at each commit, pinned to one worker (--target-worker).
#   build=SHA    with dmg=build: build the tagged app at SHA (40 hex, a pull request's head or base, fetched when
#                absent) with that commit's own reload.sh (scripts/measure/app-at-commit.sh), while the check and
#                everything it runs stay this checkout's. The controller runs this script only at a landed commit, so
#                this is how an unlanded pair is measured: one step per arm, both at the same landed commit.
#   base=SHA head=SHA  with dmg=build: build both (tags l5b and l5h, each its own bundle id and state) and run them as
#                interleaved pairs on this host: each round runs base then head, one check of one relaunch each (its
#                own seed), and reads the 1-minute load just before each. Prints L5-PAIR {json} per relaunch (side,
#                round, load_1m, quit_to_usable_ms, launch_to_usable_ms, relaunch_ms) and L5-PAIRS {json}, per side
#                medians and how many pairs head was faster (relaunch-restore-pairs.py). rounds= is the pair count.
#   base_job=ID head_job=ID  with base=SHA head=SHA: take each side's app from a finished cmux-ci build job instead of
#                building it here (`cmux-ci dev-build --ref SHA --tag l5b`, then its job id): the step checks the job is
#                a done cmux build at that SHA (a dev-build's patch on its landed base counts), downloads its app zip with `cmux-ci artifact`, checks the zip against the
#                job's sha256 and unpacks its one app. Both or neither; give each build its own --tag so the two apps
#                keep their own bundle ids and state. A pair step then measures in minutes instead of building twice.
#   fronts=LIST  what each round leaves in front at the quit (the check's --fronts; default terminal,chat)
#   stall_ms=N   the relaunched app's main-thread watchdog threshold (default 50): each round's `stalls` then lists
#                the short turns (up to 64, app frames named with atos) that add up to a gap between two launch marks
#   film=1       film the relaunched sidebar per display frame and report its shifts and settle time per round
#                (sidebar_film in l5.json; a bench-hooks build); shift_gate=1 also fails a round on any shift
# Prints L5-ROUND lines per relaunch and one L5 {json} verdict; keeps l5.json, report.json and app.log in report.tgz.
set -uo pipefail
_cmux_measure_dmg_cache="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/measure/nightly-dmg-cache.sh"
if [[ -f "$_cmux_measure_dmg_cache" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$_cmux_measure_dmg_cache"
else
  measure_download_nightly_dmg() { curl -fsSL --proto "=https" --retry 3 --retry-all-errors -A "${3:-cmux-measure/1}" -o "$2" "$1"; }
fi
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/build-cache-env.sh" ]]; then
  # shellcheck source=scripts/measure/build-cache-env.sh
  . "$(dirname "${BASH_SOURCE[0]}")/build-cache-env.sh"
fi
cd "$(dirname "$0")/../.." || exit 3
out="$PWD/.build/relaunch-restore"
rm -rf "$out" && mkdir -p "$out"
dmg=nightly config=bench extra=() build_sha="" base_sha="" head_sha="" rounds="" base_job="" head_job=""
for arg in "$@"; do
  case "$arg" in
    dmg=nightly|dmg=build|dmg=https://*) dmg="${arg#dmg=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    budget_ms=*) extra+=(--budget-ms "${arg#budget_ms=}") ;;
    fronts=*) extra+=(--fronts "${arg#fronts=}") ;;
    stall_ms=*) extra+=(--stall-ms "${arg#stall_ms=}") ;;
    film=1) extra+=(--layout-film) ;;
    shift_gate=1) extra+=(--layout-film --fail-on-shift) ;;
    config=bench|config=Release|config=Debug) config="${arg#config=}" ;;
    build=*) build_sha="${arg#build=}" ;;
    base=*) base_sha="${arg#base=}" ;;
    head=*) head_sha="${arg#head=}" ;;
    base_job=*) base_job="${arg#base_job=}" ;;
    head_job=*) head_job="${arg#head_job=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
# Pairs (base= head=) run one relaunch per check and rounds= pairs (5 by default); every other mode passes rounds= on.
pair_rounds="${rounds:-5}"
[[ -n "$base_sha$head_sha" || -z "$rounds" ]] || extra+=(--rounds "$rounds")
if [[ -n "$build_sha" ]]; then
  [[ "$build_sha" =~ ^[0-9a-f]{40}$ ]] || { echo "build=$build_sha: want a full 40-hex commit sha" >&2; exit 2; }
  [[ "$dmg" == build ]] || { echo "build=SHA needs dmg=build (it builds the app at SHA)" >&2; exit 2; }
fi
echo "L5 host $(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" macOS $(sw_vers -productVersion) session $(launchctl managername)"
if [[ "$dmg" == build ]]; then
  configuration=()
  case "$config" in
    bench) configuration=(--config bench) ;;
    Release) configuration=(--release) ;;
  esac
fi
# l5_fleet_app JOB SHA DIR: the one app of the finished cmux build JOB at SHA, unpacked under DIR (path on stdout).
l5_fleet_app() {
  python3 - "$1" "$2" "$3" <<'PY_FLEET_APP'
import hashlib, json, pathlib, shutil, subprocess, sys, zipfile
job, sha, folder = sys.argv[1:]
root = pathlib.Path(folder)
try:
    got = json.loads(subprocess.check_output(["cmux-ci", "status", job], timeout=120, text=True))
    # `cmux-ci dev-build --ref SHA` sends SHA as a patch on the nearest landed commit: its job names that commit as
    # ref and carries the patch (source.patch in its receipt). `cmux-ci status` shows no source.patch: there the job is
    # an uploaded tree (source-working-tree-v1, a source_digest that is not its ref). Any other build names SHA itself.
    patch = (got.get("source") or {}).get("patch") if isinstance(got, dict) else None
    if isinstance(got, dict) and not patch and "source-working-tree-v1" in (got.get("labels") or []) \
            and got.get("source_digest") and got.get("source_digest") != got.get("ref"):
        patch = f"uploaded tree {got['source_digest'][:12]}"
    if not isinstance(got, dict) or got.get("kind") != "cmux" or got.get("state") != "done" or (got.get("ref") != sha and not patch):
        raise ValueError(f"job {job} is not a done cmux build at {sha}")
    if got.get("ref") != sha:
        print(f"L5 fleet app job={job}: {sha} as patch {patch} on {got.get('ref')} (cmux-ci dev-build)", file=sys.stderr)
    digest = got.get("artifact") or ""
    if not digest.startswith("sha256:") or len(digest) != 71:
        raise ValueError(f"job {job} has no sha256 app artifact")
    root.mkdir(parents=True, exist_ok=True)
    archive = root / "app.zip"
    subprocess.run(["cmux-ci", "artifact", job, str(archive)], check=True, timeout=1800, stdout=sys.stderr)
    h = hashlib.sha256()
    with archive.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    if "sha256:" + h.hexdigest() != digest:
        raise ValueError(f"job {job}: the downloaded zip is not its artifact {digest}")
    dest = root / "app"
    dest.mkdir()
    if shutil.which("ditto"):  # keeps the bundle's symlinks and attributes
        subprocess.run(["ditto", "-x", "-k", str(archive), str(dest)], check=True, timeout=600, stdout=sys.stderr)
    else:
        zipfile.ZipFile(archive).extractall(dest)
    archive.unlink()
    apps = [a for pattern in ("*.app", "*/*.app") for a in dest.glob(pattern) if a.is_dir()]
    if len(apps) != 1:
        raise ValueError(f"job {job}: want one app in its zip, found {len(apps)}")
    print(f"L5 fleet app job={job} sha={sha} artifact={digest}", file=sys.stderr)
    print(apps[0])
except (OSError, ValueError, zipfile.BadZipFile, subprocess.SubprocessError) as error:
    sys.exit(f"L5 fleet app: {error}")
PY_FLEET_APP
}
if [[ -n "$base_job$head_job" ]]; then
  [[ -n "$base_sha$head_sha" && "$base_job" =~ ^[0-9a-f]{12,40}$ && "$head_job" =~ ^[0-9a-f]{12,40}$ && "$base_job" != "$head_job" ]] \
    || { echo "base_job=ID head_job=ID: two different job ids, with base=SHA head=SHA" >&2; exit 2; }
fi
if [[ -n "$base_sha$head_sha" ]]; then
  [[ "$dmg" == build && "$base_sha" =~ ^[0-9a-f]{40}$ && "$head_sha" =~ ^[0-9a-f]{40}$ && -z "$build_sha" && "$pair_rounds" =~ ^[1-9][0-9]*$ ]] \
    || { echo "base=SHA head=SHA: both 40-hex commits, with dmg=build, without build=, rounds= a count" >&2; exit 2; }
  echo "L5 pairs base $base_sha head $head_sha config $config rounds $pair_rounds"
  echo "L5 driver $(git rev-parse HEAD)"
  . scripts/measure/app-at-commit.sh
  at_dir="$(mktemp -d)"
  trap 'measure_remove_scratch "$at_dir"' EXIT
  if [[ -n "$base_job" ]]; then
    echo "L5 pairs apps from fleet builds: base job $base_job head job $head_job"
    base_app="$(l5_fleet_app "$base_job" "$base_sha" "$at_dir/base" 2>"$out/reload-base.log")"
    [[ $? -eq 0 && -d "$base_app" ]] || { echo "L5 fleet app failed: base job $base_job" >&2; tail -n 20 "$out/reload-base.log" >&2; exit 3; }
    head_app="$(l5_fleet_app "$head_job" "$head_sha" "$at_dir/head" 2>"$out/reload-head.log")"
    [[ $? -eq 0 && -d "$head_app" ]] || { echo "L5 fleet app failed: head job $head_job" >&2; tail -n 20 "$out/reload-head.log" >&2; exit 3; }
    cat "$out/reload-base.log" "$out/reload-head.log"  # which commit each app is: the step log names it
  else
  base_app="$(measure_app_at_commit "$base_sha" l5b "$at_dir/base" --no-global-cli-links ${configuration[@]+"${configuration[@]}"} 2>"$out/reload-base.log")"
  if [[ $? -ne 0 || ! -d "$base_app" ]]; then
    echo "L5 build failed: base $base_sha printed no app path" >&2; tail -n 60 "$out/reload-base.log" >&2; exit 3
  fi
  head_app="$(measure_app_at_commit "$head_sha" l5h "$at_dir/head" --no-global-cli-links ${configuration[@]+"${configuration[@]}"} 2>"$out/reload-head.log")"
  if [[ $? -ne 0 || ! -d "$head_app" ]]; then
    echo "L5 build failed: head $head_sha printed no app path" >&2; tail -n 60 "$out/reload-head.log" >&2
    python3 scripts/cmux-next/tag_teardown.py "$base_app" >/dev/null 2>&1; exit 3
  fi
  fi
  [[ "$base_app" != "$head_app" ]] || { echo "L5 base and head built to one path: $base_app" >&2; exit 3; }
  trap 'python3 scripts/cmux-next/tag_teardown.py "$base_app" >/dev/null 2>&1; python3 scripts/cmux-next/tag_teardown.py "$head_app" >/dev/null 2>&1; measure_remove_scratch "$at_dir"' EXIT
  for ((i = 1; i <= pair_rounds; i++)); do
    for side in base head; do
      if [[ "$side" == base ]]; then app="$base_app"; else app="$head_app"; fi
      load="$(sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}')"
      python3 scripts/ci/relaunch_restore_check.py --app "$app" --out "$out/$side-$i" ${extra[@]+"${extra[@]}"} --rounds 1 \
        >"$out/$side-$i.log" 2>&1 # a round over the budget fails the check; it is still a measured round
      grep -E '^L5-ROUND ' "$out/$side-$i.log" | tail -n 1 | sed "s/^L5-ROUND /L5-PAIR $side $i $load /"
      grep -E '^L5 \{' "$out/$side-$i.log" | sed "s/^L5 /L5-SIDE $side $i /"
    done
  done | tee "$out/pairs.log"
  # Fails only when a relaunch did not restore or a pair has no row; a round over the budget is still measured.
  python3 scripts/measure/relaunch-restore-pairs.py "$out/pairs.log" --rounds "$pair_rounds" | tee "$out/pairs-summary.log"
  rc=${PIPESTATUS[0]}
elif [[ -n "$build_sha" ]]; then
  echo "L5 build $build_sha config $config"
  echo "L5 driver $(git rev-parse HEAD)"
  . scripts/measure/app-at-commit.sh
  # The commit's worktree lives outside $out, so report.tgz holds its build log and not its tree.
  at_dir="$(mktemp -d)"
  trap 'measure_remove_scratch "$at_dir"' EXIT
  app="$(measure_app_at_commit "$build_sha" l5relaunch "$at_dir/at" --no-global-cli-links ${configuration[@]+"${configuration[@]}"} 2>"$out/reload.log")"
  build_status=$?
  if [[ "$build_status" -ne 0 || -z "$app" || ! -d "$app" ]]; then
    echo "L5 build failed: the build at $build_sha printed no app path" >&2
    tail -n 60 "$out/reload.log" >&2
    exit 3
  fi
  trap 'python3 scripts/cmux-next/tag_teardown.py "$app" >/dev/null 2>&1; measure_remove_scratch "$at_dir"' EXIT
  python3 scripts/ci/relaunch_restore_check.py --app "$app" --out "$out/run" ${extra[@]+"${extra[@]}"} 2>&1 | tee "$out/run.log"
  rc=${PIPESTATUS[0]}
elif [[ "$dmg" == build ]]; then
  echo "L5 build $(git rev-parse HEAD) config $config"
  # A fleet step checks out no submodules: the app build needs Ghostty's headers and the ghostty-next tree,
  # and GhosttyKit.xcframework (a prebuilt download), as perf-idle-power.sh fetches them.
  for sub in ghostty ghostty-next; do
    [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub" || exit 3
  done
  if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
    rm -rf GhosttyKit.xcframework
    if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
      export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
    fi
    ./scripts/download-prebuilt-ghosttykit.sh || exit 3
  fi
  if declare -F measure_configure_build_caches >/dev/null 2>&1; then measure_configure_build_caches relaunch-restore; fi
  CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag l5relaunch --no-global-cli-links ${configuration[@]+"${configuration[@]}"} >"$out/reload.log" 2>&1
  app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
  if [[ -z "$app" || ! -d "$app" ]]; then
    echo "L5 build failed: the tagged build printed no app path" >&2
    grep -E "error:|BUILD FAILED" "$out/reload.log" | head -n 60 >&2
    tail -n 40 "$out/reload.log" >&2
    exit 3
  fi
  # The tagged app's processes end with the step, also when the check is stopped mid-run.
  trap 'python3 scripts/cmux-next/tag_teardown.py "$app" >/dev/null 2>&1' EXIT
  python3 scripts/ci/relaunch_restore_check.py --app "$app" --out "$out/run" ${extra[@]+"${extra[@]}"} 2>&1 | tee "$out/run.log"
  rc=${PIPESTATUS[0]}
else
  if [[ "$dmg" == nightly ]]; then
    feed="https://files-next.cmux.com/nightly-next/appcast-arm64.xml"  # the one feed since #36287
    curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A cmux-relaunch-restore/1 -H "Cache-Control: no-cache" -o "$out/feed.xml" "$feed" || { echo "L5 feed download failed"; exit 3; }
    picked="$(python3 scripts/ci/nightly_next_launch_smoke.py pick --feed "$out/feed.xml")" || { echo "L5 no nightly build on the feed"; exit 3; }
    echo "$picked" | sed 's/^/L5 pick /'
    dmg="$(sed -n 's/^url=//p' < <(printf '%s\n' "$picked"))"
  fi
  echo "L5 dmg $dmg"
  measure_download_nightly_dmg "$dmg" "$out/in.dmg" "cmux-relaunch-restore/1" "L5" || { echo "L5 download failed"; exit 3; }
  python3 scripts/ci/relaunch_restore_check.py --dmg "$out/in.dmg" --out "$out/run" ${extra[@]+"${extra[@]}"} 2>&1 | tee "$out/run.log"
  rc=${PIPESTATUS[0]}
  rm -f "$out/in.dmg"
fi
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
exit "$rc"
