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
assert "1000" in f.no_frames({"rows": [{"size": 1000, "runs": [dict(run(90), unreadable="drive error: no key or main window")]}]})
assert "run failed" in f.no_frames({"error": "RuntimeError: acpmux exited 1", "rows": []})
# a drive that never scrolled is unreadable, never a frame reading (the 11-30 run: "no key or main window", 0 events)
no_key = {"ok": True, "result": {"error": "no key or main window", "events": 0, "events_in_window": 0}}
assert f.drive_unreadable(-3000, no_key, no_key) == "drive error: no key or main window"
assert f.drive_unreadable(3000, {"ok": True, "result": {}}, {"ok": True, "result": {"events_in_window": 0}}) \
    == "no scroll event landed in the measured window"
assert f.drive_unreadable(3000, {"ok": True, "result": {}}, {"ok": True, "result": {"events_in_window": 120}}) is None
assert f.drive_unreadable(0, None, None) is None
calls = []
def fake_rpc(sock, method, params=None, timeout=60.0):
    calls.append(params)
    return no_key if len(calls) < 3 else {"ok": True, "result": {"running": True}}
f.make_key = lambda process, app: [{"cmd": "stub", "exit": 0}]
d, keyed = f.drive_start(None, "/tmp/x.app", "sock", 3000, 5, rpc=fake_rpc)
assert len(calls) == 3 and len(keyed) == 3 and d["result"] == {"running": True}, (calls, d)
calls.clear(); fake = lambda *a, **k: (calls.append(1), no_key)[1]
d, keyed = f.drive_start(None, "/tmp/x.app", "sock", 3000, 5, rpc=fake)
assert len(calls) == 3 and d is no_key
dead = [{"size": 1000, "p99_ms": None, "missed": None, "over_8_33_ms": None, "refresh_ms": 16.67,
         "unreadable": "drive error: no key or main window"}]
b = f.bounds({"rows": dead, "drive_scroll": True, "facts": {"any_120hz": True}})
k1 = "scroll_frame_p99<=8.33ms, 0 dropped @1000 rows"
assert b[k1]["reading"] is None and b[k1]["met"] is False and b[k1]["unreadable"].startswith("drive error"), b[k1]
PY
grep -q 'sys.exit(5)' "$root/scripts/measure/chats-felt-nightly.sh" || { echo "chats-felt-nightly.sh lost its no-frames exit 5" >&2; exit 1; }
echo "ok: chats-felt-nightly --fleet refuses off the fleet; a 60 Hz panel never passes a frame bound; a drive that never scrolled is unreadable; zero frames exits 5"
