#!/usr/bin/env python3
"""A job that can land on an owned Mac mini calls no sudo.

An owned mini's runner user has no passwordless sudo: `sudo` there asks for a password and fails (`sudo -n`
fails at once). relay-tls.yml's system-keychain job read the macos_15 pool, which a picker can point at an owned
label, and went red at `sudo xcode-select` before any test ran (jobs 139913440688 and 139893245346 on
glaeda-std-xcode-26.6). A job that needs root (a System keychain trust root, a new macOS user) needs a one-job
machine anyway, so it names a literal ephemeral label and marks its runs-on line `ephemeral-required`; a job that
only needs another Xcode sets DEVELOPER_DIR instead of `sudo xcode-select`.

A job can reach an owned Mac when its runs-on names an owned Mac label or a variable or pool that can hold one
(OWNED_MAC_ROUTE). Two ratchets, each with an exact count and why: ALLOWED for `sudo` in such a job's own `run`
text, SCRIPTS for `sudo` in a repository file such a step runs by path (`python3 tests/x.py`, `./scripts/y.sh`),
counted once per file. Each fails on an entry missing, a count above its entry (a new call) and a count below it
(lower the entry, so the lists only shrink). A script that calls a script is not followed. A runs-on that only a picker job's output decides (`needs.X.outputs.Y`,
`matrix.runner`) is not read here.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
# Owned Mac labels and every variable or pool that can name one: the cmux-mac label, glaeda's labels, the overflow
# and per-image Mac variables, and the macOS RUNNER_POOLS pools, which a picker may point at an owned label.
OWNED_MAC_ROUTE = re.compile(r"'cmux-mac'|'glaeda-|'mac-trusted-signing'|vars\.CI_OVERFLOW_MAC\b|vars\.MACOS_RUNNER\w*|RUNNER_POOLS\)\.macos\w*")
SUDO = re.compile(r"(?<![\w./-])sudo(?![\w-])")
# A repository file a step runs by path: `python3 tests/x.py`, `bash scripts/y.sh`, `./scripts/z.sh`.
RUN_PATH = re.compile(r"(?<![\w./$-])(?:\./)?((?:scripts|tests|tools|Native|cmux-tui|webviews)/[\w./-]+\.(?:py|sh|ts|js|mjs|rb))\b")

ALLOWED: dict[tuple[str, str], tuple[int, str]] = {
    ("cmux-tui-build-package.yml", "build"): (
        6, "safe: the disk cleanup and swap step runs only on GitHub-hosted Linux, verified below"),
    ("cmux-tui-artifacts.yml", "macos-cross-runtime-x86_64"): (
        1, "safe: `sudo -n` installs Rosetta only when x86_64 code cannot run, which an owned mini never hits"),
    ("macos-cross-parity.yml", "runtime-x86_64"): (
        1, "safe: `sudo -n` installs Rosetta only when x86_64 code cannot run, which an owned mini never hits"),
    ("ios-streamed-validate.yml", "validate"): (
        4, "safe: every sudo mkdir/ln falls back to the same call without sudo"),
    ("screen-share-remote-commands-timing.yml", "viewer"): (
        1, "safe: the Accessibility TCC grant is `sudo -n sqlite3 ... || echo ::warning::` in a continue-on-error "
        "step; the AX driver checks AXIsProcessTrusted and stops with a clear reason if the grant did not take"),
}

SCRIPTS: dict[str, tuple[int, str]] = {
    "scripts/ci/apt-ensure.sh": (
        4, "safe: checks dpkg-query first and only uses non-interactive sudo -n after a successful privilege probe; "
        "the other mentions are command -v and an error message"),
    "scripts/ci/nightly-steps/prepare-verify-binary-architectures.sh": (1, "safe: apt-get only when RUNNER_OS is Linux"),
    "scripts/select-ci-xcode.sh": (
        3, "safe: `sudo -n xcode-select` only after DEVELOPER_DIR is set and plain xcode-select failed; warns and goes on"),
    "scripts/install-zig-ci.sh": (
        16, "safe: every call is `sudo -n` (never prompts); install_zig_with_sudo runs only after `sudo -n true` and the "
        "install's own first write, `sudo -n mkdir`, both pass; otherwise installs job-locally"),
    "scripts/ci/cmux_next_pair_e2e.py": (
        4, "safe: one call, pf()'s `sudo -n /sbin/pfctl` for #64112's flaps rig (the other three are its docstrings "
        "and NOT RUN text); it never prompts, and a failed `pfctl -s info` records the flaps leg NOT RUN and returns"),
    "scripts/cmux-next/cloud-github-main-path.py": (3, "safe: names GitHub's sudo page, runs no sudo"),
    "tests/test_ci_signing_keychain_is_deleted_before_bundle_code.py": (2, "safe: sudo in test data, runs none"),
    "scripts/cmux-next/bench_memory.py": (
        6, "safe: FsUsage only; every call is `sudo -n`, run only after `sudo -n -l /usr/bin/fs_usage` passes, else "
        "the idle window records `traced: False` with its reason (one docstring names it)"),
    "scripts/ci/frame-pacing/console-session.sh": (
        6, "safe: hops to the console user only when `sudo -n -l launchctl` passes, else warns"),
    "scripts/ci/cmux_next_pair_e2e.py": (
        4, "safe: one `sudo -n /sbin/pfctl` call (pf()), never prompts; its failure records the flap leg as NOT RUN, "
        "never a pass; the other three are its docstrings and the NOT RUN note (#64112)"),
    "scripts/ci/macos-tailnet-keep-dns.sh": (
        4, "safe: reached only when tailscale/github-action already set the tailnet resolver with its own sudo "
        "networksetup on this job, so the job has root there; with no 100.100.100.100 service it runs no sudo (#73868)"),
    "scripts/ci/cmux_next_pair_e2e.py": (
        4, "safe: one `sudo -n pfctl` call (pf(), the rest name it in text) for the flaps rig; when it fails the rig "
        "is NOT RUN, never a prompt, a hang or a pass (#64112)"),
}

# auto-journey.yml is retired (its v1 Auto store went with Cloud v1, cmux#76577): this entry holds only while cmux
# still has the workflow, so the cmux deletion and this repository's pin land in either order. Drop it once cmux's
# feat-cmux-next has no .github/workflows/auto-journey.yml.
if (WORKFLOWS / "auto-journey.yml").is_file():
    SCRIPTS["scripts/cmux-next/auto-journey.ts"] = (
        1, "safe: `sudo -n journalctl` on the guest VM, falling back to log files")


def scripts_run_by(text: str) -> list[Path]:
    found = []
    for match in RUN_PATH.finditer(text):
        path = ROOT / match.group(1)
        if path.is_file() and path not in found:
            found.append(path)
    return found


def sudo_count(text: str) -> int:
    return sum(len(SUDO.findall(line)) for line in text.splitlines() if not line.lstrip().startswith("#"))


def reaches_owned_mac(job: dict) -> bool:
    """Any matrix cell of the job's runs-on (workflow_jobs.runs_on_cells) reads a Mac pool. A matrix nothing resolves
    counts as reaching one, so its sudo is counted rather than skipped."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None:
        return True
    return any(OWNED_MAC_ROUTE.search(cell) for cell in cells)


