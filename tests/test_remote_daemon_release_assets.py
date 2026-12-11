#!/usr/bin/env python3
"""Exercise the real release producer, checksums, and native SSH hello protocol."""

import hashlib
import json
import os
import platform
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[1]
TARGETS = {("darwin", "arm64"), ("darwin", "amd64"),
           ("linux", "arm64"), ("linux", "amd64")}


class RemoteDaemonReleaseTests(unittest.TestCase):
    def test_stable_nightly_and_rc_release_artifacts(self):
        for channel, suffix in (("stable", ""), ("nightly", "12345601"), ("rc", "12345602")):
            with self.subTest(channel=channel), tempfile.TemporaryDirectory() as directory:
                output = Path(directory)
                version = "0.64.25" + (f"-{channel}.{suffix}" if suffix else "")
                tag = channel if suffix else "v0.64.25"
                args = [str(ROOT / "scripts/build_remote_daemon_release_assets.sh"),
                        "--version", version, "--release-tag", tag,
                        "--repo", "manaflow-ai/cmux", "--output-dir", directory]
                if suffix:
                    args += ["--asset-suffix", suffix]
                subprocess.run(args, check=True)
                ending = f"-{suffix}" if suffix else ""
                manifest = json.loads((output / f"cmuxd-remote-manifest{ending}.json").read_text())
                self.assertEqual(manifest["appVersion"], version)
                self.assertEqual(manifest["releaseTag"], tag)
                self.assertEqual(manifest["schemaVersion"], 1)
                self.assertEqual(len(manifest["entries"]), len(TARGETS))
                self.assertEqual({(e["goOS"], e["goArch"]) for e in manifest["entries"]}, TARGETS)
                base_url = f"https://github.com/manaflow-ai/cmux/releases/download/{tag}"
                self.assertEqual(manifest["releaseURL"], base_url)
                checksum_name = f"cmuxd-remote-checksums{ending}.txt"
                self.assertEqual(manifest["checksumsAssetName"], checksum_name)
                self.assertEqual(manifest["checksumsURL"], f"{base_url}/{checksum_name}")
                checksums = dict(line.split()[::-1] for line in (output / checksum_name).read_text().splitlines())
                self.assertEqual(len(checksums), len(TARGETS))
                for entry in manifest["entries"]:
                    name = f"cmuxd-remote-{entry['goOS']}-{entry['goArch']}{ending}"
                    self.assertEqual(entry["assetName"], name)
                    self.assertEqual(entry["downloadURL"], f"{base_url}/{name}")
                    binary = output / name
                    self.assertGreater(binary.stat().st_size, 0)
                    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
                    self.assertEqual(entry["sha256"], digest)
                    self.assertEqual(checksums[name], digest)

                # Run the artifact, rather than accepting an arbitrary file with a hash.
                go_os = {"Darwin": "darwin", "Linux": "linux"}[platform.system()]
                go_arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "amd64"}[platform.machine()]
                binary = output / f"cmuxd-remote-{go_os}-{go_arch}{ending}"
                hello = subprocess.run([str(binary), "serve", "--stdio"],
                                       input='{"id":1,"method":"hello","params":{}}\n',
                                       capture_output=True, text=True, check=True, timeout=15)
                response = json.loads(hello.stdout.splitlines()[0])
                self.assertTrue(response["ok"], response)
                self.assertEqual(response["result"]["version"], version)
                required = {"proxy.stream.push", "pty.session", "pty.session.token",
                            "pty.session.persistent_daemon", "pty.write.notification",
                            "pty.resize.notification", "pty.attach.cancel"}
                self.assertTrue(required <= set(response["result"]["capabilities"]), response)


class NightlyMirrorTests(unittest.TestCase):
    def test_public_urls_can_lag_release_upload(self):
        result = self.run_mirror("delayed")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("uploaded; all 5 manifest URLs serve 200", result.stdout)

    def test_public_url_still_missing_after_retries_fails(self):
        result = self.run_mirror("missing")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        errors = [line for line in result.stdout.splitlines() if line.startswith("::error::")]
        self.assertEqual(len(errors), 1, result.stdout)
        self.assertIn("cmuxd-remote-linux-amd64-123 serves 404", errors[0])

    def test_public_url_transport_error_can_recover(self):
        result = self.run_mirror("timeout")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_all_urls_already_public_skips_release_api(self):
        result = self.run_mirror("already")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("all 5 manifest URLs already serve 200", result.stdout)

    def run_mirror(self, scenario):
        workflow = ROOT / ".github/workflows/nightly-next-cmuxd-mirror.yml"
        step = textwrap.dedent(workflow.read_text().split("        run: |\n", 1)[1])
        # Stand in for the feed, upload, and public URLs without contacting GitHub or sleeping.
        fixture = r'''
curl() {
  local url="${!#}" name attempt
  case "$url" in
    https://feed.example/*/appcast-arm64.xml*) printf '<sparkle:version>123</sparkle:version>\n' ;;
    https://feed.example/*)
      if [[ "$3" == /dev/null ]]; then
        printf 200
      elif [[ "$url" == *checksums* ]]; then
        for target in linux-arm64 linux-amd64 darwin-arm64 darwin-amd64; do
          printf 'fixture-sum  cmuxd-remote-%s-123\n' "$target"
        done > "$5"
      else
        printf fixture > "$5"
      fi
      ;;
    https://github.com/*)
      if [[ "$SCENARIO" == already ]]; then printf 200; return; fi
      if [[ ! -f "$TMPDIR/uploaded" ]]; then printf 404; return; fi
      name="${url##*/}"
      attempt=0
      if [[ -f "$TMPDIR/$name" ]]; then attempt=$(<"$TMPDIR/$name"); fi
      printf '%s' "$((attempt + 1))" > "$TMPDIR/$name"
      if [[ "$SCENARIO" == missing && "$name" == *linux-amd64* ]]; then
        printf 404
      elif (( attempt > 0 )); then
        printf 200
      elif [[ "$SCENARIO" == timeout ]]; then
        printf 000
        return 28
      else
        printf 404
      fi
      ;;
    *) return 19 ;;
  esac
}
sha256sum() { printf 'fixture-sum  %s\n' "$1"; }
gh() {
  [[ "$SCENARIO" != already ]] || return 18
  case "$2" in
    view) return 0 ;;
    upload) touch "$TMPDIR/uploaded" ;;
    *) return 18 ;;
  esac
}
timeout() { shift; "$@"; }
sleep() { :; }
'''
        with tempfile.TemporaryDirectory() as directory:
            env = {
                "PATH": os.environ["PATH"],
                "BASE": "https://feed.example/nightly-next",
                "REPO": "fixture/repo",
                "SCENARIO": scenario,
                "TMPDIR": directory,
            }
            return subprocess.run(
                ["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", fixture + step],
                env=env, capture_output=True, text=True, timeout=10,
            )


if __name__ == "__main__":
    unittest.main()
