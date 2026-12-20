#!/usr/bin/env python3
"""scripts/ci/release-signer: install.sh only puts the expected binary in place,
and notarize-dmg.sh signs with the matching Developer ID certificate, keeps every
key off command lines, and refuses a signature that is not the expected one.

A fake signer records its argv and environment. openssl is the real one: the
test makes a throwaway "Developer ID Application" certificate and PKCS#12.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import base64
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INSTALL = ROOT / "scripts/ci/release-signer/install.sh"
NOTARIZE_DMG = ROOT / "scripts/ci/release-signer/notarize-dmg.sh"
SUBMIT_APP = ROOT / "scripts/ci/release-signer/submit-app.sh"
WAIT_APP = ROOT / "scripts/ci/release-signer/wait-app-notary.sh"
SUBMISSION = "965c103d-b321-45bf-bacc-aac02dd2e648"
BUILD = ROOT / "scripts/ci/release-signer/build.sh"
PASSWORD = "throwaway-p12-password-41c7"
CN = "Developer ID Application: Example Corp (7WLXT3NR37)"

FAKE_SIGNER = r'''#!/usr/bin/env python3
# A stand-in signer that checks what the real one would need: a PEM whose key
# is the certificate's, a P8 that parses, a signature before a staple.
import json, os, stat, subprocess, sys
argv = sys.argv[1:]
def opt(name):
    return argv[argv.index(name) + 1]
def ssl(*args, stdin=None):
    return subprocess.run(["openssl", *args], input=stdin, capture_output=True, check=True).stdout
record = {"argv": argv, "config_env": sorted(k for k in os.environ if k.startswith("RCODESIGN_")),
          "secret_env": sorted(k for k in ("APPLE_CERTIFICATE_PASSWORD", "APPLE_CERTIFICATE_BASE64", "ASC_API_KEY_P8_BASE64") if k in os.environ)}
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps(record) + "\n")
if record["config_env"]:
    sys.exit("configuration file error: UnknownField")
cmd = argv[0]
if cmd == "--version":
    print("rcodesign 0.29.0")
elif cmd == "sign":
    pem = opt("--pem-file")
    assert stat.S_IMODE(os.stat(pem).st_mode) & 0o077 == 0 and stat.S_IMODE(os.stat(os.path.dirname(pem)).st_mode) == 0o700
    data = open(pem, "rb").read()
    assert ssl("x509", "-noout", "-pubkey", stdin=data) == ssl("pkey", "-pubout", stdin=data), "key is not the certificate's"
    ou = ssl("x509", "-noout", "-subject", "-nameopt", "multiline", stdin=data).decode().split("organizationalUnitName")[1].split("=")[1].split()[0]
    open(argv[-1], "ab").write(b"\nSIGNED:" + ou.encode())
elif cmd == "print-signature-info":
    body = open(argv[-1], "rb").read()
    assert b"\nSIGNED:" in body, "not signed"
    team = os.environ.get("FAKE_TEAM") or body.rsplit(b"SIGNED:", 1)[1].split(b"\n")[0].decode()
    ident = os.path.basename(argv[-1])[:-4]
    print("version: '0x20200'\nflags: CodeSignatureFlags(0x0)\nidentifier: %s\nteam_name: %s" % (ident, team))
    print('designated(3): 0: (identifier "%s") and ((anchor apple generic) and ((certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */) and ((certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */) and (certificate leaf[subject.OU] = "%s"))));' % (ident, team))
elif cmd == "encode-app-store-connect-api-key":
    issuer, key_id, p8 = argv[-3:]
    assert os.path.basename(p8) == "AuthKey_%s.p8" % key_id
    ssl("pkey", "-in", p8, "-noout")
    out = opt("-o")
    json.dump({"issuer_id": issuer, "key_id": key_id, "private_key": open(p8).read()}, open(out, "w"))
elif cmd == "notary-submit":
    refusals = os.environ.get("FAKE_RATE_LIMITS")
    left = int(open(refusals).read() or 0) if refusals else 0
    if left > 0:
        open(refusals, "w").write(str(left - 1))
        print('Error: appstore connect error:\nPOST https://appstoreconnect.apple.com/notary/v2/submissions\n'
              '{"errors": [{"code": "RATE_LIMIT", "detail": "Exceeded daily limit for notarizations. '
              'Try again in 0:04:11.", "status": "429", "title": "Too many notarizations"}]}')
        sys.exit(1)
    if os.environ.get("FAKE_SUBMIT_FAILS"):
        sys.exit("Error: the submission was rejected")
    key = json.load(open(opt("--api-key-file")))
    ssl("pkey", "-noout", stdin=key["private_key"].encode())
    if os.path.isdir(argv[-1]):
        # submit-app.sh: an app bundle, uploaded without waiting for Apple.
        assert "--staple" not in argv and "--wait" not in argv
        print("created submission ID: " + os.environ.get("FAKE_SUBMISSION", "965c103d-b321-45bf-bacc-aac02dd2e648"))
        sys.exit(0)
    assert b"\nSIGNED:" in open(argv[-1], "rb").read(), "submitted unsigned"
    assert "--staple" in argv
    open(argv[-1], "ab").write(b"\nSTAPLED")
elif cmd in ("notary-wait", "notary-log"):
    key = json.load(open(opt("--api-key-file")))
    ssl("pkey", "-noout", stdin=key["private_key"].encode())
    status = os.environ.get("FAKE_STATUS", "Accepted")
    if cmd == "notary-wait":
        print("poll state after 0s: " + status)
    else:
        print(json.dumps({"jobId": argv[-1], "status": status}))
else:
    sys.exit("unexpected command " + cmd)
'''


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


_FIXTURE_KEYS: tuple[str, str] | None = None


def _fixture_keys() -> tuple[str, str]:
    """Generate the throwaway RSA-2048 Developer ID PKCS#12 and EC P-256 notary key once per process."""
    global _FIXTURE_KEYS
    if _FIXTURE_KEYS is not None:
        return _FIXTURE_KEYS
    with tempfile.TemporaryDirectory(prefix="signer-keys-") as td:
        root = Path(td)
        key, cert, p12 = root / "k.pem", root / "c.pem", root / "id.p12"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-keyout", str(key),
             "-out", str(cert), "-subj", f"/CN={CN}/OU=7WLXT3NR37/O=Example Corp/C=US"],
            check=True, capture_output=True, timeout=30, stdin=subprocess.DEVNULL,
        )
        subprocess.run(
            ["openssl", "pkcs12", "-export", "-inkey", str(key), "-in", str(cert), "-out", str(p12),
             "-passout", f"pass:{PASSWORD}"],
            check=True, capture_output=True, timeout=30, stdin=subprocess.DEVNULL,
        )
        p8 = subprocess.run(
            ["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"],
            check=True, capture_output=True, timeout=30, stdin=subprocess.DEVNULL,
        ).stdout
        _FIXTURE_KEYS = (base64.b64encode(p12.read_bytes()).decode(), base64.b64encode(p8).decode())
    return _FIXTURE_KEYS


