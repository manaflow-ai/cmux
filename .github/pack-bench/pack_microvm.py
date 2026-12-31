#!/usr/bin/env python3
"""Resident-packing bench for cmux-vmd: how many 2-vCPU / 4 GiB agent microVMs one owned box holds (M1-M9).

Leo, 2026-11-29: "we also need to measure our packing. we need to easure so, so fucking much". The metric
definitions are docs/findings/2026-11-29-pricing-margin.md Part 3 (hq#39444). This script records each of them, and
NOW publishes the result as `pack.microvm` (tools/fleet-reconcilers/now_pack_microvm.py; the census carries the
newest result file, leo-workspace tools/now_pack_microvm_source.py).

It drives the cmux-vmd v1 API (cmux-platform src/server/cloud/ownhost/API.md) on this host, as root:

    sudo python3 -I pack_microvm.py --share-gib 40 --out /cache/pack-microvm

1. Baseline: one running agent, --turns synthetic agent turns one at a time; turn p95 at 1x is the bound's base.
2. Running ramp (M1, M2, M4, M6): add idle running agents in --ramp steps. At each step, wait --idle-s, read memory
   PSI, the share's memory.current, each Firecracker process's PSS, then run one turn on every --active-share of
   them at once (guest steal from /proc/stat around the turn). The ramp stops at the first step that crosses a bound:
   memory PSI `full avg10` > 2%, turn p95 > 1.25x baseline, the share full (--share-gib), or the daemon's host_full.
   The last step inside every bound is the running bound.
   On a shared box, set CONFIRM_WAIT_S: a step whose only crossings are PSI or turn p95 is measured again once host
   PSI has had that long to settle, and the bound counts only if it holds (the row carries confirm_of).
3. Paused ramp (M1, M5): from the running bound, add agents and pause them (resident in RAM), checking the bounds
   on the running ones, until a bound crosses. Then resume --resumes paused agents one at a time and in one burst,
   paused to first exec (M5), and pause them again.
   With --pause-to-disk every pause is written out (cmux-vmd's POST /v1/machines/{id}/pause {"to_disk": true},
   cmux#66661 and the diff write-outs of cmux#67132), so a paused agent holds no RAM. The share then counts only
   resident memory (memory.current less the page cache the write-outs leave, memory.stat `file`), the paused ramp
   also stops at --disk-floor-gib free on the data dir, and agents_per_thread_at_bound counts every agent held
   inside the bounds (running plus paused on disk; `agents_per_thread_basis` says which).
4. M9: the daemon's data dir growth over the run, per agent. M3/M4: PSS and cores of the agents during a turn.
   M7 (pause share, autocloud-pause-scheduler) and M8 (billing ledger) are not this bench's: they are null here.

Every VM it makes carries tag {"pack_bench": RUN_ID} and name pack-bench-RUN_ID-N; it deletes exactly those at the end
(and on Ctrl-C), never anything else. It writes RUN_DIR/result.json (schema pack-microvm/v1) and RUN_DIR/steps.jsonl,
and copies result.json to --latest (default ~/.local/state/pack-microvm/latest.json of the invoking user) for the
census.

The turn is synthetic, not Claude Code: the autocloud rootfs has no agent runtime. It is CPU (sha256 over --turn-mib
of random bytes), memory (holds that buffer) and disk (writes and fsyncs it, then a git commit of 500 files when git
is in the guest). result.json names it under `turn`, so a row read from it never passes as a real agent turn.
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures as cf
import datetime as dt
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import statistics
import sys
import time
import urllib.error
import urllib.request
import uuid

SCHEMA = "pack-microvm/v1"
PSI_FULL_BOUND = 2.0       # memory PSI full avg10, percent (Part 3)
P95_RATIO_BOUND = 1.25     # turn p95 over the 1x baseline (Part 3 M6)
DEFAULT_RAMP = (10, 25, 50, 100, 200)

TURN_SH = r"""set -e
d=$(mktemp -d /tmp/turn.XXXX)
head -c {mib}M /dev/urandom > $d/blob
sha256sum $d/blob >/dev/null
python3 - "$d" <<'EOF' 2>/dev/null || true
import hashlib, sys
b = open(sys.argv[1] + "/blob", "rb").read()
for _ in range(3):
    hashlib.sha256(b).digest()
