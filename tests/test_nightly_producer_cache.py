#!/usr/bin/env python3
"""Exercise the nightly web and remote producer cache's success and fallback paths."""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
WEB = "scripts/ci/nightly-steps/app-build-web-bundles.sh"
REMOTE = "scripts/ci/nightly-steps/remote-daemon-build-assets.sh"
LIBRARY = "scripts/ci/lib/compile-output-cache.sh"
WEB_PRODUCER = "scripts/ci/nightly-steps/web-bundles-cache-producer.sh"


class ProducerCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.log = self.root / "calls.jsonl"
        self.env = {**os.environ, "RUNNER_TEMP": str(self.root / "tmp"),
                    "CALL_LOG": str(self.log), "CACHE_RESULT": "miss",
                    "BUILD": "12345", "TRACK": "nightly-next", "RELEASE_TAG": "nightly-next",
                    "GITHUB_REPOSITORY": "example/cmux"}
        Path(self.env["RUNNER_TEMP"]).mkdir()
        for relative in (WEB, REMOTE, WEB_PRODUCER, LIBRARY, "scripts/ci/timeout.sh"):
            dest = self.root / relative
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, dest)
        self.write("scripts/ci/store-signing-key.sh", "#!/bin/sh\nexit 0\n")
        self.write("scripts/ci/nightly_inputs.py", "import os,sys\nsys.exit(int(os.environ.get('HANDOFF_STATUS','3')))\n")
        self.write("scripts/ci/nightly_version.py", "print('0.1.0-nightly.12345')\n")
        self.write("cmux.xcodeproj/project.pbxproj", "MARKETING_VERSION = 0.1.0;\n")
        self.write("scripts/cmux-next/build-web-bundles.sh", '''#!/usr/bin/env python3
import json,os,pathlib,sys
with open(os.environ['CALL_LOG'],'a') as f: f.write(json.dumps(['web',*sys.argv[1:]])+'\\n')
if '--from' in sys.argv:
    if os.environ.get('VERIFY_FAIL') == '1': sys.exit(24)
    sys.exit(0 if (pathlib.Path(sys.argv[sys.argv.index('--from')+1])/'valid').is_file() else 1)
if os.environ.get('BUILD_FAIL') == '1': sys.exit(17)
if '--out-root' in sys.argv:
    p=pathlib.Path(sys.argv[sys.argv.index('--out-root')+1]); p.mkdir(parents=True,exist_ok=True); (p/'valid').write_text('yes')
''')
        self.write("scripts/build_remote_daemon_release_assets.sh", '''#!/usr/bin/env python3
import json,os,pathlib,sys
with open(os.environ['CALL_LOG'],'a') as f: f.write(json.dumps(['remote',*sys.argv[1:]])+'\\n')
if os.environ.get('BUILD_FAIL') == '1': sys.exit(17)
p=pathlib.Path(sys.argv[sys.argv.index('--output-dir')+1]); p.mkdir(parents=True,exist_ok=True)
(p/('cmuxd-remote-manifest-'+os.environ['BUILD']+'.json')).write_text('{"valid": true}')
(p/('cmuxd-remote-THIRD_PARTY_LICENSES-'+os.environ['BUILD']+'.txt')).write_text('notices')
''')
        self.write("scripts/verify_remote_daemon_release.py", '''import json,os,pathlib,sys
with open(os.environ['CALL_LOG'],'a') as f: f.write(json.dumps(['verify',*sys.argv[1:]])+'\\n')
p=pathlib.Path(sys.argv[sys.argv.index('--manifest')+1])
sys.exit(0 if p.is_file() and json.loads(p.read_text()).get('valid') else 1)
''')
        helper = self.write("cache-helper", '''#!/usr/bin/env python3
import json,os,pathlib,sys
args=sys.argv[1:]
with open(os.environ['CALL_LOG'],'a') as f: f.write(json.dumps(['cache',*args])+'\\n')
def option(name): return args[args.index(name)+1]
state=pathlib.Path(option('--state-file'))
if args[0]=='restore':
    state.parent.mkdir(parents=True,exist_ok=True); state.write_text('ticket')
    if os.environ['CACHE_RESULT']=='error': sys.exit(9)
    if os.environ['CACHE_RESULT']=='miss': sys.exit(3)
    output=pathlib.Path(option('--output-dir'))
    if option('--recipe')=='web-bundles' and output.exists(): sys.exit(15)
    output.mkdir(parents=True,exist_ok=True)
    if option('--recipe')=='web-bundles':
        (output/option('--required-output')).mkdir(parents=True,exist_ok=True)
        if os.environ['CACHE_RESULT']!='invalid': (output/'valid').write_text('yes')
    else:
        (output/option('--required-output')).write_text(json.dumps({'valid':os.environ['CACHE_RESULT']!='invalid'}))
        (output/('cmuxd-remote-THIRD_PARTY_LICENSES-'+os.environ['BUILD']+'.txt')).write_text('notices')
else:
    if not state.is_file(): sys.exit(12)
    if os.environ.get('PUBLISH_FAIL')=='1': sys.exit(11)
''')
        self.env["CMUX_COMPILE_CACHE_HELPER"] = str(helper)

    def write(self, relative, content):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        path.chmod(0o755)
        return path

    def run_script(self, script, **env):
        result = subprocess.run(["bash", script], cwd=self.root, env={**self.env, **env},
                                capture_output=True, text=True, timeout=15)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []
        return result, calls

    def test_hit_retains_native_verification_and_skips_producer(self):
        for script, producer, verifier in ((WEB, "web", "web"), (REMOTE, "remote", "verify")):
            with self.subTest(script=script):
                self.log.unlink(missing_ok=True)
                result, calls = self.run_script(script, CACHE_RESULT="hit")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(any(c[0] == verifier for c in calls), calls)
                self.assertFalse(any(c[0] == producer and "--from" not in c for c in calls), calls)
                self.assertFalse(any(c[:2] == ["cache", "publish"] for c in calls), calls)
                if script == WEB:
                    restore = next(c for c in calls if c[:2] == ["cache", "restore"])
                    output = Path(restore[restore.index("--output-dir") + 1])
                    self.assertFalse(output.parent.exists(), "owned web output must be cleaned")

    def test_miss_error_and_invalid_restore_build_and_publish(self):
        for script, producer in ((WEB, "web"), (REMOTE, "remote")):
            for status in ("miss", "error", "invalid"):
                with self.subTest(script=script, status=status):
                    self.log.unlink(missing_ok=True)
                    result, calls = self.run_script(script, CACHE_RESULT=status)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertTrue(any(c[0] == producer and "--from" not in c for c in calls), calls)
                    restore = next(c for c in calls if c[:2] == ["cache", "restore"])
                    publishes = [c for c in calls if c[:2] == ["cache", "publish"]]
                    if status == "invalid":
                        self.assertEqual(publishes, [])
                    else:
                        self.assertEqual(len(publishes), 1)
                        self.assertEqual(restore[2:], publishes[0][2:])

    def test_failed_producer_does_not_publish(self):
        for script in (WEB, REMOTE):
            with self.subTest(script=script):
                self.log.unlink(missing_ok=True)
                result, calls = self.run_script(script, BUILD_FAIL="1")
                self.assertEqual(result.returncode, 17, result.stderr)
                self.assertFalse(any(c[:2] == ["cache", "publish"] for c in calls), calls)

    def test_unconfigured_helper_keeps_original_producer(self):
        for script, producer in ((WEB, "web"), (REMOTE, "remote")):
            with self.subTest(script=script):
                self.log.unlink(missing_ok=True)
                result, calls = self.run_script(script, CMUX_COMPILE_CACHE_HELPER="")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(any(c[0] == "cache" for c in calls), calls)
                self.assertTrue(any(c[0] == producer and "--out-root" not in c for c in calls), calls)

    def test_existing_web_handoff_does_not_consult_cache(self):
        result, calls = self.run_script(WEB, HANDOFF_STATUS="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [])

    def test_publication_failure_keeps_successful_build(self):
        for script in (WEB, REMOTE):
            with self.subTest(script=script):
                self.log.unlink(missing_ok=True)
                result, calls = self.run_script(script, PUBLISH_FAIL="1")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(any(c[:2] == ["cache", "publish"] for c in calls), calls)

    def test_new_web_output_must_verify_before_publication(self):
        result, calls = self.run_script(WEB, VERIFY_FAIL="1")
        self.assertEqual(result.returncode, 24, result.stderr)
        self.assertFalse(any(c[:2] == ["cache", "publish"] for c in calls), calls)


if __name__ == "__main__":
    unittest.main()
