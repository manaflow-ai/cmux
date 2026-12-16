#!/usr/bin/env bash
# resolve-nightly-cmux-tui-client "Choose the build commit": check an RC pin, then choose the build commit.
set -e
if [[ -n "$RC_PIN" && "${SOURCE_COMMIT:-$TIP_SHA}" != "$RC_PIN" ]]; then
  echo "Resolved build differs from the pinned RC" >&2
  exit 1
fi
if [[ -n "$RC_PIN" ]]; then
  python3 - <<'PYTHON'
import json, os
choice = os.environ["RC_SELECTION"]
expected = ["arm64", "universal", "x86_64"] if choice == "all" else [choice]
if sorted(json.loads(os.environ["RC_MATRIX"])) != expected:
    raise SystemExit("The decision helper did not select the requested RC variants")
PYTHON
fi
bash scripts/ci/nightly-steps/resolve-choose-build-commit.sh
