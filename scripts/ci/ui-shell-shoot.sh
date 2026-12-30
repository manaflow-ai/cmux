#!/usr/bin/env bash
# A tiny Swift UI build and shoot (Leo 2026-11-29: "if we do indeed have a swift shell then let's just build more
# swift shells and redirect 99% of these ui things to, if they can't otherwise be hotswapped, do tiny builds"):
# build only the UI shell host that draws SCENE (Prototypes/UiLayerHost, one SwiftPM product, never the app), shoot
# the scene, and tar the PNGs with receipt.json (build_s, shoot_s, the host's per-scene receipt).
#
#   scripts/ci/ui-shell-shoot.sh --scene tabs [--variant pinned-tabs-gap] [--appearance light,dark] [--out DIR] [--jobs N]
#   scripts/ci/ui-shell-shoot.sh --list-products   # host products in this checkout, without a Swift build
#   scripts/ci/ui-shell-shoot.sh --list            # every host's scenes and variants, JSON (builds every host)
#   scripts/ci/ui-shell-shoot.sh --build-all       # builds every host product, shoots nothing
#   scripts/ci/ui-shell-shoot.sh --gallery [--scene a,b] [--appearance light,dark] [--jobs N]
#                                                  # builds the gallery (cmux-ui-gallery: every host's scenes) and
#                                                  # shoots every state of every scene, both looks by default
#   scripts/ci/ui-shell-shoot.sh --build-all --gallery   # both: the "ui shells build" CI job (it diffs the shots
#                                                  # against the base, scripts/ci/ui-gallery-diff.py)
#
#   cmux-ci run --class light --display --script scripts/ci/ui-shell-shoot.sh --ref SHA \
#     --arg=--scene --arg=tabs --arg=--appearance --arg=light,dark \
#     --artifact Prototypes/UiLayerHost/.build/ui-shell-shoot.tar
#
# CMUX_UI_SHOOT_BATCH_SIZE opts into grouping adjacent same-host scenes in parallel mode (default 1).
# Batches never reduce the number of independent work items below the useful worker count.
# --scene takes a comma list; each scene's host comes from scripts/cmux-next/check-ui-shell-scenes.py
# catalog (legacy --product-for fallback), and only those hosts build. OUT defaults to Prototypes/UiLayerHost/.build/ui-shell-shoot; the tar
# is OUT's parent's ui-shell-shoot.tar. On a fleet step the Xcode is chosen the way run-swift-testing-suites.sh
# chooses it. Prints `ui-shell-shoot: {...}` with the timings.
set -euo pipefail
# cmux-ci-warm-contract: swiftpm-v1

# The pre-discovery scene checker reads this literal from the overlaid script.
# Runtime discovery below replaces it with the products in the source checkout.
HOST_PRODUCTS=(cmux-ui-layer cmux-ui-home cmux-ui-layout cmux-ui-browser cmux-ui-agentpane cmux-ui-screen cmux-ui-settings
  cmux-ui-cloud cmux-ui-actions cmux-ui-accounts cmux-ui-gallery)

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
package="$repo/Prototypes/UiLayerHost"
out="$package/.build/ui-shell-shoot"
scene_check="$repo/scripts/cmux-next/check-ui-shell-scenes.py"
scenes="" variant="" appearance="" mode=shoot gallery=0 jobs="${CMUX_UI_SHOOT_JOBS:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --scene) scenes="${2:?--scene needs a name}"; shift 2 ;;
    --variant) variant="${2:?--variant needs a name}"; shift 2 ;;
    --appearance) appearance="${2:?--appearance needs light, dark or light,dark}"; shift 2 ;;
    --out) out="${2:?--out needs a folder}"; shift 2 ;;
    --jobs) jobs="${2:?--jobs needs a positive integer}"; shift 2 ;;
    --list) mode=list; shift ;;
    --list-products) mode=products; shift ;;
    --build-all) mode=build; shift ;;
    --gallery) gallery=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "ui-shell-shoot: unknown argument $1" >&2; exit 64 ;;
  esac
done
if [ "$mode" = shoot ] && [ -z "$scenes" ] && [ "$gallery" = 0 ]; then
  echo "ui-shell-shoot: give --scene NAME[,NAME] (or --list-products, --list, --build-all)" >&2
  exit 64
fi

