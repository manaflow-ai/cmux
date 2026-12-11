"""nightly-sim lint: script-before-checkout (inline-25 exited 127 on a self-hosted signer)."""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import lint  # noqa: E402

SKIP = "runner.environment != 'self-hosted'"
WARM = "runner.environment == 'self-hosted'"


def wf(*steps):
    return {"jobs": {"j": {"runs-on": "x", "steps": list(steps)}}}


def rules(w):
    return [f["rule"] for f in lint.lint(w, ROOT, None)]


def test_bare_script_before_the_warm_checkout_is_flagged():
    w = wf({"name": "Checkout build ref", "if": SKIP, "uses": "actions/checkout@v6"},
           {"name": "Adopt", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"},
           {"name": "Checkout build ref (warm)", "if": WARM, "run": "bash .publish-tooling/scripts/ci/x.sh"})
    assert "script-before-checkout" in rules(w)


def test_publish_tooling_path_and_guard_pass():
    w = wf({"name": "Checkout build ref", "if": SKIP, "uses": "actions/checkout@v6"},
           {"name": "A", "run": "bash .publish-tooling/scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"},
           {"name": "B", "run": "if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh; fi"})
    assert "script-before-checkout" not in rules(w)


def test_after_the_warm_checkout_passes():
    w = wf({"name": "Checkout build ref", "if": SKIP, "uses": "actions/checkout@v6"},
           {"name": "Checkout build ref (warm)", "if": WARM, "run": "bash .publish-tooling/scripts/ci/x.sh"},
           {"name": "Build", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"})
    assert "script-before-checkout" not in rules(w)


def test_unconditional_checkout_passes():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6"},
           {"name": "Build", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"})
    assert "script-before-checkout" not in rules(w)


def test_nightly_yml_is_clean():
    import yaml
    w = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
    bad = [f for f in lint.lint(w, ROOT, None) if f["rule"] == "script-before-checkout"]
    assert not bad, bad


if __name__ == "__main__":
    for _n, _f in sorted(globals().items()):
        if _n.startswith("test_"):
            _f()
            print("pass", _n)
