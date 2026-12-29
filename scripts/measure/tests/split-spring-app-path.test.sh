#!/usr/bin/env bash
# split-spring.sh accepts the tagged app path from reload.sh's direct output and from the followed log, whose
# lines carry the `reload-log: ` prefix. Keep both forms working: without the path, a successful build cannot be measured.
set -euo pipefail

root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/split-spring-app-path.XXXXXX")"
trap 'rm -rf "$work"' EXIT
sed -n '/^# >>> follow-log/,/^# <<< follow-log/p' "$root/scripts/measure/split-spring.sh" > "$work/helpers.sh"
# shellcheck disable=SC1091
source "$work/helpers.sh"

cat > "$work/direct.log" <<'EOF'
==> reload succeeded in 42s
App path:
  /tmp/cmux DEV direct.app
EOF
[[ "$(reload_app_path "$work/direct.log")" == "/tmp/cmux DEV direct.app" ]] || {
  echo "FAIL: direct App path was not extracted" >&2
  exit 1
}

cat > "$work/followed.log" <<'EOF'
reload-log: App path:
reload-log:   /tmp/cmux DEV followed.app
EOF
[[ "$(reload_app_path "$work/followed.log")" == "/tmp/cmux DEV followed.app" ]] || {
  echo "FAIL: prefixed App path was not extracted" >&2
  exit 1
}

mkdir -p "$work/src.app/Contents"
printf "ok\n" > "$work/src.app/Contents/marker"
clone_app "$work/src.app" "$work/dst.app"
[[ "$(cat "$work/dst.app/Contents/marker")" == "ok" ]] || {
  echo "FAIL: clone_app did not copy bundle contents" >&2
  exit 1
}

echo "PASS split-spring app-path parser and clone_app"