def job_sudo_count(job: dict) -> int:
    return sum(sudo_count(step.get("run") or "") for step in job.get("steps") or [])


def job_script_sudo(job: dict) -> dict[str, int]:
    found = {}
    for step in job.get("steps") or []:
        for path in scripts_run_by(step.get("run") or ""):
            count = sudo_count(path.read_text(encoding="utf-8", errors="replace"))
            if count:
                found[str(path.relative_to(ROOT))] = count
    return found


def owned_mac_sudo() -> tuple[dict[tuple[str, str], int], dict[str, tuple[int, tuple[str, str]]]]:
    inline: dict[tuple[str, str], int] = {}
    scripts: dict[str, tuple[int, tuple[str, str]]] = {}
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = workflow_jobs.document(path)
        for job_id, job in workflow_jobs.jobs(document).items():
            if not isinstance(job, dict) or not reaches_owned_mac(job):
                continue
            count = job_sudo_count(job)
            if count:
                inline[(path.name, job_id)] = count
            for script, script_count in job_script_sudo(job).items():
                scripts.setdefault(script, (script_count, (path.name, job_id)))
    return inline, scripts


def ratchet(found: dict, allowed: dict, name, fix: str) -> list[str]:
    errors = []
    for key, count in sorted(found.items()):
        entry = allowed.get(key)
        if entry is None:
            errors.append(f"{name(key)}: {count} sudo call(s) can run on an owned Mac, where sudo fails: {fix}")
        elif count > entry[0]:
            errors.append(f"{name(key)}: {count} sudo calls, the list says {entry[0]}: a new call ({fix})")
        elif count < entry[0]:
            errors.append(f"{name(key)}: {count} sudo calls, the list says {entry[0]}: lower the entry")
    for key in sorted(set(allowed) - set(found)):
        errors.append(f"{name(key)}: entry matches nothing: remove it")
    for key, (_, reason) in allowed.items():
        if not reason.startswith(("safe: ", "debt: ")):
            errors.append(f"{name(key)}: entry needs a `safe: ` or `debt: ` reason")
    return errors


def still_there(allowed: dict, workflows: Path = WORKFLOWS) -> dict:
    """The entries whose workflow file exists. cmux deletes a workflow in one repository and this list names it in
    another, so an entry of a deleted file is no error; one of a file still there must match."""
    return {key: entry for key, entry in allowed.items() if (workflows / key[0]).exists()}