# The checked-out package is the source of truth, including when the CI script is an overlay.
list_products() {
  python3 - "$package/Package.swift" <<'PY'
import re
import sys

manifest = open(sys.argv[1], encoding="utf-8").read()
products = re.findall(
    r'\.executable\s*\(\s*name\s*:\s*"([^"]+)"\s*,\s*targets\s*:\s*\[\s*"([^"]+)"',
    manifest,
)
targets = {
    name: body
    for name, body in re.findall(
        r'\.executableTarget\s*\(\s*name\s*:\s*"([^"]+)"(.*?)\bpath\s*:\s*"[^"]+"',
        manifest,
        re.DOTALL,
    )
}
for product, target in products:
    if product == "cmux-ui-layer-watch":
        continue
    if target == "UiGallery" or '"UiShellShootKit"' in targets.get(target, ""):
        print(product)
PY
}
if [ "$mode" = products ]; then
  list_products
  exit
fi

if [ -n "${CMUX_CI_STEP_KEY:-}" ] && [ -z "${DEVELOPER_DIR:-}" ]; then
  xcode_env="$(mktemp)"
  GITHUB_ENV="$xcode_env" CMUX_CI_SKIP_XCODE_SELECT=1 "$repo/scripts/select-ci-xcode.sh" >&2
  DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$xcode_env" | tail -n 1)"
  rm -f "$xcode_env"
  [ -n "$DEVELOPER_DIR" ] || { echo "error: select-ci-xcode.sh selected no Xcode" >&2; exit 1; }
  export DEVELOPER_DIR
fi
# Align SDKROOT with package-test-lane.sh and swift-isolation-typecheck.sh so warm SwiftPM module caches stay valid.
if [ "$(uname -s)" = Darwin ] && [ -n "${DEVELOPER_DIR:-}" ]; then
  sdk="$(env -u SDKROOT DEVELOPER_DIR="$DEVELOPER_DIR" xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if [ -n "$sdk" ] && [ -d "$sdk" ]; then
    export SDKROOT="$sdk"
  fi
fi

now() { python3 -c 'import time; print(time.monotonic())'; }
since() { python3 -c "import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 2))" "$1" "$(now)"; }

# The products to build: every host, or the hosts of the scenes asked for (in order, without repeats).
products=()
if [ "$mode" = shoot ] && [ "$gallery" = 1 ]; then
  products=(cmux-ui-gallery)
elif [ "$mode" = shoot ]; then
  scene_plan="$(python3 - "$scene_check" "$scenes" <<'PY'
import json
import subprocess
import sys

checker, scenes_raw = sys.argv[1:]
scenes = [s.strip() for s in scenes_raw.split(",") if s.strip()]
if not scenes:
    sys.exit("ui-shell-shoot: no scenes requested")

# The JSON listing is sorted by product, whereas --product-for uses manifest
# order. Preserve the latter for ambiguous scenes and older checkers.
candidates = {}
try:
    info = json.loads(subprocess.check_output([sys.executable, checker, "--json"], text=True, timeout=30))
    for product, meta in info.items():
        if product != "cmux-ui-gallery":
            for scene in meta["scenes"]:
                candidates.setdefault(scene, set()).add(product)
except (subprocess.SubprocessError, OSError, ValueError, TypeError, AttributeError, KeyError):
    candidates = {}

resolved = {}
for scene in scenes:
    if scene not in resolved:
        matches = candidates.get(scene, set())
        if len(matches) == 1:
            product = next(iter(matches))
        else:
            product = subprocess.check_output(
                [sys.executable, checker, "--product-for", scene], text=True, timeout=30
            ).strip()
        if not product or any(c in product + scene for c in "\t\r\n"):
            sys.exit("ui-shell-shoot: invalid scene plan entry")
        resolved[scene] = product
    print(resolved[scene] + "\t" + scene)
PY
  )"
  while IFS=$'\t' read -r product scene; do
    case " ${products[*]-} " in *" $product "*) ;; *) products+=("$product") ;; esac
  done < <(printf '%s\n' "$scene_plan")
else
  product_names="$(list_products)"
  HOST_PRODUCTS=()
  while IFS= read -r product; do
    if [ -n "$product" ]; then HOST_PRODUCTS+=("$product"); fi
  done < <(printf '%s\n' "$product_names")
  products=(${HOST_PRODUCTS[@]+"${HOST_PRODUCTS[@]}"})
fi

