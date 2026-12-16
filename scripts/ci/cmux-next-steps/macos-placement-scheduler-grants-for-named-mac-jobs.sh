#!/usr/bin/env bash
# cmux-next.yml macos-placement: "Scheduler grants for named Mac jobs".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
# Why: note-472
# A dispatch run has no BASE_REF: the URL became .../cmux//scripts/ci/mac_grants.py, GitHub answered a 307 "Temporary
# Redirect", curl (no -L) saved that body as mac_grants.py, python died on it with a SyntaxError and the placement job
# went red with no route, so the GUI job fell through to mac-std on a Mac with no console (run 49857419664). Follow
# redirects, name the ref (BASE_REF, else this run's sha), and fail closed with a named error on a body that is not
# the file.
set +e
tip="$RUNNER_TEMP/grant-tip/scripts/ci"; mkdir -p "$tip"; src=scripts/ci
ref="${BASE_REF:-${GITHUB_SHA:-}}"
for f in mac_grants.py mac-grants.json; do
  curl -fsSL --max-time 10 -o "$tip/$f" "https://raw.githubusercontent.com/$GITHUB_REPOSITORY/$ref/scripts/ci/$f" || rm -f "$tip/$f"
done
if [ -f "$tip/mac_grants.py" ] && ! python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$tip/mac_grants.py" 2> /dev/null; then
  echo "::error title=placement-grants-fetch::mac_grants.py fetched from ref '$ref' is not Python (a redirect or error page); placement stops here, it does not fall through to mac-std"
  exit 1
fi
if [ -f "$tip/mac-grants.json" ] && ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$tip/mac-grants.json" 2> /dev/null; then
  echo "::error title=placement-grants-fetch::mac-grants.json fetched from ref '$ref' is not JSON; placement stops here, it does not fall through to mac-std"
  exit 1
fi
[ -f "$tip/mac_grants.py" ] && [ -f "$tip/mac-grants.json" ] && src="$tip"
if [ -f "$src/mac_grants.py" ] && [ -f "$src/mac-grants.json" ]; then python3 "$src/mac_grants.py" || { echo "::error title=placement-grants::mac_grants.py failed; placement stops here"; exit 1; }; fi
