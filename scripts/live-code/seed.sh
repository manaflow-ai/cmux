#!/usr/bin/env bash
# The live code build's DerivedData seed: a first `cmux live start --swift` build starts from the build a
# fleet Mac made of the same commit instead of compiling the app cold (docs/cmux-next/live-code.md).
# It is scripts/ci/seed_derived_data.py's record, prune and adopt on the live code build's own DerivedData,
# under its own key prefix, so compile admission's seeds stay what they were.
#   scripts/live-code/seed.sh prefix [TAG [CONFIG]]        the key prefix
#   scripts/live-code/seed.sh restore DD [REVISION [TAG [CONFIG]]]
#                                                          into an absent or empty DD: the seed of REVISION
#                                                          (default HEAD) or its nearest ancestor with one,
#                                                          input times replayed; exit 0 on a hit, 1 on a miss.
#                                                          A seed built in another DerivedData path is a miss.
#   scripts/live-code/seed.sh build REVISION [TAG [CONFIG]]
#                                                          the seed job: build.sh in a fresh DD recorded
#                                                          first, then pruned, saved under REVISION's key
#                                                          and kept on this Mac (CMUX_SEED_LOCAL_CACHE)
# Saving to R2 needs the bucket's credentials (scripts/ci/r2-cache.sh); without them the seed is kept on this
# Mac only, which still serves every later build here. build.sh restores by itself, CMUX_LIVE_CODE_SEED=0 skips.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
seed="python3 scripts/ci/seed_derived_data.py"
# Where any Mac reads the seed: the NEXT cache bucket the seed job (cmux-next-live-code-seed.yml) writes, public, no key.
export CI_CACHE_R2_PUBLIC_URL="${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache-next.cmux.com}"
path_marker=cmux-live-code-seed-derived-data  # the DerivedData path the seed was built in (restore checks it)
fingerprint() { # the toolchain and the package pins the DerivedData depends on
  { xcodebuild -version 2>/dev/null; shasum -a 256 cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved 2>/dev/null; } | shasum -a 256 | cut -c1-16
}
prefix() { echo "live-code-derived-data-v1-${2:-live-code}-${3:-debug}-$(uname -s)-$(uname -m)-$(fingerprint)-"; }
case "${1:-}" in
  prefix) prefix "$@" ;;
  restore)
    dd="${2:?usage: seed.sh restore DD [REVISION [TAG [CONFIG]]]}"
    if [[ -d "$dd/Build" ]]; then echo "live-code seed: $dd already has a build"; exit 1; fi
    start=$SECONDS
    out="$($seed adopt "$PWD" "$dd" "$(prefix x "${4:-live-code}" "${5:-debug}")" "$(git rev-parse "${3:-HEAD}")" | tail -n 1)"
    echo "live-code seed: $out ($((SECONDS - start)) s)"
    [[ "$out" == *'"hit": "true"'* ]] || exit 1
    # Xcode's build plan names the DerivedData it was made in by absolute path, so a seed restored into another
    # path fails the build ("There is no XCFramework found at '<seed's DD>/SourcePackages/artifacts/...'", 215
    # errors on a fleet Mac, 2026-12-08). Such a seed is a miss: the tree goes and the build runs cold.
    built_in="$(cat "$dd/$path_marker" 2>/dev/null || true)"
    if [[ "$built_in" != "$(cd "$dd" && pwd -P)" ]]; then
      echo "live-code seed: miss: built in ${built_in:-an unrecorded DerivedData}, not $dd"
      rm -rf "$dd"
      exit 1
    fi
    ;;
  build)
    rev="$(git rev-parse "${2:?usage: seed.sh build REVISION [TAG [CONFIG]]}")"; tag="${3:-live-code}"; config="${4:-debug}"
    dd="${CMUX_LIVE_CODE_SEED_DERIVED_DATA:-${TMPDIR:-/tmp}/cmux-live-code-seed/$tag-$config}"
    rm -rf "$dd"
    $seed record "$PWD" "$dd"
    CMUX_LIVE_CODE_SEED=0 CMUX_LIVE_CODE_DERIVED_DATA="$dd" ./scripts/live-code/build.sh "${CMUX_LIVE_CODE_SEED_OUT:-${TMPDIR:-/tmp}/cmux-live-code-seed-out}" "$tag" "$config"
    # The build wrote an index store (Index.noindex), which the prune below drops: first make it the commit's Swift
    # SCIP index in R2 (scripts/code-index/swift-scip.sh; no compile, a minute or two). Never fails the seed.
    if [[ "${CMUX_CODE_INDEX_SWIFT:-1}" != 0 ]]; then
      bash scripts/code-index/swift-scip.sh "$dd" "$rev" || echo "live-code seed: no Swift code index for $rev"
    fi
    # The prune with a larger bound than compile admission's 12 GiB (seed_derived_data.py MAX_RAW_BYTES, a copy of
    # cmux-infra): the live code debug DerivedData is 17.4 GB after the prune against a 25 min cold build
    # (cmux38, 2026-12-08), so at 12 GiB it was never saved. CMUX_LIVE_CODE_SEED_MAX_GIB sets it (default 24).
    saved="$(python3 -I -c 'import pathlib, sys; sys.path.insert(0, sys.argv[1]); import seed_derived_data as s
s.MAX_RAW_BYTES = int(float(sys.argv[3]) * 1024**3); s.write_outputs(s.prune(pathlib.Path(sys.argv[2])))' \
      "$PWD/scripts/ci" "$dd" "${CMUX_LIVE_CODE_SEED_MAX_GIB:-24}" | tail -n 1)"; echo "live-code seed: $saved"
    [[ "$saved" == *'"save": "true"'* ]] || exit 1
    (cd "$dd" && pwd -P) > "$dd/$path_marker"
    key="$($seed scope "$(prefix x "$tag" "$config")")$rev"
    $seed keep "$dd" "$key" "$(prefix x "$tag" "$config")"
    bash scripts/ci/r2-cache.sh save "$dd" "$key" || echo "live-code seed: not saved to R2 (no bucket credentials); kept on this Mac"
    ;;
  *) sed -n 2,17p "$0"; exit 2 ;;
esac
