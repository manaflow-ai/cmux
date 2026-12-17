#!/usr/bin/env bash
# create-dmg installed on a pool Mac, run on the signer (RFD 0217: the signer only signs).
#
#   create-dmg-kit.sh pack         after "Set up Node" and "Install create-dmg" on a pool Mac: tars this Node and the
#                                  installed create-dmg (its native deps already compiled by node-gyp) into KIT.
#   create-dmg-kit.sh run CMD...   on the signer: extracts KIT and runs CMD with CMUX_CREATE_DMG_TOOL naming its
#                                  create-dmg (scripts/ci/notarize-nightly-dmg.sh reads it).
#
# KIT is CREATE_DMG_KIT, else $RUNNER_TEMP/live-code-variant/create-dmg-kit.tar.gz: sign-live-code-variant downloads
# prepare-live-code-variant's upload of that directory. Same Node (decide's node_version_22) and the same create-dmg
# (CREATE_DMG_VERSION) the signer used to install for itself, so the DMG is made by the same code; only the npm
# install and its compile leave the signer. Why: docs/ci/nightly-workflow-notes/2026-12-14-create-dmg-off-the-signer.md
set -euo pipefail
# A failed step names its line and command, never a bare exit 1 (nightly run 49614684103, 2026-12-15).
trap 'echo "::error::create-dmg-kit.sh line $LINENO: \`$BASH_COMMAND\` exited $?" >&2' ERR
kit_tar="${CREATE_DMG_KIT:-${RUNNER_TEMP:?}/live-code-variant/create-dmg-kit.tar.gz}"
kit="${RUNNER_TEMP:?}/create-dmg-kit"
case "${1:-}" in
  pack)
    prefix="${npm_config_prefix:-$RUNNER_TEMP/npm-global}"
    [[ -f "$prefix/lib/node_modules/create-dmg/cli.js" ]] || { echo "no create-dmg under $prefix" >&2; exit 1; }
    # RUNNER_TEMP is reused by persistent self-hosted runners. Stage each kit in
    # a fresh directory so a prior pack cannot add stale or nested node modules.
    kit="$(mktemp -d "$RUNNER_TEMP/create-dmg-kit.XXXXXX")"
    trap 'rm -rf -- "$kit"' EXIT
    mkdir -p "$kit/bin"
    cp -L "$(command -v node)" "$kit/bin/node"
    cp -R "$prefix/lib" "$kit/lib"
    cat > "$kit/bin/create-dmg" <<'EOF'
#!/usr/bin/env bash
d="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec "$d/bin/node" "$d/lib/node_modules/create-dmg/cli.js" "$@"
EOF
    chmod +x "$kit/bin/create-dmg"
    "$kit/bin/create-dmg" --version >/dev/null
    mkdir -p "$(dirname "$kit_tar")"
    tar -C "$kit" -czf "$kit_tar" .
    ;;
  run)
    shift
    [[ $# -gt 0 ]] || { echo "usage: create-dmg-kit.sh run CMD..." >&2; exit 2; }
    # A signer can reuse RUNNER_TEMP too. Extract into an empty directory so
    # the tool and its dependencies always come from this kit archive.
    rm -rf -- "$kit"
    mkdir -p "$kit"
    tar -C "$kit" -xzf "$kit_tar"
    [[ -x "$kit/bin/create-dmg" ]] || { echo "$kit_tar holds no bin/create-dmg" >&2; exit 1; }
    CMUX_CREATE_DMG_TOOL="$kit/bin/create-dmg" exec "$@"
    ;;
  *)
    echo "usage: create-dmg-kit.sh pack | run CMD..." >&2
    exit 2
    ;;
esac
