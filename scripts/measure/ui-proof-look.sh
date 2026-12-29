#!/usr/bin/env bash
# The cmux/ui-proof look of a pull request, on a fleet Mac with a console session. A change with no Swift build
# (webviews, or web and the daemon's Rust) builds nothing: `hot-verify.py look` puts its layers into a copy of the
# published NIGHTLY (mode nightly, scripts/measure/ui_proof_look_plan.py). A change whose plan needs a Swift build, or
# a record= look, is a swap: the head's Swift built Release as the nightly builds it and swapped into a side-instance copy of the signed nightly
# (scripts/cmux-next/swap-binary.sh, as swap-binary-proof.sh), then `hot-verify.py look --head-app` shoots NIGHTLY's
# copy into before/ and the swapped copy, with the plan's rust and web layers put in, into after/ and steps/.
#   cmux-ci run --class exclusive --label measure --display --script scripts/measure/ui-proof-look.sh \
#     --ref <feat-cmux-next sha> --arg head=<sha> --arg pr=<N> [--arg state64=BASE64] [--arg video=0] \
#     [--arg nightly=URL] --artifact .build/ui-proof-look/report.tgz --timeout 5400
#   head=SHA       the pull request's head commit (the record names it)
#   pr=N           the pull request (its published web layer; the record's PR)
#   state64=B64    a hot-verify steps file ({"steps": [...]}, no kit), base64: the click-through after the change;
#                  else the default walk. The controller caps an arg at 2048 characters, so pass a real file
#                  gzipped: state64=$(gzip -9n < steps.json | base64 | tr -d '\n'); plain base64 still works
#   video=0        no video.mp4
#   hz=N           the refresh rate of the virtual main display the look runs on (default 120; hz=0: the Mac's own
#                  60 Hz screen). The video is the copy's own `window.record` (hot-verify.py Video): every frame the
#                  window server composites, so the screen's rate is the video's. Leo, 2026-12-14: 120 Hz videos
#                  on every UI PR
#   record=PATH    a recording script at the head (scripts/..., a .py), for a change that shows only while a gesture
#                  runs (cmux#78469: a tab drag torn off and brought back). The head and the nightly's own commit are
#                  then both built with CMUX_BENCH_HOOKS (lib/bench-swift-defines.sh: the debug.* control surface,
#                  never shipped), the script drives each copy through debug.mouse (--socket SOCK --cli CLI --out DIR
#                  [record_args]) and ui-proof-recording.py puts each case's held, landing and resting frames into
#                  before/ and after/ as captures of the record. The bench build of the nightly's commit is shot
#                  beside NIGHTLY itself first: the record's "drag bench hooks inert" step fails if they differ.
#   record_args=A  extra arguments for the script, joined by `+` (a ci-step arg has no spaces), e.g.
#                  record_args=--cases=b,d,e+--agent
# The swapped Swift is the change's own commits (merge base..head) applied onto the nightly's commit, as the look's
# daemon_from is, so after/ differs from before/ by the change alone. A plan the swap cannot carry (helpers, the FFI,
# Info.plist...) exits 3 with the plan's reasons. Prints UPL-PLAN, UPL-BUILD and UPL-RECORD; report.tgz holds look/
# (before/, after/, steps/, receipt.json, proof-record.md) and the logs. Nothing is posted: the caller reads
# look/proof-record.md and posts it (gh pr comment N --body-file proof-record.md). The copies are removed at the end.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/ui-proof-look"
rm -rf "$out" && mkdir -p "$out"
head="" pr="" state64="" video=1 nightly="" rec_script="" rec_args="" hz=120
for arg in "$@"; do
  case "$arg" in
    head=*) head="${arg#head=}" ;;
    pr=*) pr="${arg#pr=}" ;;
    state64=*) state64="${arg#state64=}" ;;
    video=0|video=1) video="${arg#video=}" ;;
    hz=0|hz=60|hz=120) hz="${arg#hz=}" ;;
    nightly=https://*) nightly="${arg#nightly=}" ;;
    record=*) rec_script="${arg#record=}" ;;
    record_args=*) rec_args="${arg#record_args=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || { echo "head= takes a 40-hex commit" >&2; exit 2; }