class OwnedMacJobsNoSudo(unittest.TestCase):
    def test_no_new_sudo_on_a_job_that_can_reach_an_owned_mac(self) -> None:
        inline, scripts = owned_mac_sudo()
        fix = ("name a literal one-job label with `# ephemeral-required: why`, set DEVELOPER_DIR instead of"
               " `sudo xcode-select`, or fall back when `sudo -n` fails")
        errors = ratchet(inline, still_there(ALLOWED), lambda key: f"{key[0]} {key[1]}", fix)
        errors += ratchet({script: count for script, (count, _) in scripts.items()}, SCRIPTS,
                          lambda script: f"{script} (run by {' '.join(scripts.get(script, (0, ('-', '-')))[1])})", fix)
        self.assertEqual(errors, [], "\n".join(errors))

    def test_only_a_deleted_workflows_entry_may_match_nothing(self) -> None:
        allowed = {("relay-tls.yml", "no-such-job"): (1, "safe: a test"), ("gone.yml", "a"): (1, "safe: a test")}
        self.assertEqual(ratchet({}, still_there(allowed), lambda key: " ".join(key), ""),
                         ["relay-tls.yml no-such-job: entry matches nothing: remove it"])
        self.assertEqual(len(ratchet({("gone.yml", "a"): 1}, still_there(allowed), lambda key: " ".join(key), "")), 2,
                         "a sudo call is never allowed by an entry whose file is gone")

    def test_relay_tls_system_keychain_is_counted_when_it_reads_a_mac_pool(self) -> None:
        # The job that went red: its runs-on back on the pool must fail this test (the script it runs calls sudo too).
        document = workflow_jobs.document(WORKFLOWS / "relay-tls.yml")
        job = workflow_jobs.copy_job(workflow_jobs.jobs(document)["system-keychain"])
        self.assertFalse(reaches_owned_mac(job), "system-keychain must name a one-job Mac label")
        job["runs-on"] = "${{ fromJSON(vars.RUNNER_POOLS).macos_15 }}"
        self.assertTrue(reaches_owned_mac(job))
        self.assertIn("tests/relay_tls/system_keychain.py", job_script_sudo(job),
                      "the keychain script's `sudo -n security` calls must count")
        self.assertNotIn("tests/relay_tls/system_keychain.py", SCRIPTS)
        job["steps"] = [{"run": "sudo xcode-select -s /Applications/Xcode_16.2.app"}]
        self.assertEqual(job_sudo_count(job), 1)

    def test_tui_package_sudo_remains_github_hosted_linux_only(self) -> None:
        document = workflow_jobs.document(WORKFLOWS / "cmux-tui-build-package.yml")
        job = workflow_jobs.jobs(document)["build"]
        candidates = [step for step in job.get("steps") or [] if sudo_count(step.get("run") or "")]
        self.assertEqual(len(candidates), 1)
        self.assertEqual(candidates[0].get("if"),
                         "${{ (runner.os == 'Linux' && runner.environment == 'github-hosted') "
                         "&& steps.stored.outputs.hit != 'true' }}")
        self.assertEqual(sudo_count(candidates[0]["run"]), 6)

    def test_apt_ensure_sudo_remains_noninteractive(self) -> None:
        path = ROOT / "scripts/ci/apt-ensure.sh"
        sudo_lines = [line.strip() for line in path.read_text(encoding="utf-8").splitlines()
                      if sudo_count(line)]
        self.assertEqual(sudo_lines, [
            "elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then",
            "as_root=(sudo -n)",
            'fail "${missing[*]} and $(id -un) has no passwordless sudo to install them; provision them on that machine (apt-get install -y ${missing[*]})"',
        ])

    def test_nightly_architecture_apt_is_linux_only(self) -> None:
        # Exception for the single distro-specific install; never exempt the whole script or job.
        path = ROOT / "scripts/ci/nightly-steps/prepare-verify-binary-architectures.sh"
        sudo_lines = [line.strip() for line in path.read_text(encoding="utf-8").splitlines()
                      if sudo_count(line)]
        self.assertEqual(sudo_lines, [
            'command -v file >/dev/null || { [ "$RUNNER_OS" = Linux ] && sudo apt-get install -y -qq file >/dev/null; } || true'
        ])

    def test_route_patterns(self) -> None:
        for runs_on in ("${{ vars.CI_OVERFLOW_MAC || 'cmux-mac' }}", "${{ fromJSON(vars.RUNNER_POOLS).macos_26 }}",
                        "${{ vars.MACOS_RUNNER_15 }}", "glaeda-std-xcode-26.6".join("''"),
                        "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'mac-trusted-signing' }}"):
            self.assertTrue(reaches_owned_mac({"runs-on": runs_on}), runs_on)
        for runs_on in ("${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'blacksmith-6vcpu-macos-15' }}",
                        "${{ fromJSON(vars.RUNNER_POOLS).linux_4 }}"):
            self.assertFalse(reaches_owned_mac({"runs-on": runs_on}), runs_on)
        self.assertEqual(sudo_count("sudo -n a\n# sudo b\nsudoers\nvisudo\n/usr/bin/sudo c"), 1)


if __name__ == "__main__":
    unittest.main()
