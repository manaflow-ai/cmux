"""A push run to a base branch is never cancelled by its own workflow's concurrency.

Merges to feat-cmux-next land faster than many workflows finish, and `cancel-in-progress: true` on a group that push
runs share cancelled each running push run as the next one queued: base verdicts never arrived and fixed reds stood
(ui shells build, 2026-12-04 21:00Z to 12-05 11:00Z: 29 of 31 push runs cancelled; #75068). GitHub keeps one pending
run a group and replaces it with each newer push, so a burst of merges still costs one run of the newest tip with
`cancel-in-progress: ${{ github.event_name != 'push' }}`.

A group unique to each push (it falls back to github.sha or github.run_id) never cancels another push run, so it may
keep `true`.
"""

import pathlib
import unittest

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

WORKFLOWS = pathlib.Path(__file__).resolve().parents[1] / ".github" / "workflows"
BASE_BRANCHES = {"main", "feat-cmux-next"}
# Cancels on purpose, or never runs on push.
ALLOWED = {
    ("cmux-tui-artifacts.yml", "stop-linux-legs-on-compile-red"),  # stops its own Linux legs once the compile is red
    ("cmux-next.yml", "app-compile-fleet"),  # its `if` is false on every event
}


def pushes_to_a_base(on) -> bool:
    if not isinstance(on, dict) or "push" not in on:
        return False
    push = on.get("push") or {}
    branches = push.get("branches") if isinstance(push, dict) else None
    return not branches or any(b in BASE_BRANCHES or b.startswith("**") for b in branches)


def unique_on_push(group: str) -> bool:
    return "|| github.sha" in group or "|| github.run_id" in group


def cancels_push(cip) -> bool:
    if cip is True:
        return True
    return isinstance(cip, str) and "push" not in cip and "pull_request" not in cip


class PushRunsNeverCancelled(unittest.TestCase):
    def test_no_shared_push_group_cancels_in_progress(self):
        bad = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            data = _safe_load_yaml(path.read_text(encoding="utf-8"))
            if not isinstance(data, dict) or not pushes_to_a_base(data.get("on", data.get(True))):
                continue
            blocks = [("", data.get("concurrency"))]
            blocks += [(name, (job or {}).get("concurrency")) for name, job in (data.get("jobs") or {}).items()]
            for where, block in blocks:
                if not isinstance(block, dict) or (path.name, where) in ALLOWED:
                    continue
                if cancels_push(block.get("cancel-in-progress")) and not unique_on_push(str(block.get("group"))):
                    bad.append(f"{path.name} {where or 'workflow'}")
        self.assertEqual(bad, [], "push runs to a base branch would cancel each other; use "
                         "cancel-in-progress: ${{ github.event_name != 'push' }} (or `&& (old)`)")


if __name__ == "__main__":
    unittest.main()
