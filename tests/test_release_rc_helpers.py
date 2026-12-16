"""Keep the release-candidate signing path free of duplicate cold helper steps."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

from test_ci_nightly_labels_reserved import evaluate


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"


def _job(name: str) -> dict:
    document = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return document["jobs"][name]


def _overlay_downloads(job: dict) -> list[dict]:
    return [
        step
        for step in job["steps"]
        # .github/actions/ci-infra-lay lays ci-stable scripts/ci in the job itself (RFD 0284)
        if step.get("uses", "") == "./.github/actions/ci-infra-lay"
        and (step.get("with") or {}).get("what", "scripts") == "scripts"
    ]


class ReleaseRcHelpers(unittest.TestCase):
    def test_release_signing_has_one_overlay_download(self):
        """ci-stable scripts/ci is laid once."""
        downloads = _overlay_downloads(_job("build-sign-notarize"))
        self.assertEqual(len(downloads), 1)
        if downloads[0]["uses"].startswith("actions/download-artifact@"):
            self.assertTrue(downloads[0]["with"]["merge-multiple"])
        self.assertEqual(downloads[0]["with"]["path"], "scripts/ci")

    def test_picker_uses_reserved_release_capacity_then_owned_fallback(self):
        picker = _job("pick-sign-runner")
        self.assertEqual(picker["environment"]["name"], "ci-routing-agent")
        self.assertNotIn("needs", picker)
        # Replay the manual RC in run 49676786085 with Linux overflow active.
        context = {
            "github.repository_owner": "manaflow-ai",
            "github.repository": "manaflow-ai/cmux",
            "github.repository_id": "1144115288",
            "github.event_name": "workflow_dispatch",
            "github.ref": "refs/heads/rc/v2.0.0-latest",
            "github.run_attempt": 1,
            "vars.CI_OVERFLOW_LINUX": "blacksmith-4vcpu-ubuntu-2404",
        }
        self.assertTrue(evaluate(picker["if"], context))
        label = picker["runs-on"]
        self.assertEqual(evaluate(label, context), "cmux-need-secret-deploy")
        self.assertEqual(evaluate(label, {**context, "github.run_attempt": 2}), "cmux-linux")
        self.assertEqual(evaluate(label, {**context, "github.repository_id": "12345"}), "cmux-linux")
        fork = {**context, "github.repository_owner": "fork", "github.repository": "fork/cmux"}
        self.assertEqual(evaluate(label, fork), "ubuntu-24.04")
        self.assertFalse(evaluate(picker["if"], {**context, "github.ref": "refs/heads/topic"}))

    def test_release_has_independent_rc_helpers(self):
        """The signing job keeps its three independent preparation helpers in parallel."""
        needs = set(_job("build-sign-notarize")["needs"])
        self.assertTrue(
            {"build-ghostty-cli-helper", "resolve-release-cmux-tui-client", "pick-sign-runner"} <= needs
        )

    def test_embedded_profile_is_readable_by_every_user(self):
        """Run 49676786085: the profile was copied from a 0600 mktemp file, and the shipped-app
        readability check failed after Apple had already notarized the app and the DMG."""
        step = next(s for s in _job("build-sign-notarize")["steps"]
                    if s.get("name") == "Embed release provisioning profile")
        script = step["run"].replace("/usr/libexec/PlistBuddy ", "PlistBuddy ")
        fake = r"""
case "${0##*/}" in
  security) cat "$4" ;;
  PlistBuddy) case "$2" in
    *application-identifier*) echo 7WLXT3NR37.com.cmuxterm.app ;;
    *) echo true ;;
  esac ;;