EOF
sync $d/blob 2>/dev/null || sync
if command -v git >/dev/null 2>&1; then
  cd $d && git init -q r && cd r && for i in $(seq 1 500); do echo $i > f$i; done
  git add -A && git -c user.email=b@x -c user.name=b commit -qm t
fi
rm -rf $d
"""


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def pct(values, q):
    v = sorted(x for x in values if x is not None)
    if not v:
        return None
    k = (len(v) - 1) * q
    lo, hi = math.floor(k), math.ceil(k)
    return v[lo] if lo == hi else v[lo] + (v[hi] - v[lo]) * (k - lo)


def rnd(x, n=3):
    return None if x is None else round(x, n)


class Api:
    def __init__(self, base: str, token: str, timeout: float = 120):
        self.base, self.token, self.timeout = base.rstrip("/"), token, timeout

    def call(self, method: str, path: str, body: dict | None = None, timeout: float | None = None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.base + path, data=data, method=method,
                                     headers={"authorization": f"Bearer {self.token}",
                                              "content-type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout or self.timeout) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            try:
                doc = json.loads(e.read() or b"{}")
            except ValueError:
                doc = {}
            return e.code, doc

    def create(self, name, tag, template, vcpus, mem_mib, disk_gib):
        return self.call("POST", "/v1/vms", {"request_id": "create:" + name, "template_id": template, "vcpus": vcpus,
                                             "mem_mib": mem_mib, "disk_gib": disk_gib, "name": name, "tag": tag,
                                             "egress": {"mode": "none"}}, timeout=300)

    def verb(self, vm_id, verb):
        return self.call("POST", f"/v1/vms/{vm_id}/{verb}", {"request_id": f"{verb}:{vm_id}:{uuid.uuid4().hex}"})

    def pause_to_disk(self, vm_id):
        """cmux-vmd's own route: the own-host /v1/vms pause takes the daemon's default; this one writes it out.
        The reply carries pause_ms, write_ms, merge_ms, written_bytes and snapshot_type (full or diff)."""
        return self.call("POST", f"/v1/machines/{vm_id}/pause", {"to_disk": True}, timeout=300)

    def delete(self, vm_id):
        return self.call("DELETE", f"/v1/vms/{vm_id}", {"request_id": f"delete:{vm_id}"})

    def exec(self, vm_id, command, timeout_ms=120_000):
        st, doc = self.call("POST", f"/v1/vms/{vm_id}/exec", {"command": command, "timeout_ms": timeout_ms},
                            timeout=timeout_ms / 1000 + 30)
        out = base64.b64decode(doc.get("stdout_b64") or b"").decode(errors="replace") if st == 200 else ""
        return st, doc.get("exit_code"), out

    def by_tag(self, key, value):
        vms, off = [], 0
        while True:
            st, doc = self.call("GET", f"/v1/vms?label={key}:{value}&offset={off}&limit=100")
            if st != 200:
                return vms
            batch = doc.get("vms") or []
            vms += batch
            off += len(batch)
            if not batch or off >= int(doc.get("total") or 0):
                return vms


# ---- host reads ----

def read(path) -> str:
    try:
        return Path(path).read_text()
    except OSError:
        return ""


def psi_memory_full(path="/proc/pressure/memory"):
    m = re.search(r"^full avg10=([\d.]+)", read(path), re.M)
    return float(m.group(1)) if m else None


def slice_dir(name: str) -> Path:
    return Path("/sys/fs/cgroup") / name


def slice_bytes(name: str, leaf: str):
    raw = read(slice_dir(name) / leaf).strip()
    return None if not raw or raw == "max" else int(raw)


def slice_stat(name: str, key: str):
    for line in read(slice_dir(name) / "memory.stat").splitlines():
        k, _, v = line.partition(" ")
        if k == key and v.strip().isdigit():
            return int(v)
    return None


def threads() -> int:
    return os.cpu_count() or 1


def fc_pids() -> dict:
    """pid -> cmdline of every firecracker process (the daemon's children)."""
    out = {}
    for p in Path("/proc").iterdir():
        if not p.name.isdigit():
            continue
        try:
            cmd = (p / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")
        except OSError:
            continue
        if "firecracker" in cmd.split(" ")[0] or " firecracker" in cmd[:200]:
            out[int(p.name)] = cmd
    return out


def pid_for(vm_id: str, name: str, pids: dict):
    for pid, cmd in pids.items():
        if vm_id in cmd or name in cmd:
            return pid
    for pid in pids:  # cmux-vmd runs firecracker in machines/<vm_id>/ with a relative --api-sock
        try:
            if os.path.basename(os.readlink(f"/proc/{pid}/cwd")) == vm_id:
                return pid
        except OSError:
            pass
    for pid in pids:  # the VM's id in its cgroup path or environment
        if vm_id in read(f"/proc/{pid}/cgroup"):
            return pid
        try:
            if vm_id.encode() in Path(f"/proc/{pid}/environ").read_bytes():
                return pid
        except OSError:
            pass
    return None


def pss_mb(pid):
    m = re.search(r"^Pss:\s+(\d+) kB", read(f"/proc/{pid}/smaps_rollup"), re.M) if pid else None
    return int(m.group(1)) / 1024 if m else None


def cpu_ticks(pid):
    f = read(f"/proc/{pid}/stat").rsplit(")", 1)[-1].split() if pid else []
    return int(f[11]) + int(f[12]) if len(f) > 12 else None  # utime + stime


def dir_bytes(path: str) -> int | None:
    total = 0
    if not os.path.isdir(path):
        return None
    for root, _, files in os.walk(path):
        for f in files:
            try:
                total += os.lstat(os.path.join(root, f)).st_blocks * 512
            except OSError:
                pass
    return total


def guest_steal(stat: str):
    m = re.search(r"^cpu\s+(.+)$", stat, re.M)
    if not m:
        return None
    f = [int(x) for x in m.group(1).split()]
    return sum(f[:8]), (f[7] if len(f) > 7 else 0)


# ---- the bench ----

class Bench:
    def __init__(self, a):
        self.a = a
        self.api = Api(a.api, Path(a.token_file).read_text().strip())
        self.run_id = a.run_id or dt.datetime.now(dt.timezone.utc).strftime("%m%d%H%M") + "-" + uuid.uuid4().hex[:4]
        self.tag = {"pack_bench": self.run_id}
        self.dir = Path(a.out) / self.run_id
        self.dir.mkdir(parents=True, exist_ok=True)
        self.vms: list[dict] = []          # {vm_id, name, state, pid}
        self.seq = 0
        self.steps: list[dict] = []
        self.baseline_p95 = None
        self.turn_cmd = TURN_SH.format(mib=a.turn_mib)
        self.stop_reason = None
        self.writes: list[dict] = []        # --pause-to-disk: each write-out's reply

    def log(self, msg):
        print(f"{now_iso()} {msg}", file=sys.stderr, flush=True)

    def step_out(self, row):
        self.steps.append(row)
        with open(self.dir / "steps.jsonl", "a") as f:
            f.write(json.dumps(row) + "\n")
        self.log(json.dumps(row))

    def add(self, paused: bool) -> str | None:
        """One agent, running (exec answered) or paused; None and stop_reason on host_full."""
        self.seq += 1
        name = f"pack-bench-{self.run_id}-{self.seq}"
        t0 = time.monotonic()
        st, doc = self.api.create(name, self.tag, self.a.template, self.a.vcpus, self.a.mem_mib, self.a.disk_gib)
        code = (doc.get("error") or {}).get("code")
        if st in (429, 503) and code == "host_full":
            self.stop_reason = "host_full"
            return None
        if st not in (200, 201) or not doc.get("vm_id"):
            raise RuntimeError(f"create {name}: {st} {code}: {(doc.get('error') or {}).get('message') or doc}")
        vm = {"vm_id": doc["vm_id"], "name": name, "state": doc.get("state"), "pid": None}
        self.vms.append(vm)
        for _ in range(120):
            est, rc, _ = self.api.exec(vm["vm_id"], "true", 10_000)
            if est == 200 and rc == 0:
                break
            time.sleep(0.5)
        else:
            raise RuntimeError(f"{name}: no exec within 60 s")
        vm["ready_s"] = time.monotonic() - t0
        vm["state"] = "running"
        if paused:
            self.pause(vm)
        return vm["vm_id"]

    def pause(self, vm):
        if self.a.pause_to_disk:
            st, doc = self.api.pause_to_disk(vm["vm_id"])
            if st != 200 or not doc.get("on_disk"):
                raise RuntimeError(f"pause to disk {vm['name']}: {st} {(doc.get('error') or {}).get('code')}")
            self.writes.append({k: doc.get(k) for k in ("pause_ms", "write_ms", "merge_ms", "written_bytes",
                                                          "mem_bytes", "snapshot_type")})
            vm["pid"] = None  # its Firecracker is gone
        else:
            st, doc = self.api.verb(vm["vm_id"], "pause")
            if st != 200:
                raise RuntimeError(f"pause {vm['name']}: {st}")
        vm["state"] = "paused"

    def share_bytes(self):
        """The share's memory: memory.current, less its page cache under --pause-to-disk (the write-outs' file pages
        are reclaimable and charged to the slice; a paused-on-disk agent holds no resident memory)."""
        cur = slice_bytes(self.a.slice, "memory.current")
        if cur is None or not self.a.pause_to_disk:
            return cur
        return max(0, cur - (slice_stat(self.a.slice, "file") or 0))

    def disk_free_gib(self):
        try:
            return shutil.disk_usage(self.a.data_dir).free / 2**30
        except OSError:
            return None

    def resume_to_exec(self, vm) -> float:
        t0 = time.monotonic()
        st, _ = self.api.verb(vm["vm_id"], "resume")
        if st != 200:
            raise RuntimeError(f"resume {vm['name']}: {st}")
        for _ in range(400):
            est, rc, _ = self.api.exec(vm["vm_id"], "true", 10_000)
            if est == 200 and rc == 0:
                vm["state"] = "running"
                return time.monotonic() - t0
            time.sleep(0.05)
        raise RuntimeError(f"{vm['name']}: no exec within 20 s of resume")

    def running(self):
        return [v for v in self.vms if v["state"] == "running"]

    def paused(self):
        return [v for v in self.vms if v["state"] == "paused"]

    def map_pids(self):
        pids = fc_pids()
        for v in self.vms:
            if not v.get("pid") or not Path(f"/proc/{v['pid']}").exists():
                v["pid"] = pid_for(v["vm_id"], v["name"], pids)

    def turn(self, vm) -> dict:
        """One synthetic turn: wall seconds, guest steal %, host cores and PSS of its Firecracker process."""
        _, _, s0 = self.api.exec(vm["vm_id"], "cat /proc/stat", 10_000)
        c0, t0 = cpu_ticks(vm.get("pid")), time.monotonic()
        mid = {}

        def sample():
            time.sleep(0.5)
            mid["pss"] = pss_mb(vm.get("pid"))
        with cf.ThreadPoolExecutor(1) as ex:
            fut = ex.submit(sample)
            st, rc, _ = self.api.exec(vm["vm_id"], self.turn_cmd, 300_000)
            fut.result()
        wall = time.monotonic() - t0
        c1 = cpu_ticks(vm.get("pid"))
        _, _, s1 = self.api.exec(vm["vm_id"], "cat /proc/stat", 10_000)
        steal = None
        a, b = guest_steal(s0), guest_steal(s1)
        if a and b and b[0] > a[0]:
            steal = 100.0 * (b[1] - a[1]) / (b[0] - a[0])
        hz = os.sysconf("SC_CLK_TCK")
        cores = (c1 - c0) / hz / wall if c0 is not None and c1 is not None and wall > 0 else None
        return {"ok": st == 200 and rc == 0, "wall_s": wall, "steal_pct": steal, "cores": cores, "pss_mb": mid.get("pss")}

    def turns_at_once(self, vms) -> list[dict]:
        if not vms:
            return []
        with cf.ThreadPoolExecutor(len(vms)) as ex:
            return list(ex.map(self.turn, vms))

    def measure(self, phase: str, active: int) -> dict:
        """A PSI or turn-p95 crossing counts only if it holds on a second measure, taken after host PSI (shared with
        other tenants on a busy box) has had CONFIRM_WAIT_S to fall back under the bound. Off when unset or 0."""
        row = self._measure(phase, active)
        noise = [w for w in row["over"] if w.startswith(("memory PSI", "turn p95"))]
        wait = int(os.environ.get("CONFIRM_WAIT_S", "0") or 0)
        if wait and noise and len(noise) == len(row["over"]):
            t0 = time.monotonic()
            while time.monotonic() - t0 < wait and (psi_memory_full() or 0) > PSI_FULL_BOUND:
                time.sleep(5)
            row = self._measure(phase, active, confirm_of=row["over"])
        return row

    def _measure(self, phase: str, active: int, confirm_of=None) -> dict:
        time.sleep(self.a.idle_s)
        self.map_pids()
        idle_pss = [pss_mb(v.get("pid")) for v in self.vms]
        run = self.running()
        sample = run[:: max(1, len(run) // max(1, active))][:active] if run else []
        res = self.turns_at_once(sample)
        walls = [r["wall_s"] for r in res if r["ok"]]
        p95 = pct(walls, 0.95)
        psi = psi_memory_full()
        cur = self.share_bytes()
        free = self.disk_free_gib() if self.a.pause_to_disk else None
        row = {"at": now_iso(), "phase": phase, "running": len(run), "paused": len(self.paused()),
               "resident": len(run) + len(self.paused()), "active": len(sample), "turns_ok": len(walls),
               "turn_p50_s": rnd(pct(walls, 0.5)), "turn_p95_s": rnd(p95),
               "turn_p95_ratio": rnd(p95 / self.baseline_p95) if p95 and self.baseline_p95 else None,
               "steal_pct_mean": rnd(statistics.fmean([r["steal_pct"] for r in res if r["steal_pct"] is not None])
                                     if any(r["steal_pct"] is not None for r in res) else None),
               "active_cores": [rnd(r["cores"]) for r in res], "active_pss_mb": [rnd(r["pss_mb"], 1) for r in res],
               "idle_pss_mb_p50": rnd(pct(idle_pss, 0.5), 1), "idle_pss_mb_p95": rnd(pct(idle_pss, 0.95), 1),
               "idle_pss_mb": [rnd(x, 1) for x in idle_pss],
               "pids_found": sum(1 for v in self.vms if v.get("pid")),
               "psi_full_avg10": psi,
               "slice_psi_full_avg10": psi_memory_full(str(slice_dir(self.a.slice) / "memory.pressure")),
               "share_current_gib": rnd(cur / 2**30 if cur else None, 2),
               "agents_per_thread": rnd(len(run) / threads())}
        if self.a.pause_to_disk:
            row["on_disk"] = len(self.paused())
            row["disk_free_gib"] = rnd(free, 1)
        row["over"] = self.over(row)
        if confirm_of is not None:
            row["confirm_of"] = confirm_of
        self.step_out(row)
        return row

    def over(self, row) -> list[str]:
        why = []
        if row["psi_full_avg10"] is not None and row["psi_full_avg10"] > PSI_FULL_BOUND:
            why.append(f"memory PSI full avg10 {row['psi_full_avg10']} > {PSI_FULL_BOUND}")
        if row["turn_p95_ratio"] is not None and row["turn_p95_ratio"] > P95_RATIO_BOUND:
            why.append(f"turn p95 {row['turn_p95_ratio']}x > {P95_RATIO_BOUND}x")
        if row["share_current_gib"] is not None and row["share_current_gib"] >= self.a.share_gib * 0.97:
            why.append(f"share {row['share_current_gib']} GiB at its {self.a.share_gib} GiB")
        if row["turns_ok"] < row["active"]:
            why.append(f"{row['active'] - row['turns_ok']} turns failed")
        floor = getattr(self.a, "disk_floor_gib", None) if getattr(self.a, "pause_to_disk", False) else None
        if floor is not None and row.get("disk_free_gib") is not None and row["disk_free_gib"] < floor:
            why.append(f"disk {row['disk_free_gib']} GiB free under its {floor} GiB floor")
        if self.stop_reason:
            why.append(self.stop_reason)
        return why

    def active_for(self, n: int) -> int:
        return max(1, math.ceil(n * self.a.active_share))

    def fill_to(self, n: int, paused: bool) -> bool:
        """Add agents (running, or paused when PAUSED) until N of that kind exist; False on host_full or a full share."""
        count = (lambda: len(self.paused())) if paused else (lambda: len(self.running()))
        while count() < n:
            if len(self.vms) >= self.a.max_agents:
                self.stop_reason = f"max agents {self.a.max_agents}"
                return False
            batch = min(self.a.batch, n - count())
            with cf.ThreadPoolExecutor(batch) as ex:
                list(ex.map(lambda _: self.add(paused), range(batch)))
            if self.stop_reason:
                return False
            cur = self.share_bytes()
            if cur and cur >= self.a.share_gib * 2**30 * 0.97:
                self.stop_reason = "share full while adding"
                return False
        return True

    def run(self) -> dict:
        disk0 = dir_bytes(self.a.data_dir)
        t_start = now_iso()
        # 1x baseline: one agent, turns one at a time.
        self.add(paused=False)
        self.map_pids()
        self.api.exec(self.vms[0]["vm_id"], self.turn_cmd, 300_000)  # warm the guest's page cache once
        base = [self.turn(self.vms[0]) for _ in range(self.a.turns)]
        walls = [r["wall_s"] for r in base if r["ok"]]
        self.baseline_p95 = pct(walls, 0.95)
        self.step_out({"at": now_iso(), "phase": "baseline", "running": 1, "turns_ok": len(walls),
                       "turn_p50_s": rnd(pct(walls, 0.5)), "turn_p95_s": rnd(self.baseline_p95),
                       "steal_pct_mean": rnd(statistics.fmean([r["steal_pct"] for r in base if r["steal_pct"] is not None])
                                             if any(r["steal_pct"] is not None for r in base) else None),
                       "cores": [rnd(r["cores"]) for r in base], "pss_mb": [rnd(r["pss_mb"], 1) for r in base]})
        # Running ramp, then the per-thread multiples M6 names (1x..8x) when the ramp did not reach them.
        ramp = sorted(set(self.a.ramp) | {m * threads() for m in (1, 2, 4, 8)})
        run_bound, last_ok = None, None
        for n in ramp:
            if not self.fill_to(n, paused=False) and len(self.running()) < n:
                row = self.measure("running", self.active_for(len(self.running())))
                run_bound = last_ok
                break
            row = self.measure("running", self.active_for(n))
            if row["over"]:
                run_bound = last_ok
                break
            last_ok = row
        else:
            run_bound = last_ok
        self.stop_reason = None
        # Settle back to the running bound, then add paused agents on top.
        keep = (run_bound or {}).get("running") or 1
        for v in self.running()[keep:]:
            self.pause(v)
        resident_bound = run_bound
        if not self.a.skip_paused:
            step = max(self.a.batch, keep)
            while True:
                ok = self.fill_to(len(self.paused()) + step, paused=True)
                row = self.measure("paused", self.active_for(keep))
                if row["over"] or not ok:
                    break
                resident_bound = row
        # M5: paused -> first exec, one at a time, then one burst.
        resume = {"single": [], "burst": []}
        paused = self.paused()[: self.a.resumes]
        for v in paused:
            resume["single"].append(self.resume_to_exec(v))
            self.pause(v)
        burst = self.paused()[: min(self.a.burst, len(self.paused()))]
        if burst:
            with cf.ThreadPoolExecutor(len(burst)) as ex:
                resume["burst"] = list(ex.map(self.resume_to_exec, burst))
            for v in burst:
                self.pause(v)
        disk1 = dir_bytes(self.a.data_dir)
        return self.result(t_start, run_bound, resident_bound, resume, disk0, disk1)

    def result(self, t_start, run_bound, resident_bound, resume, disk0, disk1) -> dict:
        th = threads()
        rows = [s for s in self.steps if s.get("phase") in ("running", "paused")]
        inside = [s for s in rows if not s.get("over")]
        idle = [x for s in inside for x in s.get("idle_pss_mb") or [] if x is not None]
        act_pss = [x for s in inside for x in s.get("active_pss_mb") or [] if x is not None]
        act_cores = [x for s in inside for x in s.get("active_cores") or [] if x is not None]
        by_mult = {}
        for m in (1, 2, 4, 8):
            hit = [s for s in rows if s.get("phase") == "running" and s["running"] >= m * th]
            if hit:
                by_mult[m] = hit[0]
        all_resume = resume["single"] + resume["burst"]
        resident_max = (resident_bound or {}).get("resident")
        n_made = len(self.vms)
        disk = self.a.pause_to_disk
        # Under --pause-to-disk the paused agents hold no RAM, so the bound's count is every agent held inside it.
        at_bound = (resident_max if disk else (run_bound or {}).get("running", 0)) if run_bound else None
        w = self.writes
        wb = [x["written_bytes"] / 2**20 for x in w if x.get("written_bytes") is not None]
        wms = [x["write_ms"] for x in w if x.get("write_ms") is not None]
        pms = [x["pause_ms"] for x in w if x.get("pause_ms") is not None]
        out = {
            "schema": SCHEMA, "at": now_iso(), "started_at": t_start, "run_id": self.run_id,
            "run_host": os.uname().nodename, "threads": th, "vcpus": self.a.vcpus, "mem_mib": self.a.mem_mib,
            "share_gib": self.a.share_gib, "slice": self.a.slice,
            "slice_memory_max_gib": rnd((slice_bytes(self.a.slice, "memory.max") or 0) / 2**30 or None, 1),
            "ksm": read("/sys/kernel/mm/ksm/run").strip() or None,
            "zswap": read("/sys/module/zswap/parameters/enabled").strip() or None,
            "turn": {"kind": "synthetic", "mib": self.a.turn_mib, "active_share": self.a.active_share,
                     "baseline_p95_s": rnd(self.baseline_p95)},
            "bounds": {"psi_full_avg10": PSI_FULL_BOUND, "turn_p95_ratio": P95_RATIO_BOUND},
            "stopped_by": next((s["over"] for s in reversed(rows) if s.get("over")), None),
            # M1
            "resident_max": resident_max,
            "per_thread": rnd(resident_max / th) if resident_max else None,
            "running_max": (run_bound or {}).get("running"),
            "agents_per_thread_at_bound": rnd(at_bound / th) if at_bound else None,
            "agents_per_thread_basis": "running+paused_on_disk" if disk else "running",
            "running_per_thread_at_bound": rnd((run_bound or {}).get("running", 0) / th) if run_bound else None,
            "pause_mode": "disk" if disk else "memory",
            "pause_to_disk": {"n": len(w), "written_mib_p50": rnd(pct(wb, 0.5), 1), "written_mib_p95": rnd(pct(wb, 0.95), 1),
                              "write_ms_p50": rnd(pct(wms, 0.5), 1), "pause_ms_p95": rnd(pct(pms, 0.95), 1),
                              "diff": sum(1 for x in w if x.get("snapshot_type") == "diff"),
                              "disk_floor_gib": self.a.disk_floor_gib} if disk else None,
            # M2 (idle_s seconds idle; a 900 s read is --idle-s 900)
            "idle_s": self.a.idle_s,
            "idle_ram_mb": {"p50": rnd(pct(idle, 0.5), 1), "p95": rnd(pct(idle, 0.95), 1), "n": len(idle)},
            # M3, M4
            "active_ram_mb": {"p50": rnd(pct(act_pss, 0.5), 1), "p95": rnd(pct(act_pss, 0.95), 1), "n": len(act_pss)},
            "active_cores": {"mean": rnd(statistics.fmean(act_cores)) if act_cores else None,
                             "p95": rnd(pct(act_cores, 0.95)), "n": len(act_cores)},
            # M5
            "resume_s": {"p50": rnd(pct(all_resume, 0.5)), "p95": rnd(pct(all_resume, 0.95)),
                         "max": rnd(max(all_resume)) if all_resume else None, "n": len(all_resume),
                         "single_p50": rnd(pct(resume["single"], 0.5)), "burst_p95": rnd(pct(resume["burst"], 0.95)),
                         "burst_n": len(resume["burst"])},
            # M6
            "steal_pct_at": {f"{m}x": by_mult[m].get("steal_pct_mean") for m in by_mult},
            "turn_p95_ratio_at": {f"{m}x": by_mult[m].get("turn_p95_ratio") for m in by_mult},
            # M7, M8: other lanes' sources
            "paused_share_24h": None, "used_share_by_plan": None,
            # M9
            "disk_gb_per_agent": rnd((disk1 - disk0) / n_made / 1e9) if disk0 is not None and disk1 is not None and n_made else None,
            "agents_made": n_made, "steps": len(self.steps),
        }
        return out

    def cleanup(self):
        mine = {v["vm_id"] for v in self.vms} | {v.get("vm_id") for v in self.api.by_tag("pack_bench", self.run_id)}
        mine.discard(None)
        with cf.ThreadPoolExecutor(16) as ex:
            list(ex.map(self.api.delete, mine))
        self.log(f"deleted {len(mine)} bench VMs (tag pack_bench={self.run_id})")


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--api", default="http://127.0.0.1:7070")
    p.add_argument("--token-file", default="/etc/cmux-vmd/token")
    p.add_argument("--template", default="autocloud")
    p.add_argument("--vcpus", type=int, default=2)
    p.add_argument("--mem-mib", type=int, default=4096)
    p.add_argument("--disk-gib", type=int, default=10)
    p.add_argument("--slice", default="cmux-vmd.slice", help="the cgroup the daemon's VMs run in")
    p.add_argument("--share-gib", type=float, default=40, help="stop when the slice's memory.current reaches this")
    p.add_argument("--data-dir", default="/var/lib/cmux-vmd", help="M9: its growth over the run, per agent")
    p.add_argument("--ramp", type=lambda s: [int(x) for x in s.split(",")], default=list(DEFAULT_RAMP))
    p.add_argument("--batch", type=int, default=5, help="creates at once")
    p.add_argument("--idle-s", type=int, default=60)
    p.add_argument("--turns", type=int, default=20, help="baseline turns at 1x")
    p.add_argument("--turn-mib", type=int, default=256)
    p.add_argument("--active-share", type=float, default=0.25, help="share of running agents in a turn at once")
    p.add_argument("--resumes", type=int, default=20)
    p.add_argument("--burst", type=int, default=20)
    p.add_argument("--max-agents", type=int, default=400)
    p.add_argument("--skip-paused", action="store_true")
    p.add_argument("--pause-to-disk", action="store_true",
                   help="write each paused agent out (cmux-vmd /v1/machines/{id}/pause to_disk); the share counts "
                   "resident memory only and the bound counts paused-on-disk agents (raise --max-agents to reach 2x)")
    p.add_argument("--disk-floor-gib", type=float, default=20, help="--pause-to-disk: stop under this free on --data-dir")
    p.add_argument("--run-id")
    p.add_argument("--out", default="/cache/pack-microvm")
    p.add_argument("--latest", default=None, help="copy result.json here for the census (default: "
                   "~SUDO_USER/.local/state/pack-microvm/latest.json)")
    a = p.parse_args(argv)
    lim = slice_bytes(a.slice, "memory.max")
    if lim and lim < a.share_gib * 2**30 * 0.97:
        a.share_gib = lim / 2**30  # never aim past the slice's own MemoryMax
    b = Bench(a)
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
    try:
        res = b.run()
    except BaseException as e:
        b.log(f"bench stopped: {type(e).__name__}: {e}")
        res = None
        if not isinstance(e, (KeyboardInterrupt, RuntimeError)):
            raise
    finally:
        b.cleanup()
    if res is None:
        return 1
    path = b.dir / "result.json"
    path.write_text(json.dumps(res, indent=1) + "\n")
    user = os.environ.get("SUDO_USER")
    home = Path(os.path.expanduser(f"~{user}")) if user else Path.home()
    latest = Path(a.latest) if a.latest else home / ".local/state/pack-microvm/latest.json"
    latest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(path, latest)
    if user:
        try:
            shutil.chown(latest, user)
            shutil.chown(latest.parent, user)
        except (LookupError, OSError):
            pass
    print(json.dumps(res, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
