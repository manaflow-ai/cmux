#!/usr/bin/env bash
# Fleet entry for scripts/measure/newtab-chat-count-nightly.py (see its docstring); packs report.tgz.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
python3 scripts/measure/newtab-chat-count-nightly.py "$@"
rc=$?
tar -czf .build/newtab-chat-count.tgz -C .build newtab-chat-count && mv .build/newtab-chat-count.tgz .build/newtab-chat-count/report.tgz
exit $rc
