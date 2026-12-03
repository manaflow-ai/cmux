#!/usr/bin/env bash
# present-probe.sh stops at the first path when ScreenCaptureKit is declined, instead of printing n=0 rows for every
# path and display until the step timeout (cmux-ci 3a08193d on a fleet Mac, 2026-11-30: 12 rows, all n=0, exit 143).
# Stand-ins for xcrun and clang build a probe that always reports the TCC refusal and a display tool.
set -euo pipefail
script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/present-probe.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/bin"
cat >"$root/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
out=""; while [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && out="$2"; shift; done
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "{\"commit_to_display_ms\":{},\"n\":0,\"path\":\"$1\",\"sck_error\":\"The user declined TCCs for application, window, display capture\"}"' \
  'echo ran >>"'"$(dirname "$out")"'/../../probe-runs"' >"$out"
chmod +x "$out"
EOF
cat >"$root/bin/clang" <<'EOF'
#!/usr/bin/env bash
out=""; while [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && out="$2"; shift; done
printf '%s\n' '#!/usr/bin/env bash' 'echo "main 11 16.67"' >"$out"
chmod +x "$out"
EOF
chmod +x "$root/bin/xcrun" "$root/bin/clang"
mkdir -p "$root/tmp/x"
set +e
out=$(PATH="$root/bin:$PATH" TMPDIR="$root/tmp/x" bash "$script" samples=3 2>&1)
code=$?
set -e
[[ $code -eq 4 ]] || { echo "want exit 4, got $code"; echo "$out"; exit 1; }
rows=$(grep -c '^PRESENT_PROBE ' < <(printf '%s\n' "$out") || true)
[[ $rows -eq 1 ]] || { echo "want 1 PRESENT_PROBE row, got $rows"; echo "$out"; exit 1; }
grep -q 'no Screen Recording grant' < <(printf '%s\n' "$out") || { echo "no grant message"; echo "$out"; exit 1; }
grep -q 'present-time-probe.sh' < <(printf '%s\n' "$out") || { echo "no pointer to present-time-probe.sh"; echo "$out"; exit 1; }
echo PASS