esac
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            contents = root / "build-universal/Build/Products/Release/cmux.app/Contents"
            contents.mkdir(parents=True)
            for name in ("security", "PlistBuddy"):
                (root / name).write_text("#!/bin/bash\n" + fake)
                (root / name).chmod(0o755)
            # The notary sidecar writers run under umask 077; the profile must not inherit it.
            result = subprocess.run(
                ["bash", "-e", "-c", "umask 077\n" + script], cwd=root, capture_output=True, text=True, timeout=10,
                env=dict(PATH=f"{tmp}:/usr/bin:/bin", TMPDIR=tmp,
                         APPLE_RELEASE_PROVISIONING_PROFILE_BASE64="cHJvZmlsZQ=="),
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            profile = contents / "embedded.provisionprofile"
            self.assertEqual(profile.read_text(), "profile")
            self.assertEqual(profile.stat().st_mode & 0o777, 0o644)

    def test_notary_failures_identify_the_phase_before_delivery(self):
        step = next(s for s in _job("build-sign-notarize")["steps"] if s.get("name") == "Notarize app")
        # Run the workflow shell with fake tools. Replace the one absolute tool path too.
        script = step["run"].replace("/usr/bin/codesign ", "codesign ")
        fake = r"""
set -eu
case "${0##*/}:$1" in
  xcrun:--find) [ "$2" != "$FAULT" ] ;;
  xcrun:notarytool)
    [ "$2" = submit ] || exit 0
    echo "submitted $3" >> submissions
    case "$FAULT:$3" in
      transport:*.zip) echo 'NSURLErrorDomain Code=-1005' >&2; exit 1 ;;
      timeout:*.dmg) echo 'Error: timed out' >&2; exit 1 ;;
      pending:*.zip) echo '{"id":"fixture","status":"In Progress"}' ;;
      malformed:*.zip) echo 'not JSON' ;;
      rejected:*.dmg) echo '{"id":"fixture","status":"Invalid"}' ;;
      *) echo '{"id":"fixture","status":"Accepted"}' ;;
    esac ;;
  xcrun:stapler)
    echo "$2 $3"
    case "$FAULT:$2:$3" in ticket:validate:*.app|dmg-ticket:validate:*.dmg) exit 65 ;; esac ;;
  create-dmg:*) [ "$FAULT" = empty ] || touch "${@: -1}/cmux-test.dmg" ;;
  hdiutil:convert) touch "${@: -1}" ;;
  hdiutil:imageinfo) echo 'Format: ULMO' ;;
  verify-dmg-artifact.sh:*) echo "verified $*"; [ "$FAULT" != verify ] ;;
esac
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/ci/lib").mkdir(parents=True)
            (root / "scripts/ci/lib/notary-auth.sh").write_text(
                'notary_auth_init() { NOTARY_AUTH_ARGS=(--key fixture); }\nnotary_auth_forget() { :; }\n')
            app = root / "build-universal/Build/Products/Release/cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            owner_only = app / "Contents/embedded.provisionprofile"
            owner_only.write_text("profile")
            for name in ("xcrun", "ditto", "spctl", "create-dmg", "hdiutil", "codesign", "scripts/codesign-retry.sh",
                         "scripts/ci/signing-keychain.sh", "scripts/ci/verify-dmg-artifact.sh"):
                (root / name).write_text("#!/bin/bash\n" + fake)
                (root / name).chmod(0o755)
            # A previous variant's image cannot satisfy or confuse this run's packaging.
            stale = root / "cmux-macos-x86_64.dmg"
            stale.write_text("unrelated")
            for fault, phase, submissions in (
                ("stapler", "locate stapler", 0),
                # Run 49676786085 found a 0600 profile only after both Apple waits.
                ("unreadable", "check the app is readable by every user", 0), ("transport", "app submission or wait (transport error)", 1),
                ("empty", "create DMG", 1), ("ticket", "validate app ticket", 1), ("timeout", "DMG submission or wait (timeout)", 2),
                ("pending", "app verdict (In Progress)", 1), ("malformed", "parse app verdict", 1),
                ("rejected", "DMG verdict (Invalid)", 2), ("dmg-ticket", "validate DMG ticket", 2),
                ("verify", "verify final DMG", 2), ("", "", 2),
            ):
                with self.subTest(fault=fault):
                    (root / "submissions").write_text("")
                    owner_only.chmod(0o600 if fault == "unreadable" else 0o644)
                    variant = "universal" if fault in {"timeout", "verify", "pending"} else "arm64"
                    result = subprocess.run(
                        ["bash", "-e", "-c", script], cwd=root, capture_output=True, text=True, timeout=10,
                        env=dict(PATH=f"{tmp}:/usr/bin:/bin", RUNNER_TEMP=tmp, FAULT=fault,
                                 APPLE_SIGNING_IDENTITY="fixture", RELEASE_VARIANT=variant),
                    )
                    self.assertEqual(len((root / "submissions").read_text().splitlines()), submissions, result.stderr)
                    self.assertFalse(list(root.glob("cmux-notary.*")))
                    self.assertEqual(stale.read_text(), "unrelated")
                    if fault:
                        self.assertNotEqual(result.returncode, 0)
                        if fault in {"ticket", "dmg-ticket"}:
                            self.assertEqual(result.returncode, 65)
                        if fault != "verify":
                            self.assertNotIn("verified ", result.stdout)
                        self.assertIn(f"::error::Release {variant} failed during {phase}", result.stderr)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn("validate cmux-macos-arm64.dmg", result.stdout)
                        self.assertIn("verified cmux-macos-arm64.dmg stable --require-stapled-app", result.stdout)


if __name__ == "__main__":
    unittest.main()
