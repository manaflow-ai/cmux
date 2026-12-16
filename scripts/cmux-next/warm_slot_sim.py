#!/usr/bin/env python3
"""warm_slot_sim: replay the DEV lease log through the warm-slot policy on a virtual clock (3 days in well under a
second), so a routing or disk-floor change is measured before it ships instead of after days of real leases.

    python3 scripts/cmux-next/warm_slot_sim.py              # the three policies at the shipped floors
    python3 scripts/cmux-next/warm_slot_sim.py --sweep      # floors x CI disk burn

Leo, 2026-12-14: "you guys need to get into the habit of doing faster-than-real-time sims and benches ... use them to
time virtual clocks and simulate far more often".

The model (every number is a flag or a FLEET row, measured live 2026-12-13 unless noted):
- Lease arrivals are the log's own (tests/fixtures/warm-slot-leases.json, host names dropped). A lease asks for a
  commit some way behind the tip (ASK_LAG_MEAN, geometric); a warm hit is a setup of <= 300 s, the log's own rule.
- Setup cost by distance from the slot's built commit: <= 5 commits live (20 s), <= 50 incremental (145 s, p50 on a
  lean slot), <= 400 tip push (645 s), else cold (1178 s). No free built slot: cold.
- The tip moves COMMITS_PER_H (feat-cmux-next first-parent, 1566 commits in the 59 h before the window's end).
- keep-warm runs every 10 min per Mac: a stale idle slot rebuilds to the tip when free disk is at or over the stop
  bound (FLEET_FLOOR). Under it the slot is skipped and stays stale (the live state of both M6 slots, 2026-12-13).
- CI scratch grows BURN GB/h per Mac and the Mac's own reclaim empties it every RECLAIM_H.
- Policies: `old` takes any free built slot (seeded random: the registry order is not distance-aware); `nearest`
  (cmux-infra#7487) takes the free slot nearest the asked commit when one is within 50 commits; `evict` is `nearest`
  plus loop.py evict_coldest: under FLEET_FLOOR the coldest idle slot drops its build products, and keep-warm
  rebuilds it (cold) only once DISK_FLOOR is free.
"""
from __future__ import annotations

import argparse
import json
import random
from dataclasses import dataclass, field
from pathlib import Path

FIXTURE = Path(__file__).resolve().parent / "tests" / "fixtures" / "warm-slot-leases.json"
HIT_S = 300
COMMITS_PER_H = 1566 / 59.1
ASK_LAG_MEAN = 105  # commits behind the tip a lease asks for (calibrated: `old` reproduces the log's before-rate)
LEASE_S = 45 * 60
STEP_S = 60
KEEP_WARM_S = 600
NEAR = 50
DOWN = 0.4  # share of slots out of the pool all window (calibrated: see the docstring)
JOB_GB = 15.0  # scratch one CI job writes (sweepable)
RETRY_MIN = 30.0  # a disk-failed CI job: its rerun and the queue wait
FAIL = 0.0  # share of keep-warm passes that leave the slot unbuilt (calibrated: see calibrate())

# Mac classes (counts, disk, slots of a size, free GB with no slot and no CI scratch, CI burn GB/h).
# M6 228 GB lean slots (28 GB) sat at 27-30 GB free with the slot present; M4 460 GB, M4 Pro 500 GB full slots (51 GB).
FLEET = [
    {"cls": "m6", "n": 2, "slots": 1, "size": 28, "base_free": 95, "burn": 6.0},
    {"cls": "m4", "n": 6, "slots": 1, "size": 51, "base_free": 170, "burn": 4.0},
    {"cls": "m4pro", "n": 2, "slots": 2, "size": 51, "base_free": 250, "burn": 4.0},
    {"cls": "ultra", "n": 1, "slots": 2, "size": 51, "base_free": 400, "burn": 4.0},
]


@dataclass
class Slot:
    size: float
    built: int = 0
    present: bool = True
    busy_until: float = 0.0  # a lease or a build
    last_use: float = 0.0


@dataclass
class Mac:
    cls: str
    base_free: float
    burn: float
    slots: list[Slot] = field(default_factory=list)
    scratch: float = 0.0

    def free(self) -> float:
        return self.base_free - self.scratch - sum(s.size for s in self.slots if s.present)


def cost(distance: int) -> float:
    if distance <= 5:
        return 20.0
    if distance <= NEAR:
        return 145.0
    if distance <= 400:
        return 645.0
    return 1178.0


def build_s(distance: int) -> float:
    return 145.0 if distance <= 200 else 645.0


