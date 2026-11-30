#!/usr/bin/env bash
# chats-felt-nightly.sh --fleet refuses off a fleet Mac (exit 4) before it starts any load or launches anything, and
# the fleet driver's bounds never pass a frame bound on a 60 Hz panel.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
set +e
err="$(cd "$root" && env -u CMUX_CI_STEP_KEY bash scripts/measure/chats-felt-nightly.sh --fleet --seconds=2 2>&1 >/dev/null)"
status=$?
set -e
[[ "$status" == 4 ]] || { echo "--fleet off the fleet: exit $status, want 4 ($err)" >&2; exit 1; }
[[ "$err" == *"not a cmux-ci step"* ]] || { echo "--fleet off the fleet said: $err" >&2; exit 1; }

set +e
err="$(cd "$root" && bash scripts/measure/chats-felt-nightly.sh --bogus 2>&1 >/dev/null)"
status=$?
set -e
[[ "$status" == 2 ]] || { echo "--bogus: exit $status, want 2" >&2; exit 1; }

python3 -I - "$root/scripts/measure/chats-felt-fleet.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("f", sys.argv[1]); f = importlib.util.module_from_spec(spec); spec.loader.exec_module(f)
rows = [{"size": 1000, "p99_ms": 16.9, "missed": 0, "over_8_33_ms": 3, "refresh_ms": 16.67},
        {"size": 100000, "p99_ms": 18.0, "missed": 1, "over_8_33_ms": 9, "refresh_ms": 16.67}]
b = f.bounds({"rows": rows, "drive_scroll": True, "facts": {"any_120hz": False}})
k = "scroll_frame_p99<=8.33ms, 0 dropped @100000 rows"
assert b[k]["met"] is False and b[k]["why"] == "unmet: 60 Hz panel", b[k]
assert b[k]["ratio_to_1k"] == round(18.0 / 16.9, 3) and b[k]["ratio_met"] is True, b[k]
fast = [dict(r, p99_ms=8.1, missed=0, refresh_ms=8.33) for r in rows]
b = f.bounds({"rows": fast, "drive_scroll": True, "facts": {"any_120hz": True}})
assert b[k]["met"] is True and "why" not in b[k], b[k]
assert "unreadable" in b["jump_to_bottom<100ms"]
# Zero frames is no reading (exit 5), never a pass.
run = lambda n: {"intervals": n}
assert f.no_frames({"rows": [{"size": 1000, "runs": [run(120)]}, {"size": 100000, "runs": [run(90)]}]}) is None
assert "100000" in f.no_frames({"rows": [{"size": 1000, "runs": [run(120)]}, {"size": 100000, "runs": [run(0)]}]})
assert "never ran" in f.no_frames({"rows": []})
assert "run failed" in f.no_frames({"error": "RuntimeError: acpmux exited 1", "rows": []})
PY
grep -q 'sys.exit(5)' "$root/scripts/measure/chats-felt-nightly.sh" || { echo "chats-felt-nightly.sh lost its no-frames exit 5" >&2; exit 1; }
echo "ok: chats-felt-nightly --fleet refuses off the fleet; a 60 Hz panel never passes a frame bound; zero frames exits 5"
