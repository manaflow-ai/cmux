#!/usr/bin/env bash
# The CmuxMobileKit iOS simulator tests on the fleet pool, for pr-pipeline.yml's ios job and its ios-kit step
# (ci/steps.toml). vars.CMUX_IOS_SIM_LINUX picks the mode: "shadow" runs the pool beside the Mac's own
# simulator run, advisory, so both are timed on one head; "on" makes the pool's verdict the check, and the Mac runs
# the simulator tests only when the pool gave none (a logged Mac fallback); unset or anything else leaves the pool out.
#
#   ios-sim-pool.sh pack      build for testing on this Mac and pack the products into $DIR/products
#   ios-sim-pool.sh pack-fixtures OUT   pack kit repository files next to an existing build in OUT
#   ios-sim-pool.sh upload    put $DIR/products in the fleet's own store, in parts, for this run's pool step only;
#                             writes their digests to $DIR/products.parts (nothing goes to a repository artifact)
#   ios-sim-pool.sh submit    submit the pool run and return (products: PRODUCTS if set, a <run id>/<artifact> of
#                             an older run; else $DIR/products.parts from upload); the client waits in the
#                             background and writes $DIR/exit and $DIR/finished
#   ios-sim-pool.sh collect   wait (up to CMUX_IOS_SIM_POOL_WAIT seconds) and print the verdict line:
#                             "pass|fail|none <seconds> <reason>"
#
# $DIR is CMUX_IOS_SIM_POOL_DIR (default $RUNNER_TEMP/sim-pool). Run from the repository root.
#
# Off the tailnet (a Blacksmith Mac, a GCP pool runner) the controller does not answer; upload and submit then go to
# its public route by the job's GitHub OIDC token (scripts/ci/ios_sim_public.py; the job needs id-token: write), and
# $DIR/route says which route this job took (tailnet|public). SIM_PUBLIC (an ios_sim_public.py) is for tests.
# Leo, 2026-11-28: "aren't they on yet? They need to be on, and they need to be serving all of these things."
#
# Leo, 2026-11-24: "we also absolutely need to get the ios simulators up and running on our linux ci asap and get
# that stuff in tip top shape ... then we can run ios sims on gcp and dramatically unblock aziz."
set -uo pipefail

# The workflow can also pack a build produced elsewhere, from inside the kit directory.
if [[ ${1:-} == pack-fixtures ]]; then
  set -e
  out="${2:?usage: ios-sim-pool.sh pack-fixtures OUT}"
  root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
  mkdir -p "$out"
  python3 -I - "$root" "$out/ios-sim-repo-fixtures.tar.gz" <<'PYTHON'
import os, subprocess, sys, tarfile
from pathlib import Path

root, archive = map(Path, sys.argv[1:])
manifest = root / "scripts/ci/ios-sim-repo-fixtures.txt"
paths = [line.strip() for line in manifest.read_text().splitlines() if line.strip() and not line.lstrip().startswith("#")]
# Without pathspecs git would list the entire checkout. Only pack tracked files present in this sparse checkout.
if not paths:
    sys.exit("empty fixture manifest")
listed = subprocess.check_output(["git", "--literal-pathspecs", "ls-files", "-z", "--", *paths], cwd=root)
files = [Path(os.fsdecode(name)) for name in listed.split(b"\0") if name]
files = [f for f in files if (root / f).is_file() and not (root / f).is_symlink()]
if not files:
    sys.exit("no tracked fixture files in checkout")
with tarfile.open(archive, "w:gz") as tar:
    for f in files:
        tar.add(root / f, arcname=str(f), recursive=False)
print(f"Packed {len(files)} repository fixtures")
PYTHON
  exit 0
fi

dir="${CMUX_IOS_SIM_POOL_DIR:-${RUNNER_TEMP:?}/sim-pool}"
mkdir -p "$dir"
# The ios-kit step's own simulator skips (ci/steps.toml), so the pool runs what the Mac would.
skips=(CmuxMobileInstantPerfTests)
public="${SIM_PUBLIC:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ios_sim_public.py}"