[[ "$pr" =~ ^[0-9]+$ ]] || { echo "pr= takes a pull request number" >&2; exit 2; }
if [[ -n "$rec_script" ]]; then
  [[ "$rec_script" =~ ^scripts/[A-Za-z0-9_./-]+\.py$ && "$rec_script" != *..* ]] \
    || { echo "record= takes a .py path under scripts/ at the head" >&2; exit 2; }
fi
[[ "$rec_args" =~ ^[A-Za-z0-9_,.=:+-]*$ ]] || { echo "record_args= takes letters, digits and _,.=:- words joined by +" >&2; exit 2; }
tool="$root/scripts/cmux-next/swap-binary.sh" side="$root/scripts/cmux-next/side-instance.sh"
hv="$root/scripts/cmux-next/hot-verify.py"
work="$(mktemp -d "${TMPDIR:-/tmp}/ui-proof-look.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
cleanup() {
  [[ -n "${vdisplay_pid:-}" ]] && kill "$vdisplay_pid" >/dev/null 2>&1
  python3 "$hv" stop --side upl-look --remove >/dev/null 2>&1 || true
  "$side" remove upl-head >/dev/null 2>&1 || true
  "$side" remove upl-base >/dev/null 2>&1 || true
  python3 "$hv" stop --side upl-inert --remove >/dev/null 2>&1 || true
  [[ -d "$work/onto" ]] && git -C "$root" worktree remove --force "$work/onto" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
echo "UPL host macOS $(sw_vers -productVersion) xcode=\"$(xcodebuild -version 2>/dev/null | tr '\n' ' ')\""

# NIGHTLY, as swap-binary-proof.sh takes it.
if [[ -z "$nightly" ]]; then
  nightly="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
measure_download_nightly_dmg "$nightly" "$work/nightly.dmg" "cmux-measure/1" "UPL" || { echo "UPL download failed"; exit 3; }
mkdir -p "$work/mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$work/mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$work/mnt"
app="$work/app/cmux NIGHTLY.app"
commit="$(plutil -extract CMUXCommit raw -o - "$app/Contents/Info.plist")"
echo "UPL nightly $nightly commit=$commit"
# A nightly stamps CMUXCommit with 7 hex, and a short sha cannot be fetched by itself: hot-apply resolves it from
# this checkout, the bundle, or a fetch of feat-cmux-next (origin, else the public repository).
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  short="$commit"
  commit="$(python3 -I "$root/scripts/cmux-next/hot-apply.py" app-commit "$app" --repo "$root" 2>/dev/null \
    | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d["commit"] if d["resolved"] else "")' 2>/dev/null || true)"
  [[ "$commit" =~ ^[0-9a-f]{40}$ && "$commit" == "$short"* ]] || { echo "UPL cannot resolve the nightly's CMUXCommit $short to a full commit"; exit 3; }
  echo "UPL nightly commit $short is $commit"
fi

# A fleet step source has no origin, and hot-verify plan reads origin/feat-cmux-next (fetching it from origin when
# absent): add origin as the public repository, and seed that ref from the step's own commit, which the controller
# runs only at a commit on feat-cmux-next or main, so the plan needs no fetch for it.
if ! git -C "$root" remote get-url origin >/dev/null 2>&1; then
  git -C "$root" remote add origin https://github.com/manaflow-ai/cmux.git
  echo "UPL no origin remote: added the public repository"
fi
git -C "$root" rev-parse --verify -q refs/remotes/origin/feat-cmux-next >/dev/null \
  || git -C "$root" update-ref refs/remotes/origin/feat-cmux-next HEAD
# A fleet step source is a partial clone of a bundle the step removes after checkout, with no origin: any later
# fetch then lazy-fetches the objects the filter left out (a thin pack's bases) from that bundle and dies
# ("could not fetch ... from promisor remote", step 0a796e7a). Point a promisor that is gone at the public repository.
promisor="$(git -C "$root" config --get extensions.partialclone 2>/dev/null || true)"
if [[ -n "$promisor" ]]; then
  purl="$(git -C "$root" config --get "remote.$promisor.url" 2>/dev/null || true)"
  if [[ -z "$purl" && ! -e "$promisor" ]] || [[ -n "$purl" && "$purl" != *://* && ! -e "$purl" ]]; then
    gone="${purl:-$promisor}"
    if [[ -z "$purl" ]]; then # the partial clone names the bundle path itself, not a remote
      filter="$(git -C "$root" config --get remote.origin.partialclonefilter 2>/dev/null || echo blob:none)"
      git -C "$root" config extensions.partialclone upl-public
      git -C "$root" config remote.upl-public.promisor true
      git -C "$root" config remote.upl-public.partialclonefilter "$filter"
      promisor=upl-public
    fi
    # The controller's git proxy when the worker names it (CMUX_CI_GIT_PROXY): GitHub from the office address stalled
    # the looks of steps 89f83cfe and 61c58ce4 (2026-12-01); the proxy fetches with the controller's own token.
    lazy=https://github.com/manaflow-ai/cmux.git
    [[ -z "${CMUX_CI_GIT_PROXY:-}" ]] || lazy="${CMUX_CI_GIT_PROXY%/}/manaflow-ai/cmux.git"
    git -C "$root" config "remote.$promisor.url" "$lazy"
    echo "UPL promisor $gone is gone: lazy fetches go to $lazy"
  fi
fi

# The plan against NIGHTLY: what the look will do, and whether a swap carries its build.
# The step's source is a shallow tree of the step's ref with no origin: measure_merge_base fetches both commits (origin,
# else the public repository, at depth 1 in a shallow tree, auto-gc off) and deepens until they share a base, which the
# onto-merge below needs. A hand-rolled origin-then-URL fetch here still died (step 0a796e7a, 2026-11-29).
# shellcheck source=fetch-commit.sh
source "$root/scripts/measure/fetch-commit.sh"
# The plan's own fork (the head's merge base with origin/feat-cmux-next, which hot-verify plan takes as the change's
# start when the nightly lags) needs the history between the nightly and that fork. In a shallow step source the
# merge base stopped at the shallow edge and came out as the nightly's commit, so a PR that had merged a newer base
# planned every commit since the nightly as its change and was refused for their FFI (cmux#67096, step 902ad4ca).
# All history since a day before the nightly's commit, for the head and the tip, makes that merge base exact; it runs
# before measure_merge_base so a deeper fork that needs older history is still fetched after it.
if [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]]; then
  tip="$(git -C "$root" rev-parse --verify -q 'refs/remotes/origin/feat-cmux-next^{commit}' || true)"
  measure_fetch_commit "$root" "$commit" 2>>"$out/fetch.err" || true
  since="$(python3 -I -c 'import sys, datetime; print(datetime.datetime.fromtimestamp(int(sys.argv[1]) - 86400, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' \
    "$(git -C "$root" show -s --format=%ct "$commit" 2>/dev/null || date +%s)")"
  # Each of measure_fetch_remotes in turn (origin, the host mirror, the public repository): the step's source has no
  # origin, so an origin-only fetch here never ran there.
  since_fetched=""
  while IFS= read -r remote; do
    measure_git_fetch "$root" --shallow-since="$since" "$remote" "$head" ${tip:+"$tip"} 2>>"$out/fetch.err" \
      && { since_fetched=1; break; }
  done < <(measure_fetch_remotes "$root")
  [[ -n "$since_fetched" ]] \
    && echo "UPL history since $since fetched for the head's own fork" \
    || echo "UPL could not fetch history since $since; the plan's own fork may stop at the shallow edge"
fi
fork="$(measure_merge_base "$root" "$commit" "$head" 2>"$out/fetch.err")" \
  || { echo "UPL cannot fetch $commit and $head with a shared history:"; cat "$out/fetch.err"; exit 3; }
echo "UPL merge base of the nightly commit and the head: $fork"
python3 "$hv" plan --source "sha:$head" --app "$app" --json >"$out/plan.json" 2>"$out/plan.err" || { cat "$out/plan.err"; exit 3; }
# The mode (ui_proof_look_plan.py): nightly, no build at all (a webviews or web+rust change: hot-verify look puts its
# layers into a copy of the published NIGHTLY, Leo 2026-12-15: "the look uses the published NIGHTLY plus hot-verify,
# with no build"); swap, the head's Swift built and swapped in (a Swift change, or record=); refuse, a build no swap
# carries. Before, a plan with no Swift build was refused here, and every look that ran built Swift Release cold
# (~510 s) and often cargo (~1,370 s), peaking at 22-28 GiB.
read -r mode onto rust < <(python3 -I "$root/scripts/measure/ui_proof_look_plan.py" "$out/plan.json" "$head" \
  ${rec_script:+--record})
echo "UPL-PLAN $(python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1])); print("layers=" + (",".join(p["layers"]) or "none"), "build=" + (";".join(p["build"]) or "none"))' "$out/plan.json") onto=$onto mode=$mode"
[[ "$mode" == swap || "$mode" == nightly ]] || { echo "UPL refused: a swap of the head's Swift does not carry this plan's build (plan.json)"; cat "$out/plan.json"; exit 3; }
if [[ "$mode" == swap && "$onto" == "$head" ]] && ! git -C "$root" merge-base --is-ancestor "$commit" "$head"; then
  # No daemon_from (no rust layer): the change's own commits onto the nightly's commit, by the look's recipe
  # (hot-verify.py onto_app), so the swapped Swift lacks nothing NIGHTLY has.
  tree="$(git -C "$root" merge-tree --write-tree --no-messages --merge-base="$fork" "$commit" "$head")" \
    || { echo "UPL the change does not apply cleanly onto the nightly's commit $commit"; exit 3; }
  stamp="$(git -C "$root" show -s --format=%ct "$head")"
  onto="$(GIT_AUTHOR_NAME=hot-verify GIT_AUTHOR_EMAIL=hot-verify@cmux.invalid GIT_COMMITTER_NAME=hot-verify \
    GIT_COMMITTER_EMAIL=hot-verify@cmux.invalid GIT_AUTHOR_DATE="@$stamp +0000" GIT_COMMITTER_DATE="@$stamp +0000" \
    git -C "$root" commit-tree --no-gpg-sign "$tree" -p "$commit" -m "hot-verify: $fork .. $head onto $commit")"
fi

# The head's Swift (onto the nightly's commit), swapped into a copy of NIGHTLY: mode swap only. A nightly look builds
# nothing here; hot-verify look applies the web layer and the rust layer (hot-apply's daemon) to NIGHTLY's own copy.
t0=$SECONDS
bench_args=() rust_args=() head_args=() base_app=""
if [[ "$mode" == swap ]]; then
if [[ -n "$rec_script" ]]; then
  # shellcheck source=../cmux-next/lib/bench-swift-defines.sh
  source "$root/scripts/cmux-next/lib/bench-swift-defines.sh"
  bench_args=(--swift-flags "$CMUX_BENCH_SWIFT_DEFINES")
  git -C "$root" show "$head:$rec_script" >"$work/record.py" 2>"$out/record-script.err" \
    || { echo "UPL record=$rec_script is not at the head $head"; cat "$out/record-script.err"; exit 3; }
  echo "UPL recording $rec_script with $CMUX_BENCH_SWIFT_DEFINES"
fi
"$tool" build "$onto" "$out/build-head" --like "$app" ${bench_args[@]+"${bench_args[@]}"} 2>"$out/build-head.err" | tee "$out/build-head.log" || { tail -30 "$out/build-head.err"; exit 1; }
"$side" make upl-head --from "$app" --label "cmux ui-proof head" --swap "$out/build-head" >"$out/make-head.log" 2>&1 || { cat "$out/make-head.log"; exit 1; }
head_app="$("$side" path upl-head)"
head_args=(--head-app "$head_app")
swift_s=$((SECONDS - t0))
if [[ -n "$rec_script" ]]; then
  # The base the recording moves from: the nightly's own commit, built the same way (bench hooks in), so the two
  # recordings differ by the change alone.
  "$tool" build "$commit" "$out/build-base" --like "$app" ${bench_args[@]+"${bench_args[@]}"} 2>"$out/build-base.err" | tee "$out/build-base.log" \
    || { tail -30 "$out/build-base.err"; exit 1; }
  "$side" make upl-base --from "$app" --label "cmux ui-proof base" --swap "$out/build-base" >"$out/make-base.log" 2>&1 \
    || { cat "$out/make-base.log"; exit 1; }
  base_app="$("$side" path upl-base)"
  echo "UPL-BUILD base (bench) commit=$commit swift_s=$((SECONDS - t0 - swift_s))"
fi
# Its daemon, when the plan has a rust layer: nothing CI publishes for a lane head, so cargo here, at the commit the
# look's rust layer names (daemon_from: --rust-binary; else the head: --rust-binary-head).
if [[ "$rust" == 1 ]]; then
  command -v cargo >/dev/null || { echo "UPL no cargo on this Mac to build the head's daemon (the plan has a rust layer)"; exit 3; }
  t1=$SECONDS
  git -C "$root" worktree add -q --detach "$work/onto" "$onto" || exit 1
  # A worktree checks out no submodule, and cmux-tui links libghostty-vt from ghostty-next (crates/ghostty-vt-sys
  # panics on an empty one: cmux#68944's look, step f92f800e, 2026-12-01). The step's own checkout at the commit
  # onto pins is used as is; else the submodule goes into the worktree, borrowing that checkout's objects.
  pin="$(git -C "$root" rev-parse -q --verify "$onto:ghostty-next" 2>/dev/null || true)"
  ghostty_src=""
  if [[ -n "$pin" && -f "$root/ghostty-next/build.zig" && "$(git -C "$root/ghostty-next" rev-parse -q HEAD 2>/dev/null)" == "$pin" ]]; then
    ghostty_src="$root/ghostty-next"
  else
    ref_args=()
    [[ -d "$root/ghostty-next/.git" || -f "$root/ghostty-next/.git" ]] && ref_args=(--reference "$root/ghostty-next")
    git -C "$work/onto" -c protocol.file.allow=always submodule update --init --depth 1 ${ref_args[@]+"${ref_args[@]}"} ghostty-next \
      >"$out/ghostty-next.log" 2>&1 || { echo "UPL the onto tree's ghostty-next submodule did not check out:"; tail -20 "$out/ghostty-next.log"; exit 1; }
    ghostty_src="$work/onto/ghostty-next"
  fi
  echo "UPL ghostty-next pin=${pin:-none} src=$ghostty_src"
  target="${CMUX_UI_PROOF_LOOK_TARGET:-$HOME/Library/Caches/cmux-next/ui-proof-look/target}" # warm across runs
  (cd "$work/onto/cmux-tui" && CMUX_GHOSTTY_SRC="$ghostty_src" CARGO_TARGET_DIR="$target" cargo build --release -p cmux-tui --bin cmux-tui) \
    >"$out/cargo.log" 2>&1 || { tail -30 "$out/cargo.log"; exit 1; }
  cp "$target/release/cmux-tui" "$work/cmux-tui"
  if python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("daemon_from") else 1)' "$out/plan.json"; then
    rust_args=(--rust-binary "$work/cmux-tui")
  else
    rust_args=(--rust-binary-head "$work/cmux-tui")
  fi
  echo "UPL-BUILD daemon cargo_s=$((SECONDS - t1))"
fi
echo "UPL-BUILD swift onto=$onto swift_s=$swift_s"
else
  echo "UPL-BUILD none: the published NIGHTLY with the plan's layers put in by hot-verify (mode=nightly)"
fi

state_args=() video_args=()
if [[ -n "$state64" ]]; then
  printf '%s' "$state64" | base64 -D >"$work/steps.json" 2>/dev/null || printf '%s' "$state64" | base64 -d >"$work/steps.json" \
    || { echo "UPL state64= is not base64" >&2; exit 2; }
  if [[ "$(head -c2 "$work/steps.json" | od -An -tx1 | tr -d ' \n')" == 1f8b ]]; then
    gunzip -c <"$work/steps.json" >"$work/steps.json.plain" || { echo "UPL state64= gzip does not inflate" >&2; exit 2; }
    mv "$work/steps.json.plain" "$work/steps.json"
  fi
  state_args=(--state "$work/steps.json")
fi
[[ "$video" == 0 ]] && video_args=(--no-video)
# The look on a virtual main display at hz= (scripts/ci/frame-pacing/vdisplay.m, as perf-stress-session.py's
# start_vdisplay): the minis' own screens are 60 Hz, and a window server compositing at 60 Hz gives 60 frames a
# second to any recorder. It ends with the script (cleanup) or by itself after 5400 s.
vdisplay_pid=""
if [[ "$video" == 1 && "$hz" != 0 ]]; then
  vd="$work/VDisplay.app/Contents"
  mkdir -p "$vd/MacOS" && cp "$root/scripts/ci/frame-pacing/VDisplay-Info.plist" "$vd/Info.plist"
  if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
      "$root/scripts/ci/frame-pacing/vdisplay.m" -o "$vd/MacOS/VDisplay" >"$out/vdisplay.build" 2>&1; then
    "$vd/MacOS/VDisplay" "$hz" 5400 main 1920x1200 >"$out/vdisplay.out" 2>&1 &
    vdisplay_pid=$!
    for _ in $(seq 60); do grep -q '^ready\|^error' "$out/vdisplay.out" 2>/dev/null && break; sleep 0.5; done
    line="$(grep -m1 '^ready\|^error' "$out/vdisplay.out" 2>/dev/null)"
    read -r -a parts < <(printf '%s\n' "$line")
    if [[ "${parts[0]:-}" == ready && "${parts[3]:-}" == "main=${parts[1]:-}" ]]; then
      echo "UPL display virtual ${hz} Hz main: $line"
    else
      echo "UPL display: the ${hz} Hz virtual display did not come up as main (${line:-no line}); the look runs on the Mac's own screen"
      kill "$vdisplay_pid" >/dev/null 2>&1; vdisplay_pid=""
    fi
  else
    echo "UPL display: vdisplay.m did not compile ($(tail -c 300 "$out/vdisplay.build" | tr '\n' ' ')); the look runs on the Mac's own screen"
  fi
fi
# The before copy: the bench build of NIGHTLY's own commit when there is one (record=), else NIGHTLY. A release NIGHTLY
# has no debug.window_snapshot, so on a Mac whose step user has no Screen Recording grant its before shots all failed
# ("could not create image from window", cmux#78469's look on 2026-12-11) and the record said "did not run"; the bench
# base takes them in-app, and before and after then differ by the change alone, as the recordings do.
# The CI worker exports the capture kit it carries (CMUX_CI_CAPTURE_KIT); pass it so the look captures with it.
kit_args=(); [[ -n "${CMUX_CI_CAPTURE_KIT:-}" ]] && kit_args=(--kit "$CMUX_CI_CAPTURE_KIT")
python3 "$hv" look --source "sha:$head" --pr "$pr" --app "${base_app:-$app}" ${head_args[@]+"${head_args[@]}"} ${kit_args[@]+"${kit_args[@]}"} --side upl-look \
  --out "$out/look" --record --no-post ${rust_args[@]+"${rust_args[@]}"} ${state_args[@]+"${state_args[@]}"} ${video_args[@]+"${video_args[@]}"} 2>&1 | tee "$out/look.log"
code=${PIPESTATUS[0]}
record="$out/look/proof-record.md"
# record=: the bench hooks' inert check, then the script on the base's copy and the head's.
# The recordings run whatever the still look said: they are their own captures, and the record judges both.
if [[ -n "$rec_script" ]]; then
  rec_tool="$root/scripts/measure/ui-proof-recording.py"
  inert_args=()
  # NIGHTLY beside the bench build of its own commit, at the look's screen. A plan with web or rust layers would put
  # them into the second copy too, so the check runs only for a Swift-only plan.
  if python3 -I -c 'import json,sys; sys.exit(0 if not json.load(open(sys.argv[1])).get("layers") else 1)' "$out/plan.json"; then
    python3 "$hv" look --source "sha:$head" --pr "$pr" --app "$app" --head-app "$base_app" ${kit_args[@]+"${kit_args[@]}"} --side upl-inert \
      --out "$out/inert" --no-video ${state_args[@]+"${state_args[@]}"} >"$out/inert.log" 2>&1 || true
    python3 -I "$rec_tool" inert "$out/inert/before" "$out/inert/after" >"$out/inert.json" 2>>"$out/inert.log"
    echo "UPL bench hooks inert: $(cat "$out/inert.json")"
    inert_args=(--inert "$out/inert.json")
  else
    echo "UPL bench hooks inert: not checked (the plan has layers the second copy would take)"
  fi
  extra=()
  [[ -z "$rec_args" ]] || IFS=+ read -r -a extra < <(printf '%s\n' "$rec_args")
  for pass in before:upl-base after:upl-head; do
    stage="${pass%%:*}" name="${pass#*:}"
    mkdir -p "$out/rec/$stage"
    if "$side" launch "$name" --parked -- --skip-onboarding >"$out/rec/$stage.launch.log" 2>&1; then
      sock="$("$side" socket "$name")" cli="$("$side" path "$name")/Contents/Resources/bin/cmux"
      ( eval "$("$side" cli-env "$name")"
        perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 900 python3 -I "$work/record.py" --socket "$sock" --cli "$cli" --out "$out/rec/$stage" \
          ${extra[@]+"${extra[@]}"} ) >"$out/rec/$stage.log" 2>&1 \
        || echo "UPL recording $stage exited $? ($(tail -c 300 "$out/rec/$stage.log" | tr '\n' ' '))"
    else
      echo "UPL recording $stage: the copy did not launch ($(tail -c 300 "$out/rec/$stage.launch.log" | tr '\n' ' '))"
    fi
    "$side" stop "$name" >/dev/null 2>&1 || true
  done
  python3 -I "$rec_tool" merge --look "$out/look" --before "$out/rec/before" --after "$out/rec/after" --pr "$pr" \
    --head "$head" --pushed-at "$(git -C "$root" show -s --format=%ct "$head")" ${inert_args[@]+"${inert_args[@]}"} \
    || code=1
fi
if [[ -f "$record" ]]; then
  echo "UPL-RECORD $(head -1 "$record") $(sed -n '2p' "$record" | cut -c1-200)"
else
  echo "UPL-RECORD none (look exit $code)"
fi
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz --exclude 'build-*/app' . 2>/dev/null || true
[[ "$code" == 0 && -f "$record" ]]