def simulate(policy: str, leases: list[dict], *, fleet_floor: float = 30.0, disk_floor: float = 60.0,
             burn: dict | None = None, reclaim_h: float = 8.0, seed: int = 7, ask_lag: float = ASK_LAG_MEAN,
             lease_s: float = LEASE_S, fail: float = FAIL, job_gb: float = JOB_GB, down: float = DOWN, horizon: float | None = None) -> dict:
    rng = random.Random(seed)
    macs: list[Mac] = []
    for row in FLEET:
        for i in range(row["n"]):
            m = Mac(row["cls"], row["base_free"], (burn or {}).get(row["cls"], row["burn"]))
            m.scratch = (i * 2.7) % (m.burn * reclaim_h) if m.burn else 0.0  # Macs out of phase
            m.slots = [Slot(row["size"]) for _ in range(row["slots"])]
            macs.append(m)
    # Slots that are out of the pool for the whole window (unhealthy, reserved, unreachable): the log's ready rows
    # read 5.3 ready of ~17 on average. Same draw for every policy (its own seed).
    pool = [s for m in macs for s in m.slots]
    for s in random.Random(1000 + seed).sample(pool, round(down * len(pool))):
        s.present, s.size, s.busy_until = False, 0.0, float("inf")
    end = horizon or (max(l["t"] for l in leases) + STEP_S)
    queue = sorted(leases, key=lambda l: l["t"])
    qi, hits, total, ready_sum, ready_n, evictions = 0, 0, 0, 0, 0, 0
    ci_jobs, ci_failed, setup_total = 0, 0, 0.0
    next_job = [i * 431.0 for i in range(len(macs))]
    t = 0.0
    while t <= end:
        tip = int(COMMITS_PER_H * t / 3600)
        for i, m in enumerate(macs):
            m.scratch += m.burn * STEP_S / 3600
            if (t + i * 977) % (reclaim_h * 3600) < STEP_S:
                m.scratch = 0.0
            # The CI side: a job writes JOB_GB of scratch; one starts every JOB_GB / burn hours. It fails for disk when
            # the Mac has less than that free at its start (the runner gate only warns under its floor, 2026-12-08 logs).
            if m.burn and t >= next_job[i]:
                next_job[i] = t + job_gb / m.burn * 3600
                ci_jobs += 1
                ci_failed += m.free() < job_gb
        if t % KEEP_WARM_S == 0:
            for m in macs:
                idle = [s for s in m.slots if s.present and s.busy_until <= t]
                if policy == "evict":
                    for s in sorted(idle, key=lambda s: s.last_use):
                        if m.free() >= fleet_floor:
                            break
                        s.present = False
                        evictions += 1
                for s in m.slots:
                    if s.busy_until > t:
                        continue
                    if not s.present:
                        if m.free() >= disk_floor:
                            s.present, s.built, s.busy_until = True, tip, t + 1178
                        continue
                    if s.built < tip and m.free() >= fleet_floor:
                        s.busy_until = t + build_s(tip - s.built)
                        if rng.random() >= fail:  # a failed pass leaves the slot where it was
                            s.built = tip
        ready = [s for m in macs for s in m.slots if s.present and s.busy_until <= t and tip - s.built <= NEAR]
        ready_sum, ready_n = ready_sum + len(ready), ready_n + 1
        while qi < len(queue) and queue[qi]["t"] <= t:
            ask = max(0, tip - int(rng.expovariate(1 / ask_lag)))
            free = [s for m in macs for s in m.slots if s.present and s.busy_until <= t]
            pick = None
            if free:
                if policy in ("nearest", "evict"):
                    near = [s for s in free if abs(s.built - ask) <= NEAR]
                    if near:
                        pick = min(near, key=lambda s: abs(s.built - ask))
                pick = pick or rng.choice(free)
            setup = cost(abs(pick.built - ask)) if pick else 1178.0
            if pick:
                pick.busy_until, pick.built, pick.last_use = t + setup + lease_s, ask, t
            hits += setup <= HIT_S
            setup_total += setup
            total += 1
            qi += 1
        t += STEP_S
    return {"policy": policy, "hits": hits, "leases": total, "rate": round(hits / max(total, 1), 3),
            "ready_mean": round(ready_sum / max(ready_n, 1), 2), "evictions": evictions,
            "ci_jobs": ci_jobs, "ci_failed": ci_failed,
            # Minutes lost: agents waiting on lease setup, plus a CI retry (RETRY_MIN) per disk-failed job.
            "cost_min": round(setup_total / 60 + ci_failed * RETRY_MIN, 1)}


def load(path: Path = FIXTURE) -> dict:
    return json.loads(path.read_text())


def mean_rate(policy: str, leases: list[dict], seeds: range = range(20), **kw) -> float:
    rs = [simulate(policy, leases, seed=s, **kw)["rate"] for s in seeds]
    return round(sum(rs) / len(rs), 3)


def mean_of(policy: str, leases: list[dict], key: str, seeds: range = range(20), **kw) -> float:
    rs = [simulate(policy, leases, seed=s, **kw)[key] for s in seeds]
    return round(sum(rs) / len(rs), 3)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--sweep", action="store_true", help="sweep the two floors and the M6 CI burn")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    fx = load()
    before = [l for l in fx["leases"] if l["t"] < fx["merge_s"]]
    observed = sum(l["hit"] for l in before)
    out = {"observed_before": f"{observed}/{len(before)}",
           "observed_ready_mean": round(sum(r[2] for r in fx["ready"]) / len(fx["ready"]), 2),
           "policies": {p: mean_rate(p, before) for p in ("old", "nearest", "evict")},
           "one_run": {p: simulate(p, before) for p in ("old", "nearest", "evict")}}
    if a.sweep:
        rows = []
        for burn in (3.0, 6.0, 9.0):
            for job in (10.0, 15.0, 25.0):
                for ff, df in ((30, 40), (30, 60), (40, 60), (20, 40)):
                    kw = {"fleet_floor": ff, "disk_floor": df, "burn": {"m6": burn}, "job_gb": job}
                    row = {"m6_burn": burn, "job_gb": job, "fleet_floor": ff, "disk_floor": df}
                    for p in ("nearest", "evict"):
                        row[p] = {k: mean_of(p, before, k, **kw) for k in ("rate", "ci_failed", "cost_min")}
                    rows.append(row)
        out["sweep"] = rows
    print(json.dumps(out, indent=1))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