def run(args, env, cwd=None):
    return subprocess.run([str(a) for a in args], env=env, cwd=cwd, capture_output=True, text=True,
                          timeout=60, stdin=subprocess.DEVNULL)


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "signer"
        self.bin.write_text(FAKE_SIGNER)
        self.log = self.tmp / "log.jsonl"
        self.env = dict(os.environ, FAKE_LOG=str(self.log), RCODESIGN_TEAM_ID="X", **{"RCODESIGN_-BAD": "1"})
        self.digest = hashlib.sha256(self.bin.read_bytes()).hexdigest()

    def test_prints_the_signer_variable_for_the_expected_binary(self):
        result = run(["bash", INSTALL, self.bin, self.digest], self.env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"CMUX_SIGNER={self.bin}\n")
        self.assertTrue(os.access(self.bin, os.X_OK))
        # The version call ran with no RCODESIGN_* config variable.
        self.assertEqual(json.loads(self.log.read_text().splitlines()[-1])["config_env"], [])

    def test_refuses_another_binary(self):
        result = run(["bash", INSTALL, self.bin, "0" * 64], self.env)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("is not the expected", result.stderr)

    def test_refuses_a_malformed_digest(self):
        self.assertNotEqual(run(["bash", INSTALL, self.bin, "abc"], self.env).returncode, 0)


class NotarizeDmgTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._base = Path(tempfile.mkdtemp(prefix="notarize-dmg-suite-")).resolve()
        cls.addClassCleanup(shutil.rmtree, cls._base, True)
        p12_b64, p8_b64 = _fixture_keys()
        cls._p12_b64 = p12_b64
        cls._p8_b64 = p8_b64
        # Pre-write shared executable signer & sleep stubs on the main thread before entering ThreadPoolExecutor.
        signer = cls._base / "signer"
        signer.write_text(FAKE_SIGNER)
        signer.chmod(0o755)
        tools = cls._base / "tools"
        tools.mkdir()
        (tools / "sleep").write_text('#!/bin/sh\necho "$1" >> "$FAKE_SLEEPS"\n')
        (tools / "sleep").chmod(0o755)

        specs = (
            ("happy", None, {}),
            ("rate_once", 1, {}),
            ("rate_budget", 1, {"CMUX_NOTARY_RATE_LIMIT_SECONDS": "200"}),
            ("rate_spent", 3, {}),
            ("submit_fail", 0, {"FAKE_SUBMIT_FAILS": "1"}),
            ("other_team", None, {"FAKE_TEAM": "OTHERTEAM1"}),
            ("wrong_identity", None, {"APPLE_SIGNING_IDENTITY": "Someone Else"}),
            ("no_signer", None, {"__DROP_SIGNER__": "1"}),
        )
        prepared = []
        for label, refusals, extra in specs:
            d = cls._base / label
            d.mkdir()
            dmg = d / "cmux-nightly-next-macos-arm64.dmg"
            dmg.write_bytes(b"unsigned dmg")
            log = d / "log.jsonl"
            env = dict(
                os.environ, FAKE_LOG=str(log), CMUX_SIGNER=str(signer), RCODESIGN_CONFIG="x",
                **{"RCODESIGN_-BAD": "1"},
                APPLE_CERTIFICATE_BASE64=p12_b64, APPLE_CERTIFICATE_PASSWORD=PASSWORD,
                APPLE_SIGNING_IDENTITY="Developer ID Application: Example Corp",
                ASC_API_KEY_ID="KEYID12345", ASC_API_ISSUER_ID="issuer-uuid", ASC_API_KEY_P8_BASE64=p8_b64,
                TMPDIR=str(d), PYTHONDONTWRITEBYTECODE="1",
            )
            sleeps = d / "sleeps"
            if refusals is not None:
                (d / "refusals").write_text(str(refusals))
                env.update(PATH=f"{tools}:{env['PATH']}", FAKE_RATE_LIMITS=str(d / "refusals"), FAKE_SLEEPS=str(sleeps))
            for k, v in extra.items():
                if k == "__DROP_SIGNER__":
                    env.pop("CMUX_SIGNER", None)
                else:
                    env[k] = v
            prepared.append((label, d, dmg, log, sleeps, env))

        def exec_case(item):
            label, d, dmg, log, sleeps, env = item
            result = run(["bash", NOTARIZE_DMG, dmg], env)
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return label, (result, d, dmg, log.exists(), calls, sleeps)

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._cases = dict(pool.map(exec_case, prepared))

    def test_notarize_dmg_uses_bash_3_2_compatible_case_normalization(self):
        text = NOTARIZE_DMG.read_text()
        self.assertNotIn("${want^^}", text)
        self.assertNotIn("${want,,}", text)
        self.assertIn("tr '[:upper:]' '[:lower:]'", text)

    def test_signs_notarizes_and_staples_with_keys_only_in_files(self):
        result, d, dmg, _, calls, _ = self._cases["happy"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c["argv"][0] for c in calls],
                         ["sign", "print-signature-info", "encode-app-store-connect-api-key", "notary-submit"])
        sign, submit = calls[0]["argv"], calls[-1]["argv"]
        self.assertIn("--pem-file", sign)
        self.assertEqual(sign[-1], str(dmg))
        self.assertIn("--staple", submit)
        self.assertTrue(dmg.read_bytes().endswith(b"\nSIGNED:7WLXT3NR37\nSTAPLED"))
        for call in calls:
            self.assertEqual(call["config_env"], [])
            self.assertEqual(call["secret_env"], [])
            joined = " ".join(call["argv"])
            self.assertNotIn(PASSWORD, joined)
            self.assertNotIn(self._p8_b64, joined)
        # The secrets directory is gone.
        self.assertEqual(sorted(p.name for p in d.glob("cmux-dmg-signer.*")), [])

    def test_waits_out_a_notary_rate_limit_and_submits_again(self):
        result, d, dmg, _, calls, sleeps = self._cases["rate_once"]
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len([c for c in calls if c["argv"][0] == "notary-submit"]), 2)
        # Apple's "Try again in 0:04:11", plus 15 s.
        self.assertEqual(sleeps.read_text().split(), ["266"])
        self.assertIn("rate limited (429 RATE_LIMIT); submitting again in 266s", result.stderr)
        self.assertTrue(dmg.read_bytes().endswith(b"\nSTAPLED"))
        self.assertEqual(sorted(p.name for p in d.glob("cmux-notary-submit.*")), [])

    def test_stops_when_the_rate_limit_outlasts_the_budget(self):
        result, _, _, _, calls, sleeps = self._cases["rate_budget"]
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len([c for c in calls if c["argv"][0] == "notary-submit"]), 1)
        self.assertFalse(sleeps.exists())
        self.assertIn("rate limit asks for 266s more", result.stderr)

    def test_stops_after_the_budget_is_spent_across_refusals(self):
        result, _, _, _, calls, sleeps = self._cases["rate_spent"]
        self.assertNotEqual(result.returncode, 0)
        # 266 + 266 fits in 600 s; a third wait would not.
        self.assertEqual(sleeps.read_text().split(), ["266", "266"])
        self.assertEqual(len([c for c in calls if c["argv"][0] == "notary-submit"]), 3)

    def test_does_not_retry_a_failure_that_is_not_a_rate_limit(self):
        result, _, _, _, calls, sleeps = self._cases["submit_fail"]
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len([c for c in calls if c["argv"][0] == "notary-submit"]), 1)
        self.assertFalse(sleeps.exists())

    def test_refuses_a_signature_for_another_team(self):
        result, _, _, _, calls, _ = self._cases["other_team"]
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lacks", result.stderr)
        self.assertNotIn("notary-submit", [c["argv"][0] for c in calls])

    def test_refuses_a_certificate_that_is_not_the_named_identity(self):
        result, _, _, log_exists, calls, _ = self._cases["wrong_identity"]
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(log_exists and "sign" in [c["argv"][0] for c in calls])

    def test_needs_the_signer_variable(self):
        result, _, _, _, _, _ = self._cases["no_signer"]
        self.assertNotEqual(result.returncode, 0)


