#!/usr/bin/env bash
# Sourced (nothing runs at the top level).
#   measure_ensure_npm DIR TAG
# puts npm on PATH for a measure script whose worker has none: when npm is already on PATH it does nothing;
# otherwise it fetches a pinned Node into DIR, checks it against nodejs.org's SHASUMS256 and prepends DIR/bin to
# PATH, printing "TAG-NODE pinned VERSION ARCH". Fleet Macs differ: cmux20-bench had no npm, and on 2026-11-30 the
# acpmux harness parity gate (run 46337548148) went red on ultra2 with "ACPMUX-OVERHEAD-MISSING-TOOL npm" while
# mcp-fanout.sh, which fetched its own Node, ran there. So every measure script that installs harness CLIs uses this
# one helper instead of refusing the worker. Needs curl, shasum and tar (the caller checks them). Exits 2 for an
# unknown platform ("TAG-MISSING-TOOL npm ...") and 3 for a checksum mismatch, as the bench scripts do.
# Checked by scripts/measure/tests/pinned-node.test.sh.
MEASURE_NODE_VERSION=v24.22.3
measure_ensure_npm() {
  local dir="$1" tag="$2" arch sum
  command -v npm >/dev/null 2>&1 && return 0
  case "$(uname -s) $(uname -m)" in
    "Darwin arm64") arch=darwin-arm64 sum=ff6e17d4874b76d272212b908cc020d6e815fba5a6c7eaaa06add725840307fd ;;
    "Darwin x86_64") arch=darwin-x64 sum=977614af0504c81045e7fd85596dbca0e5f951b96681516dadafedcca8c447f7 ;;
    *) echo "$tag-MISSING-TOOL npm (no pinned Node for $(uname -s) $(uname -m))" >&2; exit 2 ;;
  esac
  mkdir -p "$dir"
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$dir/node.tar.gz" \
    "${MEASURE_NODE_BASE_URL:-https://nodejs.org/dist}/$MEASURE_NODE_VERSION/node-$MEASURE_NODE_VERSION-$arch.tar.gz"
  echo "$sum  $dir/node.tar.gz" | shasum -a 256 -c - >/dev/null 2>&1 \
    || { echo "$tag node $MEASURE_NODE_VERSION $arch checksum mismatch" >&2; exit 3; }
  tar -xzf "$dir/node.tar.gz" -C "$dir" --strip-components 1
  export PATH="$dir/bin:$PATH"
  echo "$tag-NODE pinned $MEASURE_NODE_VERSION $arch"
}
