"""scripts/ci/reach_map.py: a path -> job-family reachability map read from the tree's declared inputs."""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import reach_map as r  # noqa: E402


def test_map_covers_every_workflow():
    data = r.load()
    names = {p.name for p in (ROOT / ".github/workflows").glob("*.y*ml")}
    assert set(data["workflows"]) == names
    for fam, wfs in data["families"].items():
        assert all(data["workflows"][w]["family"] == fam for w in wfs)


def test_unknown_files_and_undeclared_rows_reach_everything():
    assert r.reaches(None, ["a.txt"]) is True
    assert r.reaches({"family": "x"}, None) is True
    assert r.reaches({"family": "x", "filters": {}}, ["anything/at/all.py"]) is True


def test_paths_filter_admits_only_its_files():
    row = {"family": "ios", "filters": {"pull_request": {"kind": "paths", "patterns": ["ios/**"]}}}
    assert r.reaches(row, ["ios/App/Main.swift"]) is True
    assert r.reaches(row, ["docs/README.md"]) is False
    assert r.reaches(row, ["docs/README.md", "ios/x.swift"]) is True


def test_paths_ignore_filter_skips_only_ignored_files():
    row = {"family": "web", "filters": {"push": {"kind": "paths-ignore", "patterns": ["docs/**"]}}}
    assert r.reaches(row, ["docs/a.md"]) is False
    assert r.reaches(row, ["web/a.ts"]) is True


def test_router_rule_narrows_reach():
    row = {"family": "macos", "filters": {}, "router": {"paths": ["Sources/**"]}}
    assert r.reaches(row, ["Sources/App.swift"]) is True
    assert r.reaches(row, ["web/a.ts"]) is False


def test_other_events_filters_do_not_narrow_a_run():
    # The 2026-11-30 replay bug: AND-ing a push-only filter into a pull_request run "skipped" 726 min of runs
    # GitHub had already admitted by their own pull_request filter.
    row = {"family": "macos", "filters": {"pull_request": {"kind": "paths", "patterns": ["webviews/**"]},
                                          "push": {"kind": "paths", "patterns": [".github/workflows/x.yml"]}},
           "router": {"affects": ["Sources/**"]}}
    assert r.reaches(row, ["webviews/a.ts"], "pull_request") is True
    assert r.reaches(row, ["webviews/a.ts"], "push") is False
    assert r.reaches(row, ["Sources/a.swift"], "workflow_call") is True
    assert r.reaches(row, ["webviews/a.ts"], "workflow_call") is False
    assert r.reaches(row, ["webviews/a.ts"], "merge_group") is True


def test_family_of():
    assert r.family_of("cmux-next-ios-verify-auto.yml") == "ios"
    assert r.family_of("cmux-tui-spec.yml") == "tui"
    assert r.family_of("release-nightly.yml") == "release"
    assert r.family_of("zzz-unnamed.yml") == "other"


def test_reach_cli_reports_families(capsys):
    assert r.main(["reach_map.py", "reach", "docs/README.md"]) == 0
    assert capsys.readouterr().out.strip().startswith("{")