# Skip DWARF/dSYM generation and index-while-building (and respect CMUX_CI_CPU_BUDGET)
# using the same knobs as package-test-lane.sh / run-swift-testing-suites.sh.
swift_build_args=()
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$script_dir/swift-test-debug-info.sh" ]; then
  # shellcheck source=scripts/ci/swift-test-debug-info.sh
  source "$script_dir/swift-test-debug-info.sh"
  swift_build_args=(${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"})
else
  swift_build_debug_default=none
  [ -z "${CMUX_SWIFT_SANITIZE:-}" ] || swift_build_debug_default=dwarf
  case "${CMUX_SWIFT_TEST_DEBUG_INFO:-$swift_build_debug_default}" in
    dwarf) ;;
    none) swift_build_args=(-debug-info-format none) ;;
    *) echo "CMUX_SWIFT_TEST_DEBUG_INFO must be dwarf or none (got '${CMUX_SWIFT_TEST_DEBUG_INFO}')" >&2; exit 2 ;;
  esac
  swift_build_index_default=off
  [ "$(uname -s)" = Darwin ] || swift_build_index_default=auto
  case "${CMUX_SWIFT_TEST_INDEX_STORE:-$swift_build_index_default}" in
    off) swift_build_args+=(--disable-index-store) ;;
    on) swift_build_args+=(--enable-index-store) ;;
    auto) ;;
    *) echo "CMUX_SWIFT_TEST_INDEX_STORE must be off, on, or auto (got '${CMUX_SWIFT_TEST_INDEX_STORE}')" >&2; exit 2 ;;
  esac
  if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
    swift_build_args+=(--jobs "$CMUX_CI_CPU_BUDGET")
  fi
fi

if { [ -f "$package/Package.resolved" ] || [ -f "$package/.build/workspace-state.json" ]; } && [ "${CMUX_SWIFTPM_SKIP_UPDATE:-1}" != 0 ]; then
  swift_build_args+=(--skip-update)
fi

warm_guard_ready=0
if [ -f "$script_dir/swiftpm-binary-module-guard.sh" ]; then
  # shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
  source "$script_dir/swiftpm-binary-module-guard.sh"
  if [ "${CMUX_UI_SHELL_SKIP_GUARD:-0}" != 1 ]; then
    warm_guard_ready=1
    if [ -z "${CMUX_SWIFTPM__SWIFT_VERSION_B64:-}" ] && declare -F swiftpm_capture_swift_version_b64 >/dev/null 2>&1; then
      CMUX_SWIFTPM__SWIFT_VERSION_B64="$(swiftpm_capture_swift_version_b64)"
      [ -z "$CMUX_SWIFTPM__SWIFT_VERSION_B64" ] || export CMUX_SWIFTPM__SWIFT_VERSION_B64
    fi
  fi
fi

# swift build's compiler errors and its last lines: `tail -n 5` alone kept only "Failed frontend command" and hid the
# error itself (ui shells build run 46275212249).
report_build_log() {
  local log="$1" status="$2"
  # Colour codes come before "error:" on a diagnostic: strip them (perl; macOS sed reads no \x1b) before the match,
  # and keep the source lines under it (run 46298684086 printed "SwiftCompile ... failed" and code, never the message).
  if [ "$status" -ne 0 ]; then
    perl -pe 's/\e\[[0-9;]*m//g' "$log" | grep -E -A4 '(^|: )error: ' | head -n 80 || true
  fi
  tail -n 5 "$log"
}

build_product() {
  local log="$out.build-$1.log" status=0
  mkdir -p "$(dirname "$log")"
  swift build --package-path "$package" ${swift_build_args[@]+"${swift_build_args[@]}"} --product "$1" > "$log" 2>&1 || status=$?
  report_build_log "$log" "$status"
  return "$status"
}

build_all_products() {
  local log="$out.build-all.log" status=0
  mkdir -p "$(dirname "$log")"
  swift build --package-path "$package" ${swift_build_args[@]+"${swift_build_args[@]}"} > "$log" 2>&1 || status=$?
  report_build_log "$log" "$status"
  return "$status"
}

build_args=()
for product in ${products[@]+"${products[@]}"}; do build_args+=(--product "$product"); done
echo "ui-shell-shoot: building ${products[*]-} (swift build --package-path Prototypes/UiLayerHost)" >&2
# A binary target's framework (WebRTC.xcframework, which cmux-ui-screen and the gallery link through CmuxScreenKit)
# is not copied next to the executables by swift build's build system, and the host aborts at launch (dyld: Library
# not loaded: @rpath/WebRTC.framework). Link each xcframework's macOS slice into the bin dir's PackageFrameworks,
# one of the executables' rpaths.
link_package_frameworks() {
  local bin="$1" framework name
  mkdir -p "$bin/PackageFrameworks"
  while IFS= read -r framework; do
    name="$(basename "$framework")"
    [ -e "$bin/$name" ] || [ -e "$bin/PackageFrameworks/$name" ] || ln -s "$framework" "$bin/PackageFrameworks/$name"
  done < <(find "$package/.build/artifacts" -path '*.xcframework/macos-*/*.framework' -prune -type d 2>/dev/null)
}

