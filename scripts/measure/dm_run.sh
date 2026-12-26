set -uo pipefail
T="${RUNNER_TEMP:-/tmp}"; ulimit -n 65536 || true; free -g | sed -n 2p; ls "$T"/arms/*; chmod +x "$T"/arms/*/*
for r in 1 2 3 4 5; do for a in "$T"/arms/one-*; do echo "DM $(basename $a) r$r $(python3 scripts/measure/daemon-memory.py "$a/cmux-tui" 2>&1 | tail -3 | tr '\n' ' ')"; done; done
for r in 1 2; do for a in "$T"/arms/one-*; do echo "DM $(basename $a) long r$r $(python3 scripts/measure/daemon-memory.py "$a/cmux-tui" --days 40 2>&1 | tail -3 | tr '\n' ' ')"; done; done
