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
# jump-to-bottom: the page's jump.to_visible p95 per size, judged against 100 ms and 1.2x the 1k chat's; none is null.
drove_j = {"ok": True, "result": {"ends": 20, "scroll_events_in_window": 600}}
def jpage(p95, timed_out=0):
    samples = [{"frames": 3, "to_visible": p95}] * 19 + ([{"frames": 300, "timed_out": True}] * timed_out)
    return {"ok": True, "result": {"jump": {"jumps": 19 + timed_out, "shown": 19, "timed_out": timed_out, "samples": samples,
                                            "to_visible": {"p50_ms": p95 - 10, "p95_ms": p95, "p99_ms": p95, "max_ms": p95}}}}
j1k = f.jump_reading("t1", ok_j := {"ok": True, "result": {"running": True}}, drove_j, jpage(40.0))
assert j1k["p95_ms"] == 40.0 and j1k["p50_ms"] == 30.0 and len(j1k["samples"]) == 19 and "unreadable" not in j1k, j1k
j1m = f.jump_reading("t2", ok_j, drove_j, jpage(60.0))
jnone = f.jump_reading("t3", ok_j, {"ok": True, "result": {"ends": 0}}, jpage(5.0))
assert jnone["p95_ms"] is None and jnone["unreadable"] == "no End reached the chat page", jnone
jblind = f.jump_reading("t4", ok_j, drove_j, {"ok": True, "result": {"jump": {"jumps": 20, "shown": 0, "to_visible": None}}})
assert jblind["p95_ms"] is None and "no jump show" in jblind["unreadable"], jblind
jr = {"rows": [{"size": 1000, "jump_to_bottom": j1k}, {"size": 1000000, "jump_to_bottom": j1m}]}
rep = f.jump_report(jr)
assert rep["1000"]["ratio_to_1k"] == 1.0 and rep["1000000"]["ratio_to_1k"] == 1.5 and rep["1000"]["samples"], rep
b = f.bounds(dict(jr, jump_to_bottom=rep))
a, m = b["jump_to_bottom_p95<100ms @1000 rows"], b["jump_to_bottom_p95<100ms @1000000 rows"]
assert a["reading"] == 40.0 and a["met"] is True, a
assert m["reading"] == 60.0 and m["ratio_met"] is False and m["met"] is False, m
late = f.jump_report({"rows": [{"size": 1000, "jump_to_bottom": f.jump_reading("t5", ok_j, drove_j, jpage(40.0, 1))}]})
assert f.bounds({"rows": [], "jump_to_bottom": late})["jump_to_bottom_p95<100ms @1000 rows"]["met"] is False
assert f.jump_report({"rows": [{"size": 1000}]}) is None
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
# key-to-glyph: the page's typing.to_paint p99 per size, judged against 50 ms and 1.2x the 1k chat's; no key is null.
ok = {"ok": True, "result": {"running": True}}
drove = {"ok": True, "result": {"delivered": 60, "letters": 60, "app_frame_p99_ms": 12.0}}
def page(p99): return {"ok": True, "result": {"typing": {"keys": 60, "to_paint": {"p50_ms": 9, "p95_ms": 14, "p99_ms": p99, "max_ms": p99 + 1}}}}
k1k = f.key_reading("t1", ok, drove, page(20.0))
assert k1k["p99_ms"] == 20.0 and "unreadable" not in k1k, k1k
k1m = f.key_reading("t2", ok, drove, page(30.0))
none = f.key_reading("t3", ok, {"ok": True, "result": {"delivered": 0}}, page(5.0))
assert none["p99_ms"] is None and none["unreadable"] == "no typed key reached the chat page", none
err = f.key_reading("t4", {"ok": True, "result": {"error": "no key window"}}, {"ok": True, "result": {}}, {})
assert err["p99_ms"] is None and err["unreadable"] == "key drive error: no key window", err
blind = f.key_reading("t5", ok, drove, {"ok": True, "result": {"typing": {"keys": 0, "to_paint": {"p99_ms": 0}}}})
assert blind["p99_ms"] is None and "timed no typed key" in blind["unreadable"], blind
kr = [{"size": 1000, "p99_ms": 8.0, "missed": 0, "refresh_ms": 8.33, "key_to_glyph": k1k},
      {"size": 1000000, "p99_ms": 8.0, "missed": 0, "refresh_ms": 8.33, "key_to_glyph": k1m}]
b = f.bounds({"rows": kr, "drive_scroll": True, "facts": {"any_120hz": True}})
a, m = b["key_to_glyph_p99<50ms @1000 rows"], b["key_to_glyph_p99<50ms @1000000 rows"]
assert a["reading"] == 20.0 and a["ratio_to_1k"] == 1.0 and a["met"] is True, a
assert m["reading"] == 30.0 and m["ratio_to_1k"] == 1.5 and m["ratio_met"] is False and m["met"] is False, m
kr[1]["key_to_glyph"] = none
m = f.bounds({"rows": kr, "drive_scroll": True})["key_to_glyph_p99<50ms @1000000 rows"]
assert m["reading"] is None and m["met"] is False and m["unreadable"], m
assert "unreadable" in f.bounds({"rows": rows, "drive_scroll": True})["key_to_glyph_p99<50ms"]
assert f.find_tab({"result": {"session": "s", "tab": "tab-9"}}) == "tab-9" and f.find_tab({"x": [1]}) is None
PY
grep -q 'sys.exit(5)' "$root/scripts/measure/chats-felt-nightly.sh" || { echo "chats-felt-nightly.sh lost its no-frames exit 5" >&2; exit 1; }
echo "ok: chats-felt-nightly --fleet refuses off the fleet; a 60 Hz panel never passes a frame bound; a drive that never scrolled is unreadable; zero frames exits 5; key-to-glyph and jump-to-bottom are judged per size and none is null"
