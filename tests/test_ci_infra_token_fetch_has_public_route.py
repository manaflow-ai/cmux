"""Ratchet: no step fetches cmux-infra with CI_INFRA_READ_TOKEN alone.

CI_INFRA_READ_TOKEN is a 1 h App token the key home pushes, so a job that starts late in its run reads it expired
(run 48409134344: "could not read Username for 'https://github.com'", then "could not resolve cmux-infra
refs/heads/ci-stable"). Every step under .github that hands that token to a cmux-infra fetch (git, curl, an overlay
script) must also carry the credential-free route, cmux's public refs/heads/ci-infra/stable (cmux-infra
publish_stable.py), with a ::warning:: naming why it took it. This scans every workflow and action, anchors and
aliases resolved, so a new token-only fetch (a new workflow, a generated reusable job, a compact curl step) fails
here. Pattern page: cmuxterm-hq docs/handbook/pre-minted-token-expires-before-a-late-job.md.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
try:
    import yaml
except ImportError:  # pragma: no cover
    yaml = None

PUBLIC = "refs/heads/ci-infra/stable"
FETCH_WORDS = ("cmux-infra",)


def steps(node):
    """Every mapping with a run: key, anywhere in the document."""
    if isinstance(node, dict):
        if isinstance(node.get("run"), str):
            yield node
        for v in node.values():
            yield from steps(v)
    elif isinstance(node, list):
        for v in node:
            yield from steps(v)


def token_only(step: dict) -> bool:
    env = step.get("env") or {}
    has_token = any("CI_INFRA_READ_TOKEN" in str(v) for v in env.values()) or "CI_INFRA_READ_TOKEN" in step["run"] and "secrets." in step["run"]
    run = step["run"]
    fetches = any(w in run for w in FETCH_WORDS) and any(c in run for c in ("git ", "curl ", "fetch", "ls-remote"))
    return has_token and fetches and not (PUBLIC in run and "::warning::" in run)


def offenders(root: Path) -> list[str]:
    out = []
    for path in sorted(list((root / ".github").rglob("*.yml")) + list((root / ".github").rglob("*.yaml"))):
        text = path.read_text(encoding="utf-8")
        if "CI_INFRA_READ_TOKEN" not in text:
            continue
        doc = yaml.safe_load(text)
        seen = set()
        for s in steps(doc):
            if id(s) in seen:
                continue
            seen.add(id(s))
            if token_only(s):
                out.append(f"{path.relative_to(root)}: step {s.get('name', '?')!r}")
    return out


@unittest.skipIf(yaml is None, "PyYAML missing")
class NoTokenOnlyCmuxInfraFetch(unittest.TestCase):
    def test_every_token_fetch_has_the_public_route(self):
        bad = offenders(ROOT)
        self.assertEqual(bad, [], "these steps fetch cmux-infra with CI_INFRA_READ_TOKEN alone; a late job's expired "
                         f"token fails them: give them cmux's public {PUBLIC} with a ::warning:: (see nightly.yml "
                         "&ci-infra-scripts public_route)")

    def test_the_scan_sees_nightly(self):
        # The ratchet is live: the scan finds nightly's overlay steps. They hold no CI_INFRA_READ_TOKEN at all now
        # (test_supplychain_security: a dispatchable job with an external credential needs an environment) and read
        # cmux's public ci-infra/stable; a token handed back to one must keep that route.
        doc = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))
        overlay = [s for s in steps(doc) if str(s.get("name", "")).startswith("Run cmux-infra's CI scripts at ci-stable")]
        self.assertTrue(overlay)
        self.assertFalse([s for s in overlay if "CI_INFRA_READ_TOKEN" in str(s.get("env") or {})])
        self.assertTrue(all(PUBLIC in s["run"] for s in overlay))
        self.assertFalse(any(token_only({**s, "env": {**(s.get("env") or {}), "CI_INFRA_TOKEN": "${{ secrets.CI_INFRA_READ_TOKEN }}"}})
                             for s in overlay))

    def test_flags_a_token_only_fetch(self):
        # The pre-fix nightly body and Pass A's token-only reusable fetch both read red.
        for run in ('git ls-remote "https://github.com/manaflow-ai/cmux-infra.git" "$ref" || fail "could not resolve"',
                    'git remote add origin https://github.com/manaflow-ai/cmux-infra.git\ngit fetch -q origin "$ref" '
                    '|| echo "::error::cmux-infra $ref fetch failed"',
                    'curl -fsSL -H "Authorization: Bearer $CI_INFRA_TOKEN" '
                    'https://raw.githubusercontent.com/manaflow-ai/cmux-infra/$ref/cmux/ci_infra_overlay.sh | bash'):
            step = {"name": "x", "env": {"CI_INFRA_TOKEN": "${{ secrets.CI_INFRA_READ_TOKEN }}"}, "run": run}
            self.assertTrue(token_only(step), run)
        ok = {"env": {"CI_INFRA_TOKEN": "${{ secrets.CI_INFRA_READ_TOKEN }}"},
              "run": 'git fetch -q origin "$ref" || { echo "::warning::refused"; git fetch origin ' + PUBLIC + "; }"}
        self.assertFalse(token_only(ok))


if __name__ == "__main__":
    unittest.main()
