"""Keep the release-candidate signing path free of duplicate cold helper steps."""

from __future__ import annotations

import hashlib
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

    def test_every_release_linux_control_plane_job_uses_deploy_pool_on_attempt_1(self):
        """Replay RC5 (run 49842864768): tiny release control-plane Linux jobs must not queue
        behind shared cmux-linux backlogs on attempt 1 when CI_OVERFLOW_LINUX is unset."""
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        secretless_jobs = ("refuse-release-ref", "resolve-release-ghostty-cli-helper", "resolve-variants")
        owned_only_jobs = ("pick-sign-runner", "resolve-release-cmux-tui-client", "publish-release")
        base_ctx = {
            "github.repository_owner": "manaflow-ai",
            "github.repository": "manaflow-ai/cmux",
            "github.repository_id": "1144115288",
            "github.event_name": "workflow_dispatch",
            "github.ref": "refs/heads/rc/v2.0.0-rc5",
            "github.run_attempt": 1,
            "vars.CI_OVERFLOW_LINUX": "",
        }
        overflow_ctx = {**base_ctx, "vars.CI_OVERFLOW_LINUX": "blacksmith-4vcpu-ubuntu-2404"}
        fork_ctx = {**overflow_ctx, "github.repository_owner": "fork", "github.repository": "fork/cmux"}

        linux_jobs = {
            name for name, job in jobs.items()
            if isinstance(job, dict) and "cmux-linux" in str(job.get("runs-on") or "")
        }
        self.assertEqual(linux_jobs, set(secretless_jobs) | set(owned_only_jobs))

        for name in secretless_jobs:
            with self.subTest(job=name):
                label = jobs[name]["runs-on"]
                self.assertEqual(evaluate(label, base_ctx), "cmux-need-secret-deploy")
                self.assertEqual(evaluate(label, overflow_ctx), "cmux-need-secret-deploy")
                self.assertEqual(evaluate(label, {**base_ctx, "github.run_attempt": 2}), "cmux-linux")
                self.assertEqual(evaluate(label, {**overflow_ctx, "github.run_attempt": 2}), "blacksmith-4vcpu-ubuntu-2404")
                self.assertEqual(evaluate(label, {**base_ctx, "github.repository_id": "12345"}), "cmux-linux")
                self.assertEqual(evaluate(label, {**overflow_ctx, "github.repository_id": "12345"}), "blacksmith-4vcpu-ubuntu-2404")
                self.assertEqual(evaluate(label, fork_ctx), "ubuntu-24.04")

        for name in owned_only_jobs:
            with self.subTest(job=name):
                label = jobs[name]["runs-on"]
                self.assertEqual(evaluate(label, base_ctx), "cmux-need-secret-deploy")
                self.assertEqual(evaluate(label, overflow_ctx), "cmux-need-secret-deploy")
                self.assertEqual(evaluate(label, {**overflow_ctx, "github.run_attempt": 2}), "cmux-linux")
                self.assertEqual(evaluate(label, {**overflow_ctx, "github.repository_id": "12345"}), "cmux-linux")
                self.assertEqual(evaluate(label, fork_ctx), "ubuntu-24.04")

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

    def test_release_packaging_admission(self):
        workflow = yaml.safe_load(WORKFLOW.read_text())
        jobs = workflow["jobs"]
        steps = jobs["build-sign-notarize"]["steps"]
        self.assertEqual(steps, jobs["build-sign-notarize-blacksmith"]["steps"])
        names = [step.get("name") for step in steps]
        step = steps[names.index("Install build deps (release packaging)")]
        self.assertLess(names.index(step["name"]), names.index("Save compiled unsigned release checkpoint"))
        self.assertLess(names.index("Select Xcode"), names.index("Set up Node"))
        self.assertLess(names.index("Set up Node"), names.index(step["name"]))
        self.assertLess(names.index(step["name"]), names.index("Install build deps"))
        self.assertEqual(step["if"], "(steps.checkpoint.outputs.restored != 'true' || steps.checkpoint.outputs.pending == 'app') && "
                                     "(steps.guard_release_assets.outputs.skip_all != 'true')")
        self.assertLessEqual(step["timeout-minutes"], 6)
        version = workflow["env"]["CREATE_DMG_VERSION"]
        node_version = "v" + (ROOT / ".node-version-22").read_text().strip()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "tools"
            tools.mkdir()
            store = root / "store/create-dmg-kit"
            store.mkdir(parents=True)
            fake = r"""
set -eu
case "${0##*/}" in
  node)
    if [ "$1" = --version ]; then echo "$NODE_VERSION"; else cat "$1"; fi ;;
  npm)
    echo "$*" >> "$NPM_CALLS"
    [ "$FAULT" != npm-failed ] || exit 43
    pkg="$npm_config_prefix/lib/node_modules/create-dmg"
    mkdir -p "$pkg"
    echo "$INSTALL_VERSION" > "$pkg/cli.js" ;;
  codesign|xcodebuild) echo "$0 $*" >> "$UNEXPECTED"; exit 99 ;;
  xcrun) [ "$1" = --find ] && [ "$2" != "$FAULT" ] ;;
esac
"""
            for tool in ("node", "npm", "xcrun", "xcodebuild", "codesign", "ditto", "spctl", "hdiutil"):
                (tools / tool).write_text("#!/bin/bash\n" + fake)
                (tools / tool).chmod(0o755)
            env = dict(PATH=f"{tools}:/usr/bin:/bin", RUNNER_TEMP=tmp, CMUX_TOOLCHAIN_STORE=str(store.parent),
                       NODE_VERSION=node_version, CREATE_DMG_VERSION=version, INSTALL_VERSION=version,
                       NPM_CALLS=str(root / "npm.calls"), UNEXPECTED=str(root / "unexpected"),
                       GITHUB_PATH=str(root / "path"), GITHUB_ENV=str(root / "env"))
            for fault, message, installs, code in (
                ("hit", "Verified resident", 0, 0), ("missing", "archive missing", 1, 0),
                ("unconfigured", "no SHA-256 configured", 1, 0), ("tamper", "SHA-256 mismatch", 1, 0),
                ("wrong-kit", "found 0.0.1", 1, 0), ("invalid-pin", "invalid SHA-256", 1, 0),
                ("wrong-node", "Node differs", 1, 0), ("bad-tar", "invalid archive", 1, 0),
                ("wrong-install", "found 0.0.2", 1, 1), ("npm-failed", "pinned npm fallback", 1, 43),
                ("stapler", "Selected Xcode lacks stapler", 0, 1),
                ("notarytool", "Selected Xcode lacks notarytool", 0, 1),
                ("wrong-setup", "Release Node requires", 0, 1),
            ):
                with self.subTest(fault=fault):
                    for path in ("path", "env", "npm.calls"):
                        (root / path).write_text("")
                    cli = root / "npm-global/lib/node_modules/create-dmg/cli.js"
                    cli.parent.mkdir(parents=True, exist_ok=True)
                    cli.write_text("0.0.1" if fault == "wrong-kit" else version)
                    archive = root / "pack.tar.gz"
                    subprocess.run(["bash", "scripts/create-dmg-kit.sh", "pack"], cwd=ROOT, check=True,
                                   env=dict(env, FAULT=fault, CREATE_DMG_KIT=str(archive)), timeout=10)
                    if fault == "bad-tar":
                        archive.write_bytes(b"invalid archive")
                    pin = hashlib.sha256(archive.read_bytes()).hexdigest()
                    if fault in ("missing", "wrong-install", "npm-failed"):
                        pin = "0" * 64
                    elif fault == "invalid-pin":
                        pin = "../other"
                    elif fault == "unconfigured":
                        pin = ""
                    else:
                        archive.replace(store / f"{pin}.tar.gz")
                    if fault == "tamper":
                        (store / f"{pin}.tar.gz").write_bytes(b"broken")
                    if fault == "wrong-node":
                        with (tools / "node").open("a") as out:
                            out.write("\n# different node build\n")
                    result = subprocess.run(
                        ["bash", "-e", "-c", step["run"]], cwd=ROOT, capture_output=True, text=True, timeout=10,
                        env=dict(env, FAULT=fault, RELEASE_CREATE_DMG_KIT_SHA256=pin,
                                 NODE_VERSION="v0" if fault == "wrong-setup" else node_version,
                                 INSTALL_VERSION="0.0.2" if fault == "wrong-install" else version))
                    log = result.stdout + result.stderr
                    self.assertFalse((root / "unexpected").exists(), "packaging invoked codesign or xcodebuild")
                    self.assertEqual(result.returncode, code, log)
                    self.assertIn(message, log)
                    calls = (root / "npm.calls").read_text().splitlines()
                    self.assertEqual(len(calls), installs, log)
                    if installs:
                        self.assertIn(f"install --global create-dmg@{version} ", calls[0])
                    path = (root / "path").read_text().strip()
                    exported = (root / "env").read_text().strip()
                    if code:
                        self.assertEqual((path, exported), ("", ""))
                    else:
                        self.assertTrue(path)
                        self.assertEqual(exported, f"CMUX_RELEASE_DMG_BIN={path}/create-dmg")
                        self.assertEqual(subprocess.check_output([f"{path}/create-dmg", "--version"], env=env,
                                                                 text=True, timeout=5).strip(), version)

    def test_notary_failures_identify_the_phase_before_delivery(self):
        step = next(s for s in _job("build-sign-notarize")["steps"] if s.get("name") == "Notarize app")
        # Run the workflow shell with fake tools. Replace the one absolute tool path too.
        script = step["run"].replace("/usr/bin/codesign ", "codesign ")
        fake = r"""
set -eu
case "${0##*/}:$1" in
  xcrun:--find) [ "$2" != "$FAULT" ] ;;
  xcrun:notarytool)
    app_id=11111111-1111-1111-1111-111111111111
    dmg_id=22222222-2222-2222-2222-222222222222
    if [ "$2" = submit ]; then
      echo "submitted $3" >> submissions
      case "$3" in *.zip) id=$app_id ;; *) id=$dmg_id ;; esac
      if [ "$FAULT:$id" = "transport:$app_id" ]; then echo 'NSURLErrorDomain Code=-1005 fixture-secret' >&2; exit 1; fi
      echo "{\"id\":\"$id\"}"
      exit 0
    fi
    echo "$2 $3" >> polls
    id=$3
    status=Accepted
    case "$FAULT:$2:$id" in
      lost:wait:*|timeout:wait:$dmg_id) echo 'Error: timed out fixture-secret' >&2; exit 1 ;;
      timeout:info:$dmg_id|pending:*:$app_id) status="In Progress" ;;
      malformed:*:$app_id) echo 'not JSON'; exit 0 ;;
      wrong:*:$app_id) id=$dmg_id ;;
      conflict:*:$app_id) echo '{"id":"11111111-1111-1111-1111-111111111111","status":"Rejected","status":"Accepted"}'; exit 0 ;;
      nonzero:wait:$app_id) echo "{\"id\":\"$id\",\"status\":\"Accepted\"}"; exit 1 ;;
      rejected:*:$dmg_id) status=Invalid ;;
    esac
    echo "{\"id\":\"$id\",\"status\":\"$status\"}" ;;
  ditto:*) touch "${@: -1}" ;;
  codesign-retry.sh:*) echo signed >> signatures ;;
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
            (root / "scripts/ci/timeout.sh").symlink_to(ROOT / "scripts/ci/timeout.sh")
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
                ("shadow", "check create-dmg path", 0), ("stapler", "locate stapler", 0),
                # Run 49676786085 found a 0600 profile only after both Apple waits.
                ("unreadable", "check the app is readable by every user", 0),
                ("transport", "app submission or wait (transport error)", 1),
                ("empty", "create DMG", 1), ("ticket", "validate app ticket", 1), ("timeout", "DMG submission or wait (timeout)", 2),
                ("pending", "app verdict (In Progress)", 1), ("malformed", "parse app verdict", 1),
                ("rejected", "DMG verdict (Invalid)", 2), ("dmg-ticket", "validate DMG ticket", 2),
                ("conflict", "parse app verdict", 1), ("nonzero", "app submission or wait", 1),
                ("wrong", "parse app verdict", 1), ("lost", "", 2),
                ("verify", "verify final DMG", 2), ("", "", 2),
            ):
                with self.subTest(fault=fault):
                    (root / "outputs").write_text("")
                    (root / "signatures").write_text("")
                    (root / "polls").write_text("")
                    (root / "submissions").write_text("")
                    owner_only.chmod(0o600 if fault == "unreadable" else 0o644)
                    variant = "universal" if fault in {"timeout", "verify", "pending"} else "arm64"
                    result = subprocess.run(
                        ["bash", "-e", "-c", script], cwd=root, capture_output=True, text=True, timeout=10,
                        env=dict(PATH=f"{tmp}:/usr/bin:/bin", RUNNER_TEMP=tmp, FAULT=fault, GITHUB_OUTPUT=f"{tmp}/outputs",
                                 APPLE_SIGNING_IDENTITY="fixture",
                                 CMUX_RELEASE_DMG_BIN="elsewhere" if fault == "shadow" else f"{tmp}/create-dmg",
                                 RELEASE_VARIANT=variant),
                    )
                    if fault == "unreadable":
                        self.assertIn("::error::Unreadable signed entry -rw-------", result.stderr)
                        self.assertIn("Contents/embedded.provisionprofile", result.stderr)
                        self.assertEqual(owner_only.stat().st_mode & 0o777, 0o600)
                    self.assertEqual(len((root / "submissions").read_text().splitlines()), submissions, result.stderr)
                    self.assertFalse([d for d in root.glob("cmux-notary.*") if d.is_dir()])
                    self.assertEqual(stale.read_text(), "unrelated")
                    self.assertNotIn("fixture-secret", result.stderr + result.stdout)
                    outputs = dict(line.split("=", 1) for line in (root / "outputs").read_text().splitlines())
                    if fault in {"timeout", "pending"}:
                        kind = "DMG" if fault == "timeout" else "app"
                        self.assertEqual(outputs["pending"], kind)
                        env = dict(PATH=f"{tmp}:/usr/bin:/bin", RUNNER_TEMP=tmp, FAULT="",
                                   APPLE_SIGNING_IDENTITY="fixture", CMUX_RELEASE_DMG_BIN=f"{tmp}/create-dmg",
                                   RELEASE_VARIANT=variant, PENDING_KIND=kind, PENDING_ID=outputs["submission"],
                                   PENDING_DIGEST=outputs["digest"])
                        retry = subprocess.run(["bash", "-e", "-c", script], cwd=root, env=env,
                                               capture_output=True, text=True, timeout=10)
                        self.assertEqual(retry.returncode, 0, retry.stderr)
                        self.assertEqual((root / "signatures").read_text(), "signed\n")
                        self.assertEqual(len((root / "submissions").read_text().splitlines()), 2)
                        self.assertIn("verified cmux-macos.dmg", retry.stdout)
                    else:
                        self.assertEqual(outputs, {})
                    if fault == "lost":
                        self.assertEqual((root / "polls").read_text().count("info "), 2)
                    if phase:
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
