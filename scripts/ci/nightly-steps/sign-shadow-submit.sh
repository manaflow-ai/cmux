#!/usr/bin/env bash
# Upload the unsigned app to the fleet artifact store and submit the signer shadow step (RFD 0265).
# Called by .github/actions/nightly-sign-shadow either inline (mode: sync) or via background_build.py (mode: start).
set -euo pipefail
summary_target="${SHADOW_SUMMARY_FILE:-${GITHUB_STEP_SUMMARY:-}}"
write_summary() {
  if [[ -n "$summary_target" ]]; then
    printf "%s\n" "$1" >> "$summary_target"
  fi
}
# continue-on-error shows a failed shadow as green; say it in the annotations and the summary.
trap 'echo "::warning title=signer shadow::failed at line $LINENO (exit $?); nothing reached the sign workers"; write_summary "### Signer shadow failed at line $LINENO"' ERR

app=prepared-app-handoff/cmux-prepared-app.tar.gz
[[ -f "$app" ]] || { echo "::warning title=signer shadow::no $app: nothing to sign"; exit 0; }
# The step's workspace and the upload's lane are one name, so only this run's step reads the bytes.
lane="https://github.com/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
if ! [[ -x "$client" ]]; then
  echo "::warning title=signer shadow::fleet client missing ($client); skipping"
  exit 0
fi
# Use the same digest as the prepared-app annotation. The fleet client independently checks it
# against the archive before upload, so an intervening change fails closed. Older call sites without
# the handoff still hash the file here.
digest="${CMUX_NIGHTLY_PREPARED_APP_SHA256:-}"
if [[ -z "$digest" ]]; then
  digest="$(python3 -I -c '
import hashlib, sys
digest = hashlib.sha256()
for block in iter(lambda: sys.stdin.buffer.read(1024 * 1024), b""):
    digest.update(block)
print(digest.hexdigest())
' < "$app")"
fi
[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || { echo "invalid prepared app digest" >&2; exit 1; }
started=$(date +%s)
"$client" artifact-put --sha256 "$digest" --lane "$lane" "$app"
echo "signer shadow: uploaded sha256:$digest in $(( $(date +%s) - started )) s"
"$client" run --class light --os macos --repo "$GITHUB_REPOSITORY" --ref "$REF" \
  --script scripts/ci/nightly-sign-shadow.sh --input "prepared-app=sha256:$digest" --workspace "$lane" \
  --key "nightly-sign-shadow-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-${digest:0:12}" --submit-only | tee "$RUNNER_TEMP/signer-shadow.json"
write_summary "### Signer shadow submitted: $(cat "$RUNNER_TEMP/signer-shadow.json")"