resolve_bin_dir() {
  if declare -F swiftpm_cached_bin_path >/dev/null 2>&1; then
    swiftpm_cached_bin_path "$package" ${swift_build_args[@]+"${swift_build_args[@]}"}
    return $?
  fi
  swift build --package-path "$package" ${swift_build_args[@]+"${swift_build_args[@]}"} --show-bin-path
}

ui_prism_state=""
ui_prism_filter=""
if [ "$mode" = build ] && [ "$gallery" = 0 ] && [ -f "$script_dir/reuse_package_results.py" ]; then
  # Pure `--build-all` (no `--gallery`, no shot artifacts) is a headless compile-verdict gate on
  # Prototypes/UiLayerHost. Probe local prismd L1 AC before binary artifact prefetch and swift build.
  # Strip slot-dependent scheduling/cache flags (`--jobs N`, `--skip-update`) from the key so warm
  # and cold slots with different CPU budgets share the same compile-verdict cache entry.
  ui_prism_filter="$(python3 -I -B - "${products[*]-}" ${swift_build_args[@]+"${swift_build_args[@]}"} <<'PY' 2>/dev/null || true
import hashlib, sys
prods = sys.argv[1]
raw_args = sys.argv[2:]
semantic = []
i = 0
while i < len(raw_args):
    tok = raw_args[i]
    if tok == "--jobs":
        i += 2
        continue
    if tok.startswith("--jobs=") or tok == "--skip-update":
        i += 1
        continue
    semantic.append(tok)
    i += 1
sig = hashlib.sha256((prods + "\0" + " ".join(semantic)).encode("utf-8")).hexdigest()[:16]
print(f"ui-shell-build-all:{sig}")
PY
)"
  if [ -n "$ui_prism_filter" ]; then
    ui_prism_state="$(mktemp -t ui-shell-prism-state.XXXXXX)"
    ui_prism_hits="$(mktemp -t ui-shell-prism-hits.XXXXXX)"
    CMUX_CI_DISPLAY_ROUTED=0 python3 -I -B "$script_dir/reuse_package_results.py" \
      --repo "$repo" --package Prototypes/UiLayerHost \
      --state "$ui_prism_state" --hits-out "$ui_prism_hits" \
      --filter "$ui_prism_filter" \
      --suite-config debug \
      --suite-debug-info "${CMUX_SWIFT_TEST_DEBUG_INFO:-none}" \
      --suite-index-store "${CMUX_SWIFT_TEST_INDEX_STORE:-off}" \
      --suite-sanitize "${CMUX_SWIFT_SANITIZE:-}" \
      --overlay-scope ui-shell-shoot \
      --suite-check >/dev/null 2>&1 || true
    if [ -s "$ui_prism_hits" ] && grep -qxF "$ui_prism_filter" "$ui_prism_hits"; then
      echo "ui-shell-shoot: prismd L1 AC hit (Prototypes/UiLayerHost, $ui_prism_filter)" >&2
      echo "ui-shell-shoot: {\"mode\": \"build\", \"products\": \"${products[*]-}\", \"build_s\": 0.0, \"prismd_hit\": true}"
      rm -f "$ui_prism_state" "$ui_prism_hits"
      exit 0
    fi
    rm -f "$ui_prism_hits"
  fi
fi

seeded_by_guard=0
if [ "$warm_guard_ready" -eq 1 ] && declare -F swiftpm_binary_module_guard >/dev/null 2>&1; then
  swiftpm_binary_module_guard "$package" "$package/.build" || exit $?
  seeded_by_guard=1
fi
t=$(now)
if declare -F github_git_auth_env >/dev/null 2>&1; then
  github_git_auth_env
fi
if [ "$seeded_by_guard" -eq 0 ] && declare -F swiftpm_seed_binary_artifacts >/dev/null 2>&1; then
  swiftpm_seed_binary_artifacts "$package" ${swift_build_args[@]+"${swift_build_args[@]}"} >&2
fi
bin_dir=""
if [ "$mode" = build ] && [ "${CMUX_UI_SHOOT_SINGLE_BUILD:-1}" != 0 ]; then
  # Single SwiftPM build compiles every executable product of Prototypes/UiLayerHost in one graph
  # planning pass instead of N serial `swift build --product` invocations (~10x fewer plans/relinks).
  # Verify every discovered host product exists in bin_dir afterward and fall back only for any missing one.
  build_all_products || { echo "ui-shell-shoot: build-all did not build" >&2; exit 1; }
  bin_dir="$(resolve_bin_dir)"
  for product in ${products[@]+"${products[@]}"}; do
    if [ ! -x "$bin_dir/$product" ]; then
      build_product "$product" || { echo "ui-shell-shoot: $product did not build" >&2; exit 1; }
    fi
  done
