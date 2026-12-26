#!/usr/bin/env bash
# Install or update the dedicated cmux-next nightly builder on one Mac mini.
# Design: plans/cmux-next/nightly-builder-DESIGN.md.
#
#   scripts/ci/nightly-builder-install.sh HOST
#
# Run from a checkout on a machine with `gh` (repo admin) and SSH to the host.
# Idempotent: re-running updates the scripts and LaunchAgents and keeps an
# already-registered runner. It never touches other runners or caches.
set -euo pipefail

host="${1:?usage: nightly-builder-install.sh HOST}"
repo="manaflow-ai/cmux"
name="${host}-nightly-next"
# The Xcode label follows the pin (scripts/ci/xcode-pins.txt, newest macOS row), never a literal version.
xcode="$(awk '$1 ~ /^[0-9]+$/ { v = $2 } END { print v }' "$(cd "$(dirname "$0")" && pwd)/xcode-pins.txt")"
pool="glaeda-trusted-light-xcode-${xcode:?no pin in xcode-pins.txt}"
# Plain names first; the glaeda-* ones go once no workflow or variable asks for them (Leo, 2026-12-16: "GET RID OF THEM").
labels="mac-trusted-light,cmux-runner-${name},mac-trusted-nightly,${pool},glaeda-runner-${name},glaeda-trusted-next-nightly"
here="$(cd "$(dirname "$0")" && pwd)"

version="$(gh api repos/actions/runner/releases/latest --jq .tag_name)"
version="${version#v}"
token="$(gh api -X POST "repos/${repo}/actions/runners/registration-token" --jq .token)"

ssh "$host" 'mkdir -p ~/nightly-builder ~/Library/LaunchAgents ~/Library/Logs'
scp -q "$here/nightly_builder.py" "$host:nightly-builder/nightly_builder.py"

# The token is passed on stdin so it never shows in a process list or log.
{ printf '%s\n' "$token"; sed -n '/^# ---- remote ----$/,$p' "$0"; } | ssh "$host" \
  NAME="$name" LABELS="$labels" VERSION="$version" REPO="$repo" \
  "bash -c 'read -r TOKEN; export TOKEN; exec bash -s'"
echo "Point the NEXT build at it:"
echo "  gh variable set CI_NIGHTLY_NEXT_TRUSTED_POOL -R $repo --body ${pool}"
echo "  gh variable set CI_NIGHTLY_NEXT_TRUSTED_RUNNER -R $repo --body glaeda-runner-${name}"
exit 0

# ---- remote ----
set -euo pipefail
dir="$HOME/actions-runner-nightly-next"
mkdir -p "$dir"
cd "$dir"
if [ ! -x bin/Runner.Listener ]; then
  curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 -o runner.tgz "https://github.com/actions/runner/releases/download/v${VERSION}/actions-runner-osx-arm64-${VERSION}.tar.gz"
  tar xzf runner.tgz && rm runner.tgz
fi
cat > job-started.sh <<EOF
#!/bin/bash
# Fails closed: only nightly.yml build-nightly-app on a nightly-next push runs here.
exec /usr/bin/python3 "$HOME/nightly-builder/nightly_builder.py" admit
EOF
chmod +x job-started.sh
cat > .env <<EOF
LANG=C.UTF-8
PATH=/opt/homebrew/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
ACTIONS_RUNNER_HOOK_JOB_STARTED=$dir/job-started.sh
EOF
if [ ! -f .runner ]; then
  ACTIONS_RUNNER_INPUT_TOKEN="$TOKEN" ./config.sh --unattended --url "https://github.com/${REPO}" \
    --name "$NAME" --labels "$LABELS" --no-default-labels --work _work --replace
fi

uid="$(id -u)"
domain="gui/$uid"
launchctl print "$domain" >/dev/null 2>&1 || domain="user/$uid"
write_agent() { # label, program args...
  local label="$1"; shift
  local plist="$HOME/Library/LaunchAgents/$label.plist"
  local args=""
  for a in "$@"; do args="$args<string>$a</string>"; done
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>$args</array>
<key>WorkingDirectory</key><string>$dir</string>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>10</integer>
<key>ProcessType</key><string>Interactive</string>
<key>StandardOutPath</key><string>$HOME/Library/Logs/$label.log</string>
<key>StandardErrorPath</key><string>$HOME/Library/Logs/$label.err</string>
</dict></plist>
EOF
  launchctl bootout "$domain/$label" 2>/dev/null || true
  launchctl bootstrap "$domain" "$plist"
}
write_agent ai.manaflow.nightly-builder.runner "$dir/run.sh"
write_agent ai.manaflow.nightly-builder.watch /usr/bin/python3 "$HOME/nightly-builder/nightly_builder.py" watch --loop
echo "installed $NAME in $domain"