# pick_route: tailnet when the controller answers, else public when its public route does; fails when neither.
pick_route() {
  if [[ -f "$dir/route" ]]; then return 0; fi
  if [[ -n "${CONTROLLER:-}" ]] && fetch_client 2>"$dir/route.log"; then echo tailnet > "$dir/route"; return 0; fi
  if python3 -I "$public" probe >>"$dir/route.log" 2>&1; then
    echo "fleet pool: no route to the controller from ${RUNNER_NAME:-this runner}; its public route by OIDC"
    echo public > "$dir/route"; return 0
  fi
  cat "$dir/route.log" >&2
  echo "fleet pool: neither the controller nor its public route answered from ${RUNNER_NAME:-this runner}" >&2
  return 1
}

# fetch_client: the fleet client, from the controller, each file checked against the manifest's sha256.
fetch_client() {
  client="$dir/fleet-client"
  [[ -f "$client/ci-client.py" ]] && return 0
  mkdir -p "$client"
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/fleet_client_fetch.py" fetch "$client" "$CONTROLLER"
}

case "${1:-}" in
pack)
  set -e
  start=$(date +%s)
  # The pool build has its own DerivedData, never the Mac fallback's (ci/steps.toml ios-kit): a pack cut off at the
  # step's timeout left its xcodebuild holding the shared build.db, and the fallback's `xcodebuild test` 30 s later
  # failed "unable to attach DB ... build.db: database is locked" before any test ran (job 152636401901, 2026-12-15).
  # Inside the slot, so a warm slot keeps it warm. Guard: tests/test_ios_sim_pool_own_derived_data.py.
  derived="${CMUX_DERIVED_DATA_SLOT:-$RUNNER_TEMP/dd-ios-sim}/pool-build"
  (cd cmux-next-ios/rust && rustup toolchain install "$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)" --profile minimal)
  bash scripts/ci/ios_link_ffi.sh 8
  (cd cmux-next-ios/CmuxMobileKit && xcodebuild build-for-testing -scheme CmuxMobileKit-Package \
    -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -enableCodeCoverage NO \
    -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO -quiet)
  out="$dir/products"
  rm -rf "$out"
  mkdir -p "$out"
  if command -v pigz >/dev/null 2>&1; then
    tar -C "$derived/Build" -cf - Products | pigz -1 > "$out/ios-sim-build.tar.gz"
  else
    GZIP=-1 tar -C "$derived/Build" -czf "$out/ios-sim-build.tar.gz" Products
  fi
  plat="$(xcode-select -p)/Platforms/iPhoneSimulator.platform/Developer"
  if command -v pigz >/dev/null 2>&1; then
    tar -C "$plat" -cf - Library/Frameworks Library/PrivateFrameworks Library/Xcode/Agents usr/lib | pigz -1 > "$out/ios-sim-xctest-platform.tar.gz"
  else
    GZIP=-1 tar -C "$plat" -czf "$out/ios-sim-xctest-platform.tar.gz" Library/Frameworks Library/PrivateFrameworks Library/Xcode/Agents usr/lib
  fi
  # Older checkouts predate the kit's repository fixture manifest.
  if [[ -f scripts/ci/ios-sim-repo-fixtures.txt ]]; then
    bash scripts/ci/ios-sim-pool.sh pack-fixtures "$out" || echo "::warning title=repo fixtures::not packed; tests that read repo files fail on the pool"
  fi
  du -sh "$out"/*
  echo "build-for-testing and pack: $(( $(date +%s) - start )) s"
  ;;
upload)
  set -e
  : "${GITHUB_RUN_ID:?}"
  start=$(date +%s)
  rm -f "$dir/route"
  pick_route
  route="$(cat "$dir/route")"
  # One plain tar of the products' tarballs, cut into parts the store takes (at most 512 MiB each, 4 parts).
  parts="$dir/products-parts"
  rm -rf "$parts" "$dir/products.parts"
  mkdir -p "$parts"
  (python3 -I - "$dir/products" "$parts" <<'PY'
import hashlib, os, sys, tarfile
src, out = sys.argv[1], sys.argv[2]
limit = 448 << 20
class Parts:
    def __init__(self):
        self.n, self.f, self.size = -1, None, limit
    def write(self, data):
        view = memoryview(data)
        while view:
            if self.size >= limit:
                if self.f:
                    self.f.close()
                self.n += 1
                if self.n >= 4:
                    raise SystemExit("the products are over 4 parts (1.75 GiB)")
                self.f, self.size = open(os.path.join(out, f"part{self.n}"), "xb"), 0
            take = min(len(view), limit - self.size)
            self.f.write(view[:take])
            self.size += take
            view = view[take:]
        return len(data)
    def close(self):
        if self.f:
            self.f.close()
parts = Parts()
with tarfile.open(fileobj=parts, mode="w|", format=tarfile.PAX_FORMAT) as tar:
    for name in sorted(os.listdir(src)):
        if name.endswith(".tar.gz"):
            tar.add(os.path.join(src, name), arcname=name, recursive=False)
parts.close()
for i in range(parts.n + 1):
    h = hashlib.sha256()
    with open(os.path.join(out, f"part{i}"), "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    print(f"part{i} {h.hexdigest()}")
PY
  ) > "$parts/index"
  lane="https://github.com/manaflow-ai/cmux/actions/runs/$GITHUB_RUN_ID"
  pids=()
  while read -r part digest; do
    if [[ "$route" == public ]]; then
      python3 -I "$public" put "$parts/$part" "$digest" > "$parts/$part.json" 2> "$parts/$part.log" &
    else
      CMUX_CI_CONTROLLER="$CONTROLLER" python3 "$dir/fleet-client/ci-client.py" artifact-put "$parts/$part" \
        --sha256 "$digest" --lane "$lane" > "$parts/$part.json" 2> "$parts/$part.log" &
    fi
    pids+=($!)
  done < "$parts/index"
  failed=0
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  if [[ $failed -ne 0 ]]; then
    cat "$parts"/*.log >&2 || true
    echo "fleet pool: products upload failed" >&2
    exit 1
  fi
  sed 's/^[^ ]* /sha256:/' "$parts/index" | paste -s -d , - > "$dir/products.parts"
  echo "fleet pool: $(wc -l < "$parts/index") part(s) uploaded ($route) in $(( $(date +%s) - start ))s"
  rm -f "$parts"/part[0-9]
  ;;
submit)
  : "${HEAD_SHA:?}"
  if [[ -z "${PRODUCTS:-}" ]]; then
    PRODUCTS="$(cat "$dir/products.parts" 2>/dev/null || true)"
    [[ -n "$PRODUCTS" ]] || { echo "no products: set PRODUCTS or run upload first" >&2; exit 1; }
  fi
  export PRODUCTS
  pick_route || exit 1
  date +%s > "$dir/started"
  rm -f "$dir/exit" "$dir/finished" "$dir/result.tgz"
  if [[ "$(cat "$dir/route")" == public ]]; then
    # The route fixes the repository, the commit (the token's), the script, the artifact and timeout=1800.
    args=()
    for s in "${skips[@]}"; do args+=(--skip "$s"); done
    ( trap '' HUP; exec bash -c '
      public="$1" dir="$2"; shift 2
      python3 -I "$public" run --products "$PRODUCTS" "$@" --out "$dir/result.tgz" --timeout 2400 --queue-timeout 900
      echo $? > "$dir/exit"; date +%s > "$dir/finished"
    ' _ "$public" "$dir" "${args[@]}" ) > "$dir/step.log" 2>&1 < /dev/null &
    echo $! > "$dir/pid"
    echo "submitted by OIDC to the controller's public route in the background (pid $!)"
    touch "$dir/submitted"
    exit 0
  fi
  # upload chose the route in its own process (pick_route then returns early here), so the client it fetched is
  # named again: unset, `set -u` killed this submit and the Mac ran the simulator tests itself.
  client="$dir/fleet-client"
  args=()
  for s in "${skips[@]}"; do args+=(--arg "skip=$s"); done
  # Never nohup here: on a fleet Mac's runner, which has no console session, macOS nohup exits 127 with "can't
  # detach from console" and never runs the command (cmux run 49876601405, job 153703519395, 2026-12-16: no pool
  # step reached the controller, and collect waited 25 minutes for an exit file nothing would write). An ignored
  # SIGHUP stays ignored across exec, which is all nohup was for.
  ( export CMUX_CI_CONTROLLER="$CONTROLLER"; trap '' HUP; exec bash -c '
    client="$1" dir="$2"; shift 2
    python3 "$client/ci-client.py" run --class simulator --os linux --script scripts/ci/ios-sim-linux-test.sh \
      --ref "$HEAD_SHA" --repo manaflow-ai/cmux --env "CMUX_IOS_PRODUCTS=$PRODUCTS" --arg suite=kit "$@" \
      --arg timeout=1800 --artifact artifacts/ios-sim-linux/result.tgz --timeout 2400 --queue-timeout 900
    echo $? > "$dir/exit"; date +%s > "$dir/finished"
  ' _ "$client" "$dir" "${args[@]}" ) > "$dir/step.log" 2>&1 < /dev/null &
  echo $! > "$dir/pid"
  echo "submitted in the background (pid $!)"
  touch "$dir/submitted"
  ;;
collect)
  verdict=none
  seconds=0
  if [[ ! -f "$dir/submitted" ]]; then
    reason="no pool run was submitted for this job"
  else
    wait_s="${CMUX_IOS_SIM_POOL_WAIT:-1500}"
    end=$(( $(date +%s) + wait_s ))
    pid="$(cat "$dir/pid" 2>/dev/null || true)"
    gone=""
    while [[ ! -f "$dir/exit" && $(date +%s) -lt $end ]]; do
      # A submitter that ended without writing exit never will: stop waiting for it.
      if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
        sleep 1; [[ -f "$dir/exit" ]] || { gone=1; break; }
      fi
      sleep 2
    done
    status="$(cat "$dir/exit" 2>/dev/null || echo unfinished)"
    [[ -n "$gone" && "$status" == unfinished ]] && status="gone: the submitter ended with no exit status"
    step="$(grep -o -E 'step [0-9a-f]{24}' "$dir/step.log" 2>/dev/null | head -1 | cut -d' ' -f2)"
    if [[ -n "$step" && "$(cat "$dir/route" 2>/dev/null)" != public ]]; then
      python3 "$dir/fleet-client/ci-client.py" artifact "$step" "$dir/result.tgz" >&2 \
        || python3 "$dir/fleet-client/ci-client.py" artifact --failed "$step" "$dir/result.tgz" >&2 || true
    fi
    if [[ -s "$dir/result.tgz" ]]; then
      mkdir -p "$dir/result" && {
        if command -v pigz >/dev/null 2>&1; then
          pigz -dc "$dir/result.tgz" | tar -xf - -C "$dir/result"
        else
          tar -xzf "$dir/result.tgz" -C "$dir/result"
        fi
      } 2>/dev/null || true
    fi
    if [[ -f "$dir/result/summary.txt" ]]; then
      cat "$dir/result/summary.txt" >&2
      grep -E -A400 '<failure|<error' "$dir/result/junit.xml" 2>/dev/null | head -80 >&2 || true
    else
      tail -n 40 "$dir/step.log" >&2 2>/dev/null || true
    fi
    cases="$(grep -c '<testcase' "$dir/result/junit.xml" 2>/dev/null || true)"
    cases="${cases:-0}"
    if [[ "$status" == 0 && "$cases" -gt 0 ]]; then
      verdict=pass; reason="step ${step:-?} passed $cases tests"
    elif [[ "$status" == 1 && "$cases" -gt 0 ]]; then
      verdict=fail; reason="step ${step:-?} ran $cases tests and some failed"
    else
      reason="step ${step:-none} gave no verdict (exit $status, $cases test cases)"
    fi
    [[ "$(cat "$dir/route" 2>/dev/null)" == public ]] && reason="$reason (submitted by OIDC)"
    if [[ -f "$dir/finished" ]]; then
      seconds=$(( $(cat "$dir/finished") - $(cat "$dir/started") ))
    fi
  fi
  echo "$verdict $seconds $reason"
  ;;
*)
  echo "usage: ios-sim-pool.sh pack|pack-fixtures OUT|upload|submit|collect" >&2
  exit 2
  ;;
esac
