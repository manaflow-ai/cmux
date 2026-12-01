#!/usr/bin/env python3
"""How many warm phones (and Mac tip copies) one host holds, measured by memory pressure, not RSS.

Runs on the slot host, started by `host.sh measure-start` (client: `ios-live measure HOST`). In its own simulator
set (ROOT/measure/sims, never a slot's), it boots one phone at a time, launches an app in each (the slot app from
slot 1's last build when there is one, else Safari), then starts Mac tip copies, each step followed by a sample
window. It stops at the first step that leaves the kernel's pressure level above normal, grows swap, or puts the
compressor over the cap; the last clean step is the answer. Progress and the result go to OUT (JSON, rewritten after
every step), so a client polls it with `host.sh measure-status ID`.

Usage: measure-slots.py ROOT OUT MAX_PHONES MAC_COPIES SAMPLE_S [--keep]
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time

GiB = 1 << 30


def sh(*argv: str, check: bool = False, timeout: int = 600) -> str:
    p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    if check and p.returncode:
        raise RuntimeError(f"{' '.join(argv)}: {p.stderr.strip()[-300:]}")
    return p.stdout


def sysctl(name: str) -> str:
    return sh("sysctl", "-n", name).strip()


def sample() -> dict:
    page = int(sysctl("hw.pagesize") or 16384)
    vm = sh("vm_stat")
    def pages(label: str) -> int:
        m = re.search(rf"^{re.escape(label)}:\s+(\d+)", vm, re.M)
        return int(m.group(1)) if m else 0
    swap = sysctl("vm.swapusage")  # total = 0.00M  used = 0.00M  free = 0.00M  (encrypted)
    used = re.search(r"used = ([\d.]+)M", swap)
    free_pct = re.search(r"(\d+)%", sh("memory_pressure", "-Q", timeout=30))
    return {
        "t": round(time.time(), 1),
        "level": int(sysctl("kern.memorystatus_vm_pressure_level") or 0),  # 1 normal, 2 warn, 4 critical
        "free_pct": int(free_pct.group(1)) if free_pct else None,
        "compressor_gib": round(pages("Pages occupied by compressor") * page / GiB, 2),
        "swap_used_mib": float(used.group(1)) if used else 0.0,
        "swapouts": pages("Swapouts"),
        "wired_gib": round(pages("Pages wired down") * page / GiB, 2),
        "free_gib": round(pages("Pages free") * page / GiB, 2),
    }


def window(seconds: int) -> dict:
    s = [sample()]
    end = time.time() + seconds
    while time.time() < end:
        time.sleep(5)
        s.append(sample())
    return {
        "max_level": max(x["level"] for x in s),
        "min_free_pct": min((x["free_pct"] for x in s if x["free_pct"] is not None), default=None),
        "max_compressor_gib": max(x["compressor_gib"] for x in s),
        "swap_used_mib": s[-1]["swap_used_mib"],
        "swapouts": s[-1]["swapouts"] - s[0]["swapouts"],
        "last": s[-1],
    }


def main() -> int:
    root, out, max_phones, mac_copies, sample_s = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
    keep = "--keep" in sys.argv[6:]
    ram_gib = int(sysctl("hw.memsize")) / GiB
    cap_gib = ram_gib * 0.25
    sims = os.path.join(root, "measure", "sims")
    os.makedirs(sims, exist_ok=True)
    res: dict = {"host": os.uname().nodename.split(".")[0], "ram_gib": round(ram_gib, 1), "compressor_cap_gib": round(cap_gib, 1),
                 "started": int(time.time()), "steps": [], "state": "running"}

    def save() -> None:
        with open(out + ".tmp", "w") as f:
            json.dump(res, f, indent=1)
        os.replace(out + ".tmp", out)

    def simctl(*a: str, **kw) -> str:
        return sh("xcrun", "simctl", "--set", sims, *a, **kw)

    rt = json.loads(sh("xcrun", "simctl", "list", "-j", "runtimes"))["runtimes"]
    runtime = [x["identifier"] for x in rt if x["platform"] == "iOS" and x["isAvailable"]][-1]
    types = json.loads(sh("xcrun", "simctl", "list", "-j", "devicetypes"))["devicetypes"]
    dtype = [x["identifier"] for x in types if x["name"].startswith("iPhone") and "Pro" in x["name"] and "Max" not in x["name"]][-1]
    try:
        slot1 = json.load(open(os.path.join(root, "slots", "1", "state.json")))
    except Exception:
        slot1 = {}
    app, bundle = slot1.get("app", ""), slot1.get("bundle_id", "")
    if not (app and os.path.isdir(app) and bundle):
        app, bundle = "", "com.apple.mobilesafari"
    res["app"] = bundle
    res["baseline"] = window(sample_s)
    save()
    base = res["baseline"]
    udids: list[str] = []
    macs: list[subprocess.Popen] = []

    def step(kind: str, n: int) -> bool:
        w = window(sample_s)
        grew = w["swap_used_mib"] > base["swap_used_mib"] + 64 or w["swapouts"] > 0
        ok = w["max_level"] <= 1 and not grew and w["max_compressor_gib"] <= cap_gib
        res["steps"].append({"kind": kind, "n": n, "phones": len(udids), "macs": len(macs), "ok": ok, **w})
        if ok:
            res["fit"] = {"phones": len(udids), "macs": len(macs)}
        save()
        return ok

    try:
        for i in range(1, max_phones + 1):
            u = simctl("create", f"measure-{i}", dtype, runtime, check=True).strip()
            udids.append(u)
            simctl("boot", u, check=True)
            simctl("bootstatus", u, "-b", check=True, timeout=900)
            if app:
                simctl("install", u, app, check=True)
            simctl("launch", u, bundle, check=True)
            if not step("phone", i):
                break
        else:
            pass
        mac_app = os.environ.get("IOS_LIVE_MEASURE_MAC_APP") or next(
            (os.path.join("/Applications", a) for a in sorted(os.listdir("/Applications"), reverse=True)
             if a.startswith("cmux") and a.endswith(".app")), "")
        res["mac_app"] = mac_app
        if res["steps"] and res["steps"][-1]["ok"] and mac_app:
            exe_dir = os.path.join(mac_app, "Contents", "MacOS")
            exe = os.path.join(exe_dir, sorted(os.listdir(exe_dir))[0])
            for j in range(1, mac_copies + 1):
                home = os.path.join(root, "measure", f"mac-{j}")
                os.makedirs(home, exist_ok=True)
                # Its own HOME, so a copy never reads or writes the host's real cmux state.
                macs.append(subprocess.Popen([exe], env=dict(os.environ, HOME=home, CMUX_SIDE_INSTANCE=f"measure-{j}"),
                                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                time.sleep(20)
                if not step("mac", j):
                    break
        n_phones = res.get("fit", {}).get("phones", 0)
        if n_phones:
            used = res["steps"][n_phones - 1]["last"]
            # Per phone: what the phones took from free + compressor, against the baseline.
            took = (base["last"]["free_gib"] - used["free_gib"]) + (used["compressor_gib"] - base["last"]["compressor_gib"])
            res["per_phone_gib"] = round(took / n_phones, 2)
        res["state"] = "done"
    except Exception as e:  # noqa: BLE001 - the error is the result
        res["state"] = "failed"
        res["error"] = str(e)[-500:]
    finally:
        for m in macs:
            m.terminate()
        if not keep:
            for u in udids:
                simctl("shutdown", u)
                simctl("delete", u)
        res["kept_udids"] = udids if keep else []
        res["ended"] = int(time.time())
        save()
    return 0


if __name__ == "__main__":
    sys.exit(main())
