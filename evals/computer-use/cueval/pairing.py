# SPDX-License-Identifier: MIT
"""Matched trial coverage for Computer Use comparisons (stdlib only)."""

from collections import defaultdict


_FIELDS = ("run_id", "agent", "model", "platform", "prereg", "task", "split")


def matched_trials(rows: list[dict], left: str, right: str) -> dict:
    """Compare only uniquely identified, scored trials of the same experiment.

    Missing metadata, absent partners and duplicate identities are excluded
    from the matched denominator and counted explicitly. This is descriptive
    pairing, not a claim of statistical independence or equivalent hardware.
    """
    groups = defaultdict(lambda: {left: [], right: []})
    counts = dict(both_pass=0, left_only_pass=0, right_only_pass=0, both_fail=0,
                  left_unmatched=0, right_unmatched=0, duplicate_keys=0,
                  duplicate_rows=0, invalid_rows=0)
    for row in rows:
        arm = row.get("arm")
        if arm not in (left, right):
            continue
        values = tuple(row.get(k) for k in _FIELDS)
        trial = row.get("trial")
        if (not all(isinstance(v, str) and v for v in values)
                or type(trial) is not int or trial < 0
                or type(row.get("success")) is not bool):
            counts["invalid_rows"] += 1
            continue
        groups[(*values, trial)][arm].append(row["success"])
    for a in groups.values():
        l, r = a[left], a[right]
        if len(l) > 1 or len(r) > 1:
            counts["duplicate_keys"] += 1
            counts["duplicate_rows"] += len(l) + len(r)
        elif not r:
            counts["left_unmatched"] += 1
        elif not l:
            counts["right_unmatched"] += 1
        elif l[0] and r[0]:
            counts["both_pass"] += 1
        elif l[0]:
            counts["left_only_pass"] += 1
        elif r[0]:
            counts["right_only_pass"] += 1
        else:
            counts["both_fail"] += 1
    counts["matched"] = sum(counts[k] for k in ("both_pass", "left_only_pass", "right_only_pass", "both_fail"))
    return counts
