"""Fast workflow graph checks used by the nightly-sim PR gate."""

from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import sim  # noqa: E402


def rules(workflow):
    return [finding["rule"] for finding in sim.graph_findings(workflow, ROOT)]


def test_routes_and_dependencies_pass():
    workflow = {
        "on": {"push": {}, "pull_request": {"types": ["opened"]}},
        "jobs": {
            "build": {"runs-on": "ubuntu-latest", "steps": [{"run": "echo ok"}]},
            "test": {"needs": "build", "runs-on": "ubuntu-latest", "steps": [{"run": "echo ok"}]},
        },
    }
    assert rules(workflow) == []


def test_cycle_is_reported():
    workflow = {"on": "push", "jobs": {
        "a": {"needs": "b", "steps": [{"run": "echo a"}]},
        "b": {"needs": "a", "steps": [{"run": "echo b"}]},
    }}
    assert "needs-cycle" in rules(workflow)


def test_concurrent_explicit_resource_is_reported():
    workflow = {"on": "push", "jobs": {
        "a": {"steps": [{"run": "flock /tmp/shared-ci.lock echo a"}]},
        "b": {"steps": [{"run": "flock /tmp/shared-ci.lock echo b"}]},
    }}
    assert "concurrent-resource" in rules(workflow)


def test_all_false_route_is_reported():
    workflow = {"on": {"push": {}}, "jobs": {"never": {"if": "false", "steps": []}}}
    assert "route-empty" in rules(workflow)


if __name__ == "__main__":
    for name, test in sorted(globals().items()):
        if name.startswith("test_"):
            test()
            print("pass", name)
