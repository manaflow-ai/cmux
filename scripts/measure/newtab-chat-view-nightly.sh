#!/usr/bin/env bash
# Fleet entry for scripts/measure/newtab-chat-view-nightly.py (see its docstring); packs report.tgz.
# Run it from an open PR's checkout (cmux-ci run --script scripts/measure/newtab-chat-view-nightly.sh --ref HEAD_SHA
# --class light --display --artifact .build/newtab-chat-view-nightly/report.tgz): the broker runs a step only at an
# open PR's head or a commit of main, so a commit of feat-cmux-next alone is refused.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
python3 scripts/measure/newtab-chat-view-nightly.py "$@"
rc=$?
tar -czf .build/newtab-chat-view-nightly.tgz -C .build newtab-chat-view-nightly && mv .build/newtab-chat-view-nightly.tgz .build/newtab-chat-view-nightly/report.tgz
exit $rc
