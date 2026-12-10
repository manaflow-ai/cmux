"""The classic nightly keeps independent work off the merge-to-publish path."""

from pathlib import Path
import json
import subprocess


ROOT = Path(__file__).resolve().parents[1]


def nightly_jobs():
    script = 'require "yaml"; require "json"; puts JSON.generate(YAML.load_file(ARGV[0])["jobs"])'
    output = subprocess.run(
        ["ruby", "-e", script, ROOT / ".github/workflows/nightly.yml"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return json.loads(output)


def needs(job):
    value = job.get("needs", [])
    return [value] if isinstance(value, str) else value


def test_runner_checks_overlap_the_app_build():
    jobs = nightly_jobs()

    assert needs(jobs["pick-classic-sign-runner"]) == ["decide"]
    assert needs(jobs["pick-classic-prepare-runner"]) == ["decide"]


def test_publish_path_keeps_dependencies_whose_outputs_it_reads():
    jobs = nightly_jobs()

    # GitHub exposes outputs only for direct needs. These apparently transitive
    # edges are therefore data dependencies, not removable ordering edges.
    assert needs(jobs["build-sign-notarize-nightly"]) == [
        "decide",
        "build-nightly-app",
        "prepare-nightly-variant",
        "pick-classic-sign-runner",
    ]
    assert needs(jobs["publish-nightly"]) == [
        "decide",
        "build-nightly-app",
        "build-sign-notarize-nightly",
        "verify-signed-nightly",
    ]
