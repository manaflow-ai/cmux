# SPDX-License-Identifier: MIT
"""Seeded experiment identity and planned trial coverage."""

import random


def design_fields(tasks: list[dict], arm_ids: list[str], seed: int) -> dict:
    # The task digest and arm-config digest intentionally sort their inputs,
    # but the execution order also affects the seeded schedule.
    return {"seed": seed, "task_order": [t["id"] for t in tasks], "arm_order": list(arm_ids)}


def make_schedule(tasks: list[dict], arm_ids: list[str], trials: int, seed: int) -> list[tuple]:
    rng = random.Random(seed)
    schedule = []
    for trial in range(trials):
        for task in tasks:
            order = list(arm_ids)
            rng.shuffle(order)
            schedule.extend((trial, task, arm) for arm in order)
    return schedule


def manifest(run_id: str, design: dict, platform: str, schedule: list[tuple]) -> dict:
    """Record every planned trial before any trial executes."""
    return {"version": 1, "run_id": run_id, "platform": platform, "design": design,
            "planned": [{"trial": trial, "task": task["id"], "arm": arm}
                        for trial, task, arm in schedule]}
