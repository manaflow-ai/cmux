#!/usr/bin/env python3
"""A job on a cmux-need-secret runner runs no Docker, in its steps or in a script they call.

The owned runners that take cmux-need-secret sit beside the box's secrets, so their
runner users hold no docker group on purpose: docker is root (cmuxterm-hq docs/handbook/ci-runner-user-on-a-secrets-host.md,
"a CI runner user gets no sudo, no docker group"). A job there that calls docker fails "permission denied while trying
to connect to the docker API": base autofix run 48236722929 (7f35bf1f) pulled the Swift 6.2 image in
scripts/cmux-next/base-autofix-repair.sh and left feat-cmux-next red. Tools come from the host instead
(scripts/ci/ensure-swift.sh for Swift).
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
NEED_SECRET = re.compile(r"(?<![\w-])cmux-need-secret(?![\w-])")
DOCKER = re.compile(r"(?m)^[^#\n]*\b(?:docker|podman) (?:run|pull|build|buildx|compose|exec|create|load|image|login)\b")
SCRIPT = re.compile(r"\bscripts/[\w./-]+\.(?:sh|py)\b")


def docker_users() -> list[str]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = _safe_load_yaml(path.read_text(encoding="utf-8")) or {}
        for name, job in (document.get("jobs") or {}).items():
            if not isinstance(job, dict) or not NEED_SECRET.search(yaml.safe_dump(job.get("runs-on", ""))):
                continue
            key = f"{path.name}#{name}"
            if job.get("container") or job.get("services"):
                found.append(f"{key}: a job container or service")
            for step in job.get("steps") or []:
                text = "\n".join(str(v) for v in (step.get("run"), *(step.get("env") or {}).values()) if v)
                if DOCKER.search(text):
                    found.append(f"{key}: step {step.get('name', '?')!r} calls docker")
                for script in sorted(set(SCRIPT.findall(text))):
                    file = ROOT / script
                    if file.is_file() and DOCKER.search(file.read_text(encoding="utf-8", errors="replace")):
                        found.append(f"{key}: {script} calls docker")
    return found


class NeedSecretRunsNoDocker(unittest.TestCase):
    def test_no_need_secret_job_calls_docker(self) -> None:
        self.assertEqual(docker_users(), [],
                         "cmux-need-secret runners hold no docker group (docker is root beside the box's secrets): take "
                         "the tool from the host (scripts/ci/ensure-swift.sh), or run the job where Docker is no secret's neighbour")

    def test_the_pattern_sees_a_pull_and_skips_a_comment(self) -> None:
        self.assertTrue(DOCKER.search('  timeout 300 docker pull -q "$image"'))
        self.assertFalse(DOCKER.search("# docker pull is not used here"))


if __name__ == "__main__":
    unittest.main()