class BuildTests(unittest.TestCase):
    def test_pins_the_crate_and_applies_the_patch_beside_it(self):
        text = BUILD.read_text()
        self.assertIn("CRATE_SHA256=f24e9ebdb70a2aee3ca1cea217009fb50776955f0d7678c31d22e48c1524667f", text)
        self.assertIn("--locked", text)
        self.assertTrue((BUILD.parent / "apple-codesign-0.29.0.patch").is_file())

    def test_the_patch_is_the_pinned_one(self):
        digest = hashlib.sha256((BUILD.parent / "apple-codesign-0.29.0.patch").read_bytes()).hexdigest()
        self.assertIn(f"PATCH_SHA256={digest}", BUILD.read_text())

    def test_refuses_a_changed_patch_before_any_download(self):
        tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, tmp, True)
        copy = tmp / "release-signer"
        shutil.copytree(BUILD.parent, copy)
        with open(copy / "apple-codesign-0.29.0.patch", "a") as patch:
            patch.write("+tampered\n")
        tools = tmp / "bin"
        tools.mkdir()
        for tool in ("cargo", "curl"):
            (tools / tool).write_text("#!/bin/sh\necho ran >> \"$FAKE_RAN\"\nexit 1\n")
            (tools / tool).chmod(0o755)
        env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", FAKE_RAN=str(tmp / "ran"))
        result = run(["bash", copy / "build.sh", tmp / "out"], env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match its pinned sha256", result.stderr)
        self.assertFalse((tmp / "ran").exists())

    def test_scripts_are_executable(self):
        for script in (BUILD, INSTALL, NOTARIZE_DMG, SUBMIT_APP, WAIT_APP):  # signer-env.sh is sourced
            self.assertTrue(script.stat().st_mode & stat.S_IXUSR, script)


class AppNotarizationTests(unittest.TestCase):
    """submit-app.sh uploads the app in the background and hands on Apple's id; wait-app-notary.sh
    passes only an Accepted answer. Neither puts the notary key on a command line or in the signer's
    environment, and both remove its directory."""

    @classmethod
    def setUpClass(cls) -> None:
        cls._base = Path(tempfile.mkdtemp(prefix="app-notary-suite-")).resolve()
        cls.addClassCleanup(shutil.rmtree, cls._base, True)
        _, p8_b64 = _fixture_keys()
        cls._p8_b64 = p8_b64
        signer = cls._base / "signer"
        signer.write_text(FAKE_SIGNER)
        signer.chmod(0o755)

        def make_case(label: str):
            d = cls._base / label
            app = d / "cmux NEXT.app"
            (app / "Contents").mkdir(parents=True)
            (d / "runner").mkdir()
            log = d / "log.jsonl"
            env = dict(
                os.environ, FAKE_LOG=str(log), CMUX_SIGNER=str(signer), RCODESIGN_CONFIG="x",
                ASC_API_KEY_ID="KEYID12345", ASC_API_ISSUER_ID="issuer-uuid", ASC_API_KEY_P8_BASE64=p8_b64,
                TMPDIR=str(d), RUNNER_TEMP=str(d / "runner"), CMUX_NOTARY_LOG_RETRY_SECONDS="0",
                PYTHONDONTWRITEBYTECODE="1",
            )
            return d, app, log, env

        labels = ("submit_ok", "submit_fail", "submit_no_id", "finish_no_start",
                  "wait_ok", "wait_Invalid", "wait_Rejected", "wait_In Progress", "wait_bad_id")
        prepared = [(label, *make_case(label)) for label in labels]

        def exec_case(item):
            label, d, app, log, env = item
            if label == "submit_ok":
                start = run(["bash", SUBMIT_APP, "start", app], env)
                finish = run(["bash", SUBMIT_APP, "finish"], {k: v for k, v in env.items() if k != "ASC_API_KEY_P8_BASE64"})
                res = (start, finish)
            elif label == "submit_fail":
                start = run(["bash", SUBMIT_APP, "start", app], dict(env, FAKE_SUBMIT_FAILS="1"))
                finish = run(["bash", SUBMIT_APP, "finish"], env)
                res = (start, finish)
            elif label == "submit_no_id":
                start = run(["bash", SUBMIT_APP, "start", app], dict(env, FAKE_SUBMISSION="none"))
                finish = run(["bash", SUBMIT_APP, "finish"], env)
                res = (start, finish)
            elif label == "finish_no_start":
                res = run(["bash", SUBMIT_APP, "finish"], env)
            elif label == "wait_ok":
                res = run(["bash", WAIT_APP, SUBMISSION], env)
            elif label.startswith("wait_") and label != "wait_bad_id":
                status = label[len("wait_"):]
                res = run(["bash", WAIT_APP, SUBMISSION], dict(env, FAKE_STATUS=status))
            elif label == "wait_bad_id":
                res = run(["bash", WAIT_APP, "--staple"], env)
            else:
                raise AssertionError(label)
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return label, (res, d, app, log.exists(), calls)

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._cases = dict(pool.map(exec_case, prepared))

    def assert_keys_stayed_in_files(self, d: Path, calls: list[dict], prefix: str):
        for call in calls:
            self.assertEqual(call["config_env"], [])
            self.assertEqual(call["secret_env"], [])
            self.assertNotIn(self._p8_b64, " ".join(call["argv"]))
        self.assertEqual(sorted(p.name for p in d.glob(prefix + ".*")), [])

    def test_submits_in_the_background_and_hands_on_the_id(self):
        (start, finish), d, app, _, calls = self._cases["submit_ok"]
        self.assertEqual(start.returncode, 0, start.stderr)
        self.assertEqual(finish.returncode, 0, finish.stderr)
        self.assertEqual(finish.stdout, f"submission_id={SUBMISSION}\n")
        submit = [c["argv"] for c in calls if c["argv"][0] == "notary-submit"]
        self.assertEqual(len(submit), 1)
        self.assertEqual(submit[0][-1], str(app))
        self.assert_keys_stayed_in_files(d, calls, "cmux-app-submit")

    def test_finish_fails_when_the_upload_failed(self):
        (start, finish), _, _, _, _ = self._cases["submit_fail"]
        self.assertEqual(start.returncode, 0)
        self.assertNotEqual(finish.returncode, 0)
        self.assertNotIn("submission_id=", finish.stdout)

    def test_finish_fails_without_a_submission_id(self):
        (start, finish), _, _, _, _ = self._cases["submit_no_id"]
        self.assertEqual(start.returncode, 0)
        self.assertNotEqual(finish.returncode, 0)
        self.assertIn("names no submission id", finish.stderr)

    def test_finish_without_a_start_fails(self):
        res, _, _, _, _ = self._cases["finish_no_start"]
        self.assertNotEqual(res.returncode, 0)

    def test_wait_passes_an_accepted_submission(self):
        result, d, _, _, calls = self._cases["wait_ok"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c["argv"][0] for c in calls], ["encode-app-store-connect-api-key", "notary-wait", "notary-log"])
        self.assertEqual(calls[1]["argv"][-1], SUBMISSION)
        self.assert_keys_stayed_in_files(d, calls, "cmux-app-wait")

    def test_wait_fails_on_any_other_answer(self):
        for status in ("Invalid", "Rejected", "In Progress"):
            with self.subTest(status=status):
                result, _, _, _, _ = self._cases[f"wait_{status}"]
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Apple answered '{status}'", result.stderr)

    def test_wait_refuses_a_malformed_id(self):
        result, _, _, log_exists, _ = self._cases["wait_bad_id"]
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(log_exists)


if __name__ == "__main__":
    unittest.main()
