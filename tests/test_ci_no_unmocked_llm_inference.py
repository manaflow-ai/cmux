#!/usr/bin/env python3
"""No active CI/CD job may call unmocked Anthropic/OpenAI/subrouter2 LLM inference.

Every CI workflow that needs to exercise an agent binary must talk to the local
loopback model stub (tests/fixtures/model-stub), never live Anthropic, OpenAI,
CLAUDE_CODE_OAUTH_TOKEN, CLAUDE_POOL_URL, or sr2-gateway / subrouter2.

Usage: python3 -I tests/test_ci_no_unmocked_llm_inference.py
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# Non-inference administrative workflows explicitly allowed to reference credential names.
ALLOWLIST: dict[tuple[str, str], str] = {
    (
        "coderouter-team-claude-account.yml",
        "add",
    ): "manual admin vault-provisioning workflow (writes team credential to vault; makes no LLM inference calls)",
}

FORBIDDEN = re.compile(
    r"(?:"
    r"\bsecrets\.CLAUDE_CODE_OAUTH_TOKEN\b|"
    r"\bsecrets\.CMUX_JOURNEY_CLAUDE_CODE_OAUTH_TOKEN\b|"
    r"\bsecrets\.CLAUDE_POOL_URL\b|"
    r"\bsecrets\.ANTHROPIC_API_KEY\b|"
    r"\bsecrets\.CODEX_AUTH_JSON\b|"
    r"\bsecrets\.OPENAI_API_KEY\b|"
    r"\bsr2-gateway\b|"
    r"100\.120\.48\.119:4016|"
    r"100\.89\.225\.106:31415|"
    r"anthropics/claude-code-action"
    r")"
)


def parse_jobs(text: str) -> dict[str, tuple[str | None, str]]:
    """Return {job_id: (if_expr, job_body_text)} for top-level jobs in a workflow file."""
    lines = text.splitlines()
    jobs: dict[str, tuple[str | None, str]] = {}
    in_jobs = False
    cur_job: str | None = None
    cur_lines: list[str] = []

    def flush() -> None:
        nonlocal cur_job, cur_lines
        if cur_job is None:
            return
        if_expr: str | None = None
        for ln in cur_lines:
            m = re.match(r"^    if:\s*(.+?)\s*$", ln)
            if m:
                val = m.group(1)
                val = re.sub(r"\s+#.*$", "", val).strip()
                if_expr = val
                break
        jobs[cur_job] = (if_expr, "\n".join(cur_lines))
        cur_job = None
        cur_lines = []

    for ln in lines:
        if not in_jobs:
            if re.match(r"^jobs:\s*(?:#.*)?$", ln):
                in_jobs = True
            continue
        if ln and not ln[0].isspace() and not ln.startswith("#"):
            flush()
            break
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", ln)
        if m:
            flush()
            cur_job = m.group(1)
            cur_lines = []
            continue
        if cur_job is not None:
            cur_lines.append(ln)
    flush()
    return jobs


class NoUnmockedLlmInferenceTests(unittest.TestCase):
    def test_no_active_workflow_job_references_live_llm_credentials_or_gateway(self) -> None:
        violations: list[str] = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            jobs = parse_jobs(path.read_text(encoding="utf-8"))
            for job_id, (if_expr, body) in jobs.items():
                if if_expr in {"false", "${{ github.repository == '__disabled_no_unmocked_llm_inference__' }}"}:
                    continue
                if (path.name, job_id) in ALLOWLIST:
                    continue
                hits = sorted(set(FORBIDDEN.findall(body)))
                if hits:
                    violations.append(f"{path.name}:{job_id} references {', '.join(hits)}")
        self.assertEqual(
            violations,
            [],
            "Active CI jobs must not make unmocked LLM/Anthropic inference calls "
            "(migrate to tests/fixtures/model-stub or gate the job with `if: ${{ github.repository == '__disabled_no_unmocked_llm_inference__' }}`):\n  "
            + "\n  ".join(violations),
        )


if __name__ == "__main__":
    unittest.main()