elif [ "$mode" = build ] || [ ${#products[@]} -gt 1 ]; then
  # One product per swift build: `--product` takes one name.
  for product in ${products[@]+"${products[@]}"}; do
    build_product "$product" || { echo "ui-shell-shoot: $product did not build" >&2; exit 1; }
  done
else
  build_product "${products[0]}" || { echo "ui-shell-shoot: ${products[0]} did not build" >&2; exit 1; }
fi
build_s=$(since "$t")
[ -n "$bin_dir" ] || bin_dir="$(resolve_bin_dir)"
link_package_frameworks "$bin_dir"

if [ "$mode" = build ] && [ "$gallery" = 0 ]; then
  if [ -n "$ui_prism_state" ] && [ -s "$ui_prism_state" ] && [ -n "$ui_prism_filter" ] && [ -f "$script_dir/reuse_package_results.py" ]; then
    CMUX_CI_DISPLAY_ROUTED=0 python3 -I -B "$script_dir/reuse_package_results.py" \
      --repo "$repo" --state "$ui_prism_state" --suite-record "$ui_prism_filter" >/dev/null 2>&1 || true
  fi
  [ -z "$ui_prism_state" ] || rm -f "$ui_prism_state"
  echo "ui-shell-shoot: {\"mode\": \"build\", \"products\": \"${products[*]-}\", \"build_s\": $build_s}"
  exit 0
fi
[ -z "$ui_prism_state" ] || rm -f "$ui_prism_state"

if [ "$gallery" = 1 ]; then
  # Every state of every scene from the one gallery build, both looks unless --appearance says otherwise.
  # Because UiShellShootKit renders offscreen via cacheDisplay (zero WindowServer focus, zero TCC, ~61 MB/proc),
  # multiple scene shards run in parallel in isolated temp HOME/TMPDIR worlds (controlled by --jobs / CMUX_UI_SHOOT_JOBS).
  # A state that fails to draw is named in gallery.json and the log (exit 1); none drawing is exit 2.
  rm -rf "$out"
  mkdir -p "$out"
  tour="$(dirname "$out")/ui-gallery-tour"
  tour_pid=""
  tour_log=""
  tour_world=""
  tour_status=skipped
  if [ -z "$scenes" ] && [ "${CMUX_UI_SHOOT_OVERLAP_TOUR:-1}" != 0 ]; then
    # Start the dark-mode tour video concurrently with the offscreen gallery shards:
    # --tour only reads $bin_dir/cmux-ui-gallery and writes into its own $tour folder,
    # hiding gallery shoot_s (~60-100s) behind tour encoding. Isolated HOME/TMPDIR keeps
    # tour state completely separate from every gallery shard.
    rm -rf "$tour"
    tour_world="$(mktemp -d "${TMPDIR:-/tmp}/cmux-ui-tour.XXXXXX")"
    tour_log="$tour_world/tour.log"
    (
      mkdir -p "$tour_world/home/tmp" "$tour_world/home/.config" "$tour_world/home/.cache"
      HOME="$tour_world/home" \
      TMPDIR="$tour_world/home/tmp/" \
      XDG_CONFIG_HOME="$tour_world/home/.config" \
      XDG_CACHE_HOME="$tour_world/home/.cache" \
        "$bin_dir/cmux-ui-gallery" --tour "$tour" --appearance dark --seconds 1.5
    ) >"$tour_log" 2>&1 &
    tour_pid=$!
  fi
  status=0
  t=$(now)
  python3 - "$bin_dir/cmux-ui-gallery" "$out" "${appearance:-light,dark}" "$scenes" "$scene_check" "$jobs" <<'PY' || status=$?
import concurrent.futures
import json
import os
import queue
import shutil
import subprocess
import sys
import tempfile

binary, out, appearance, scenes_arg, scene_check, jobs_raw = sys.argv[1:]
default_jobs = min(os.cpu_count() or 4, 8)
jobs = max(1, int(jobs_raw)) if jobs_raw.strip() else default_jobs
dynamic_shards = os.environ.get("CMUX_UI_GALLERY_DYNAMIC_SHARDS", "1").strip() != "0"

scene_list = [s.strip() for s in scenes_arg.split(",") if s.strip()]
if not scene_list and jobs > 1 and os.path.isfile(scene_check):
    try:
        raw = subprocess.check_output([sys.executable, scene_check, "--json"], text=True, timeout=30)
        info = json.loads(raw)
        g = info.get("cmux-ui-gallery") or {}
        if isinstance(g, dict) and isinstance(g.get("scenes"), list):
            scene_list = [str(s) for s in g["scenes"] if str(s).strip()]
    except Exception:
        scene_list = []

def _isolated_env(world):
    home = os.path.join(world, "home")
    tmp = os.path.join(home, "tmp")
    for p in (home, tmp, os.path.join(home, ".config"), os.path.join(home, ".cache")):
        os.makedirs(p, mode=0o700, exist_ok=True)
    env = dict(os.environ)
    env.update({
        "HOME": home,
        "TMPDIR": tmp + "/",
        "XDG_CONFIG_HOME": os.path.join(home, ".config"),
        "XDG_CACHE_HOME": os.path.join(home, ".cache"),
    })
    return env

def run_isolated(shard_out, shard_scenes, env=None):
    os.makedirs(shard_out, exist_ok=True)
    cmd = [binary, "--shoot", shard_out, "--appearance", appearance]
    if shard_scenes:
        cmd += ["--scene", ",".join(shard_scenes)]
    if env is not None:
        return subprocess.run(cmd, env=env, check=False).returncode
    with tempfile.TemporaryDirectory(prefix="cmux-ui-shoot-") as world:
        return subprocess.run(cmd, env=_isolated_env(world), check=False).returncode

if jobs <= 1 or len(scene_list) <= 1:
    sys.exit(run_isolated(out, scene_list))

shard_count = min(jobs, len(scene_list))
if dynamic_shards:
    # Dynamic work-stealing across shard_count isolated worker worlds prevents two slow
    # scenes (e.g. sidebar-states + all-themes) from landing in the same static bucket.
    work_q = queue.Queue()
    for idx, sc in enumerate(scene_list):
        work_q.put((idx, sc))
    shard_dirs = [os.path.join(out, f".gallery-scene-{idx}") for idx in range(len(scene_list))]
    codes = [0] * len(scene_list)

    def worker_loop():
        with tempfile.TemporaryDirectory(prefix="cmux-ui-shoot-") as world:
            env = _isolated_env(world)
            while True:
                try:
                    idx, sc = work_q.get_nowait()
                except queue.Empty:
                    return
                codes[idx] = run_isolated(shard_dirs[idx], [sc], env=env)

    with concurrent.futures.ThreadPoolExecutor(max_workers=shard_count) as pool:
        futs = [pool.submit(worker_loop) for _ in range(shard_count)]
        for f in futs:
            f.result()
else:
    shards = [[] for _ in range(shard_count)]
    for idx, sc in enumerate(scene_list):
        shards[idx % shard_count].append(sc)

    shard_dirs = [os.path.join(out, f".gallery-shard-{i}") for i in range(shard_count)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=shard_count) as pool:
        futs = [pool.submit(run_isolated, shard_dirs[i], shards[i]) for i in range(shard_count)]
        codes = [f.result() for f in futs]

merged_gallery = None
merged_receipt = None
png_count = 0
for sdir in shard_dirs:
    if not os.path.isdir(sdir):
        continue
    for entry in sorted(os.listdir(sdir)):
        src = os.path.join(sdir, entry)
        if entry == "gallery.json":
            try:
                data = json.load(open(src, encoding="utf-8"))
                if merged_gallery is None:
                    merged_gallery = data
                elif isinstance(merged_gallery, dict) and isinstance(data, dict):
                    for key in ("states", "shots", "results", "scenes"):
                        if isinstance(merged_gallery.get(key), list) and isinstance(data.get(key), list):
                            merged_gallery[key].extend(data[key])
                    for key in ("totalMs", "ms"):
                        if isinstance(merged_gallery.get(key), (int, float)) and isinstance(data.get(key), (int, float)):
                            merged_gallery[key] += data[key]
            except Exception:
                pass
        elif entry == "receipt.json":
            try:
                data = json.load(open(src, encoding="utf-8"))
                if merged_receipt is None:
                    merged_receipt = data
                elif isinstance(merged_receipt, dict) and isinstance(data, dict):
                    if isinstance(merged_receipt.get("shots"), list) and isinstance(data.get("shots"), list):
                        merged_receipt["shots"].extend(data["shots"])
                    if isinstance(merged_receipt.get("totalMs"), (int, float)) and isinstance(data.get("totalMs"), (int, float)):
                        merged_receipt["totalMs"] += data["totalMs"]
            except Exception:
                pass
        elif os.path.isfile(src):
            shutil.move(src, os.path.join(out, entry))
            if entry.endswith(".png"):
                png_count += 1
    shutil.rmtree(sdir, ignore_errors=True)

if merged_gallery is not None:
    json.dump(merged_gallery, open(os.path.join(out, "gallery.json"), "w", encoding="utf-8"), indent=2, sort_keys=True)
if merged_receipt is not None:
    json.dump(merged_receipt, open(os.path.join(out, "receipt.json"), "w", encoding="utf-8"), indent=2, sort_keys=True)

if png_count == 0:
    sys.exit(2)
if any(c != 0 for c in codes):
    sys.exit(1)
sys.exit(0)
PY
  shoot_s=$(since "$t")
  count="$(find "$out" -name '*.png' | wc -l | tr -d ' ')"
  # The gallery cycling through every state, as a video (tour.mp4 beside the shots; its frames stay out of the diff).
  if [ -n "$tour_pid" ]; then
    if [ "$status" -eq 2 ]; then
      kill "$tour_pid" 2>/dev/null || true
      wait "$tour_pid" 2>/dev/null || true
      rm -rf "$tour"
      tour_status=skipped
    else
      tour_status=0
      wait "$tour_pid" || tour_status=$?
      [ ! -s "$tour_log" ] || cat "$tour_log"
      [ ! -f "$tour/tour.mp4" ] || cp "$tour/tour.mp4" "$out/tour.mp4"
    fi
    rm -rf "$tour_world"
  elif [ -z "$scenes" ] && [ "$status" -ne 2 ]; then
    rm -rf "$tour"
    tour_status=0
    "$bin_dir/cmux-ui-gallery" --tour "$tour" --appearance dark --seconds 1.5 || tour_status=$?
    [ ! -f "$tour/tour.mp4" ] || cp "$tour/tour.mp4" "$out/tour.mp4"
  fi
  echo "ui-shell-shoot: {\"mode\": \"gallery\", \"build_s\": $build_s, \"shoot_s\": $shoot_s, \"pngs\": $count, \"status\": $status, \"tour\": \"$tour_status\"}"
  tar -cf "$(dirname "$out")/ui-shell-shoot.tar" -C "$out" .
  echo "ui-shell-shoot: $(dirname "$out")/ui-shell-shoot.tar" >&2
  # A state that failed to draw is reported, not a red: the diff job shows it; a gallery that drew nothing is.
  [ "$status" -ne 2 ] || exit 1
  exit 0
fi

if [ "$mode" = list ]; then
  for product in ${products[@]+"${products[@]}"}; do "$bin_dir/$product" --list; done
  exit 0
fi

rm -rf "$out"
mkdir -p "$out"
status=0
t=$(now)
# Shoot scenes in parallel across isolated ephemeral HOME/TMPDIR worlds (zero WindowServer focus, zero TCC, ~61 MB/proc).
python3 - "$bin_dir" "$out" "$build_s" "$scene_plan" "$variant" "$appearance" "$jobs" ${products[@]+"${products[@]}"} <<'PY' || status=$?
import concurrent.futures
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

bin_dir, out, build_s, scene_plan, variant, appearance, jobs_raw, *products = sys.argv[1:]
default_jobs = min(os.cpu_count() or 4, 8)
jobs = max(1, int(jobs_raw)) if jobs_raw.strip() else default_jobs
# Reuse exactly the plan that selected the built products.
tasks = [tuple(line.split("\t", 1)) for line in scene_plan.splitlines()]
scene_list = [scene for _, scene in tasks]

host_args = []
if variant:
    host_args += ["--variant", variant]
if appearance:
    host_args += ["--appearance", appearance]

# Opt in to bounded same-product batching to amortize renderer startup.
# Keep the legacy serial path and the default one-process-per-scene behavior.
batch_raw = os.environ.get("CMUX_UI_SHOOT_BATCH_SIZE", "").strip() or "1"
try:
    batch_size = int(batch_raw)
    if batch_size < 1:
        raise ValueError
except ValueError:
    sys.exit("ui-shell-shoot: CMUX_UI_SHOOT_BATCH_SIZE must be a positive integer")

work_items = []
if jobs <= 1 or len(tasks) <= 1:
    for prod in products:
        mine = [sc for p, sc in tasks if p == prod]
        if mine:
            work_items.append((prod, ",".join(mine), os.path.join(out, "." + prod)))
else:
    # Preserve the request order and leave enough work for every useful slot.
    # Do not coalesce repeated scenes into the same invocation.
    limit = min(batch_size, max(1, len(tasks) // jobs))
    idx = 0
    while idx < len(tasks):
        prod, sc = tasks[idx]
        group = [sc]
        end = idx + 1
        while end < len(tasks) and len(group) < limit:
            next_prod, next_scene = tasks[end]
            if next_prod != prod or next_scene in group:
                break
            group.append(next_scene)
            end += 1
        work_items.append((prod, ",".join(group), os.path.join(out, f".shot-{idx}-{prod}")))
        idx = end

def run_item(item):
    prod, sc_csv, folder = item
    os.makedirs(folder, exist_ok=True)
    cmd = [os.path.join(bin_dir, prod), "--shoot", folder, "--scene", sc_csv, *host_args]
    with tempfile.TemporaryDirectory(prefix="cmux-ui-shoot-") as world:
        home = os.path.join(world, "home")
        tmp = os.path.join(home, "tmp")
        for p in (home, tmp, os.path.join(home, ".config"), os.path.join(home, ".cache")):
            os.makedirs(p, mode=0o700, exist_ok=True)
        env = dict(os.environ)
        env.update({
            "HOME": home,
            "TMPDIR": tmp + "/",
            "XDG_CONFIG_HOME": os.path.join(home, ".config"),
            "XDG_CACHE_HOME": os.path.join(home, ".cache"),
        })
        rc = subprocess.run(cmd, env=env, check=False).returncode
    # A successful process can still omit part of a multi-scene batch.
    if rc == 0 and jobs > 1 and "," in sc_csv:
        try:
            with open(os.path.join(folder, "receipt.json"), encoding="utf-8") as receipt:
                data = json.load(receipt)
            rendered = {shot.get("scene") for shot in data.get("shots", [])
                        if shot.get("files") and not shot.get("error")}
            missing = sorted(set(sc_csv.split(",")) - rendered)
            if missing:
                raise ValueError("missing scene images: " + ", ".join(missing))
        except (OSError, ValueError, TypeError, AttributeError) as error:
            print(f"ui-shell-shoot: {prod}: incomplete batch: {error}", file=sys.stderr)
            rc = 1
    return prod, folder, rc

t0 = time.monotonic()
max_workers = min(jobs, len(work_items)) if work_items else 1
with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
    results = list(pool.map(run_item, work_items))
shoot_s = round(time.monotonic() - t0, 2)

shots, total_ms, exit_code = [], 0.0, 0
errors = []
for prod, folder, rc in results:
    if rc != 0 and exit_code == 0:
        exit_code = rc
    receipt = os.path.join(folder, "receipt.json")
    if not os.path.isfile(receipt):
        errors.append(f"{prod}: the host wrote no receipt")
        shots.append({"product": prod, "error": "the host wrote no receipt"})
        shutil.rmtree(folder, ignore_errors=True)
        continue
    data = json.load(open(receipt, encoding="utf-8"))
    total_ms += data.get("totalMs", 0)
    for shot in data.get("shots", []):
        shot["product"] = prod
        published, missing = [], []
        for name in shot.get("files", []):
            src = os.path.join(folder, name)
            if os.path.isfile(src):
                shutil.move(src, os.path.join(out, name))
                published.append(name)
            else:
                missing.append(name)
        shot["files"] = published
        if missing:
            shot["missing_files"] = missing
            errors.append(f"{prod}: declared files missing: {', '.join(missing)}")
        shots.append(shot)
    shutil.rmtree(folder, ignore_errors=True)

if not any(shot.get("files") for shot in shots):
    errors.append("no scene images produced")
if errors:
    exit_code = exit_code or 1
    for error in errors:
        print(f"ui-shell-shoot: {error}", file=sys.stderr)

report = {
    "scenes": scene_list, "variant": variant or None, "appearances": [a for a in appearance.split(",") if a],
    "products": products, "build_s": float(build_s), "shoot_s": shoot_s, "host_total_ms": round(total_ms, 1),
    "jobs": max_workers, "renderer_invocations": len(results),
    "runner": socket.gethostname(), "step": os.environ.get("CMUX_CI_STEP_KEY"),
    "files": [f for shot in shots for f in shot.get("files", [])], "shots": shots,
}
if errors:
    report["errors"] = errors
json.dump(report, open(os.path.join(out, "receipt.json"), "w", encoding="utf-8"), indent=2, sort_keys=True)
summary = {k: report[k] for k in ("scenes", "variant", "appearances", "products", "build_s", "shoot_s", "files")}
print("ui-shell-shoot:", json.dumps(summary, sort_keys=True))
sys.exit(exit_code)
PY
tar -cf "$(dirname "$out")/ui-shell-shoot.tar" -C "$out" .
echo "ui-shell-shoot: $(dirname "$out")/ui-shell-shoot.tar" >&2
exit "$status"

