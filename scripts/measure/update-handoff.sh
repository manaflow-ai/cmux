#!/usr/bin/env bash
# Fleet entry for the Restart to Update hand-off bench (RFD 0082 path 1): builds a tagged Debug cmux-next app at this
# checkout, then runs scripts/cmux-next/update-handoff-bench.py against it, the plain quit-then-relaunch arm
# (CMUX_NEXT_UPDATE_HANDOFF=0) and the hand-off arm interleaved, same build, same worker. It launches an app and reads
# the window list, so it runs alone on a display worker:
#   cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/update-handoff.sh \
#     --ref <sha> --artifact artifacts/update-handoff/report.json [--arg=--rounds=5] [--arg=--shots]
# --arg=--shots also records every relaunch through CuaDriver (the fleet's one Screen Recording grant; screencapture
# run by a fleet step records only the desktop) into artifacts/update-handoff/shots.tar.gz, and measures how long each
# shows an empty pane (blank_pane_ms).
# --artifact-job=ID measures the app a finished `cmux-ci build cmux --ref <this sha> --tag uhandoff` job made (its
# cmux.app.zip, checked against the job's receipt digest) instead of building one here, so a display step only
# measures; the arms and rounds are the same. Without it the step builds as before.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
tag="${UPDATE_HANDOFF_TAG:-uhandoff}"
out="$(pwd)/artifacts/update-handoff"
mkdir -p "$out"
bench_args=() shots=0 artifact_job=""
for arg in "$@"; do
  case "$arg" in
    --artifact-job=*)
      artifact_job="${arg#--artifact-job=}"
      [[ "$artifact_job" =~ ^[0-9a-f]{24}$ ]] || { echo "update-handoff.sh: --artifact-job= takes a full job ID" >&2; exit 2; } ;;
    --rounds=*|--seconds=*) bench_args+=("$arg") ;;
    --arm=*) bench_args+=(--arm "${arg#--arm=}") ;;
    --shots) shots=1; bench_args+=(--shots) ;;
    *) echo "update-handoff.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
echo "UPDATE-HANDOFF-MACHINE sha=$(git rev-parse HEAD) model=$(sysctl -n hw.model) cores=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion)"
if [[ -n "$artifact_job" ]]; then
  # One receipt verdict, no local build fallback: the job must be a finished cmux build at this commit. A read the
  # controller gave no verdict for (cmux-ci exit 3: no member answered) is retried for up to 15 min, so a step that
  # waited hours for a display worker is not lost to one timed-out read; any verdict is final.
  app="$(python3 - "$artifact_job" "$(git rev-parse HEAD)" "$out" <<'PY_ARTIFACT'
import hashlib, json, pathlib, re, subprocess, sys, time
job, head, folder = sys.argv[1:]
root = pathlib.Path(folder)
NO_VERDICT = 3


def fleet(args, timeout, capture):
    deadline = time.monotonic() + 900
    while True:
        done = subprocess.run(["cmux-ci", *args], timeout=timeout, text=True,
                              stdout=subprocess.PIPE if capture else sys.stderr)
        if done.returncode != NO_VERDICT or time.monotonic() > deadline:
            if done.returncode:
                raise subprocess.CalledProcessError(done.returncode, ["cmux-ci", *args])
            return done.stdout
        print(f"update-handoff: cmux-ci {args[0]} got no controller verdict; retrying in 30 s", file=sys.stderr)
        time.sleep(30)


try:
    receipt = json.loads(fleet(["status", job], 60, True))
    if (not isinstance(receipt, dict) or receipt.get("id") != job or receipt.get("kind") != "cmux"
            or receipt.get("state") != "done" or receipt.get("ref") != head):
        raise ValueError(f"--artifact-job needs a finished cmux build at {head}")
    digest = receipt.get("artifact", "")
    if not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        raise ValueError("the finished build has no sha256 app artifact")
    archive = root / "prebuilt-app.zip"
    fleet(["artifact", job, str(archive)], 900, False)
    actual = hashlib.sha256()
    with archive.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            actual.update(chunk)
    if "sha256:" + actual.hexdigest() != digest:
        raise ValueError("the app archive does not match the build receipt")
    dest = root / "prebuilt-app"
    dest.mkdir()
    subprocess.run(["ditto", "-x", "-k", str(archive), str(dest)], check=True, timeout=300, stdout=sys.stderr)
    archive.unlink()
    apps = [p for pattern in ("*.app", "*/*.app") for p in dest.glob(pattern) if p.is_dir()]
    if len(apps) != 1:
        raise ValueError("the app archive must hold exactly one app bundle")
    print(f"UPDATE-HANDOFF-PREBUILT job={job} build={head} artifact={digest} app={apps[0].name}", file=sys.stderr)
    print(apps[0])
except (OSError, ValueError, subprocess.SubprocessError) as error:
    sys.exit(f"update-handoff: --artifact-job: {error}")
PY_ARTIFACT
)" || exit 3
else
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
# >>> follow-log (copied from split-spring.sh, whose test runs these two)
# follow_log FILE: prints FILE's lines as they come, each prefixed "reload-log: ", from a `tail` this script starts
# (its PID in follow_pid). FILE starts empty, so only this run's lines show.
follow_log() {
  : > "$1" 2>/dev/null || true
  tail -n +1 -F "$1" 2>/dev/null > >(awk '{ print "reload-log: " $0; fflush() }') &
  follow_pid=$!
}
# unfollow_log: ends the `tail` follow_log started, by its own PID; its awk ends with it.
unfollow_log() {
  if [[ -n "${follow_pid:-}" ]]; then
    kill "$follow_pid" 2>/dev/null || true
    wait "$follow_pid" 2>/dev/null || true
  fi
  follow_pid=""
}
# <<< follow-log
# The controller stops a measurement whose log is silent for 45 min and a cold Debug build takes about that long, so
# reload.sh's own build log streams to the step log (as in relaunch-shift.sh).
follow_log "$(./scripts/lib/reload-log-path.sh "$tag")"
trap 'unfollow_log' EXIT
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" 2>&1 | tee "$out/reload.log" || { unfollow_log; tail -n 80 "$out/reload.log"; exit 1; }
unfollow_log
trap - EXIT
app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
if [[ -z "$app" || ! -d "$app" ]]; then
  echo "update-handoff: the tagged reload printed no app path" >&2
  tail -n 80 "$out/reload.log" >&2
  exit 1
fi
fi
status=0
python3 -u scripts/cmux-next/update-handoff-bench.py --app "$app" --out "$out" ${bench_args[@]+"${bench_args[@]}"} 2>&1 | tee "$out/bench.log" || status=${PIPESTATUS[0]}
if [[ "$shots" == 1 ]]; then
  (cd "$out" && tar -czf shots.tar.gz report.json bench.log $(ls -d shots-* 2>/dev/null)) || true
fi
exit "$status"
