#!/usr/bin/env python3
"""The shipping script can provision Go without changing the fleet host."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/tailnet-go.sh"
_CAT = shutil.which("cat") or "/bin/cat"
_CHMOD = shutil.which("chmod") or "/bin/chmod"


class TailnetGoTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="tailnet-go-")
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.capture = self.root / "capture.env"
        for name in ["rm", "mkdir", "mv", "cp", "sleep"]:
            (self.bin / name).symlink_to(Path("/bin") / name)
        self.tool("uname", '#!/bin/sh\ncase "$1" in -s) echo "${UNAME_S:-Darwin}";; -m) echo "${UNAME_M:-arm64}";; esac\n')
        self.tool("curl", '''#!/bin/sh
out=""
last=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ] && [ "$#" -ge 2 ]; then
        out="$2"
        shift 2
        continue
    fi
    last="$1"
    shift
done
: > "$out"
printf '%s' "$last" > "${CHECKSUM}.url"
''')
        self.tool("shasum", f'''#!/bin/sh
"{_CAT}" > "$CHECKSUM"
exit "${{CHECKSUM_RC:-0}}"
''')
        self.tool("tar", f'''#!/bin/sh
root=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-C" ] && [ "$#" -ge 2 ]; then
        root="$2"
        shift 2
        continue
    fi
    shift
done
mkdir -p "$root/go/bin"
printf '#!/bin/sh\necho "go version go1.27.1 darwin/arm64"\n' > "$root/go/bin/go"
"{_CHMOD}" 755 "$root/go/bin/go"
''')

    def tearDown(self):
        self.tmp.cleanup()

    def tool(self, name, body):
        path = self.bin / name
        path.write_text(body)
        path.chmod(0o755)

    def captured_env(self):
        raw = self.capture.read_bytes().split(b"\0")
        out = {}
        for item in raw:
            if b"=" in item:
                k, v = item.split(b"=", 1)
                out[k.decode()] = v.decode()
        return out

    def run_helper(self, **overrides):
        env = {**os.environ, "PATH": str(self.bin), "CAPTURE": str(self.capture),
               "CHECKSUM": str(self.root / "checksum"),
               "CMUX_CI_CACHE_DIR": str(self.root / "cache"), "CMUX_CI_FETCH_BACKOFF_SECONDS": "0", **overrides}
        command = r'''source "$1"
ensure_tailnet_go "$2" || exit $?
for _k in PATH GOPATH GOTOOLCHAIN; do
    case "$(declare -p "$_k" 2>/dev/null || true)" in
        "declare -"*x*" $_k="*) printf '%s=%s\0' "$_k" "${!_k}" ;;
    esac
done > "$CAPTURE"
'''
        return subprocess.run(["/bin/bash", "-c", command, "tailnet-go", str(HELPER), str(self.root)],
                              env=env, capture_output=True, text=True, timeout=60)

    def test_missing_go_is_downloaded_and_checked_inside_job(self):
        result = self.run_helper()
        self.assertEqual(result.returncode, 0, result.stderr)
        go = self.root / ".build/go-1.27.1/go/bin/go"
        self.assertTrue(go.is_file())
        self.assertTrue((self.root / "checksum").read_text().startswith(
            "ee215d57e0ec269c60cc9ceca68e6bda321ba9ee5afe24f4b0988703c2d87d12  "))
        env = self.captured_env()
        self.assertTrue(env["PATH"].startswith(str(go.parent)))
        self.assertEqual(env["GOPATH"], str(self.root / ".build/go-path"))
        self.assertEqual(env["GOTOOLCHAIN"], "auto")

    def test_linux_builder_without_go_downloads_pinned_linux_go(self):
        # Linux fleet builders cross-build the macOS acpmux with no Go on PATH and no shasum.
        (self.bin / "shasum").rename(self.bin / "sha256sum")
        for machine, arch, digest in [
                ("x86_64", "amd64", "63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445"),
                ("aarch64", "arm64", "3450b45a3f9ee8568792736a5c5e70a1f2e9b36c35a8f74958c03e51d7d92bec")]:
            with self.subTest(machine=machine):
                shutil.rmtree(self.root / ".build", ignore_errors=True)
                result = self.run_helper(UNAME_S="Linux", UNAME_M=machine)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((self.root / "checksum.url").read_text(),
                                 f"https://go.dev/dl/go1.27.1.linux-{arch}.tar.gz")
                self.assertTrue((self.root / "checksum").read_text().startswith(f"{digest}  "))
                go = self.root / ".build/go-1.27.1/go/bin/go"
                self.assertTrue(self.captured_env()["PATH"].startswith(str(go.parent)))

    def test_bad_checksum_never_extracts_archive(self):
        result = self.run_helper(CHECKSUM_RC="1")
        self.assertEqual(result.returncode, 3)
        self.assertFalse((self.root / ".build/go-1.27.1").exists())
        self.assertFalse(self.capture.exists())

    def test_host_go_at_or_past_the_pin_is_used_without_downloading(self):
        for version in ("go1.27.1", "go1.27.3", "go1.28"):
            with self.subTest(version=version):
                self.tool("go", f'#!/bin/sh\necho "go version {version} darwin/arm64"\n')
                result = self.run_helper()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse((self.root / "checksum").exists())
                env = self.captured_env()
                self.assertEqual(env["PATH"], str(self.bin))
                self.assertEqual(env["GOTOOLCHAIN"], "auto")

    def test_host_go_older_than_the_pin_takes_the_pinned_release_not_a_toolchain_switch(self):
        # A GOTOOLCHAIN=auto switch writes golang.org/toolchain read-only into .build/go-path, which broke
        # the next job's actions/checkout on a reused runner (punch-pair-staging run 46468739474).
        for version in ("go1.26.10", "go1.27.0", "go1.27"):
            with self.subTest(version=version):
                self.tool("go", f'#!/bin/sh\necho "go version {version} darwin/arm64"\n')
                result = self.run_helper()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue((self.root / ".build/go-1.27.1/go/bin/go").is_file())

    def test_old_go_without_toolchain_selection_uses_job_install(self):
        self.tool("go", '#!/bin/sh\necho "go version go1.20.1 darwin/arm64"\n')
        result = self.run_helper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / ".build/go-1.27.1/go/bin/go").is_file())


    def test_the_version_comes_from_cmux_tailnets_go_version(self):
        """The Go the helper downloads is the one cmux-tui/crates/cmux-tailnet/go-version names (build.rs and
        the workflows' setup-go read it too), never a second pin: a version with no checksums here is refused."""
        tree = self.root / "tree"
        (tree / "scripts/ci").mkdir(parents=True)
        (tree / "scripts/ci/tailnet-go.sh").write_text(HELPER.read_text())
        (tree / "cmux-tui/crates/cmux-tailnet").mkdir(parents=True)
        (tree / "cmux-tui/crates/cmux-tailnet/go-version").write_text("1.99.0\n")
        env = {**os.environ, "PATH": str(self.bin), "CHECKSUM": str(self.root / "checksum")}
        result = subprocess.run(["/bin/bash", "-c", 'source "$1"; ensure_tailnet_go "$2"', "tailnet-go",
                                 str(tree / "scripts/ci/tailnet-go.sh"), str(self.root)],
                                env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("Go 1.99.0", result.stderr)
        self.assertIn("go-version", result.stderr)
        self.assertFalse((self.root / "checksum.url").exists())

    def test_the_download_is_the_go_version_release(self):
        self.run_helper()
        want = (ROOT / "cmux-tui/crates/cmux-tailnet/go-version").read_text().strip()
        self.assertEqual((self.root / "checksum.url").read_text(), f"https://go.dev/dl/go{want}.darwin-arm64.tar.gz")
        self.assertTrue((self.root / f".build/go-{want}/go/bin/go").is_file())

    def test_a_verified_download_is_cached_and_read_before_the_network(self):
        self.assertEqual(self.run_helper().returncode, 0)
        cached = self.root / "cache/go1.27.1.darwin-arm64.tar.gz"
        self.assertTrue(cached.is_file())
        self.assertEqual(list((self.root / "cache").glob("*.tmp.*")), [])
        (self.root / "checksum.url").unlink()
        (self.root / ".build/go-1.27.1").rename(self.root / "gone")
        result = self.run_helper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("runner cache", result.stderr)
        self.assertFalse((self.root / "checksum.url").exists())

    def test_a_bad_checksum_is_never_cached(self):
        self.assertEqual(self.run_helper(CHECKSUM_RC="1").returncode, 3)
        self.assertFalse((self.root / "cache").exists() and any((self.root / "cache").iterdir()))

    def test_a_curl_35_timeout_is_retried_with_backoff(self):
        self.tool("curl", '''#!/bin/sh
n="${CHECKSUM}.n"
count=0
if [ -f "$n" ]; then
    IFS= read -r count < "$n" || true
fi
count=$((count + 1))
printf '%s' "$count" > "$n"
if [ "$count" -lt 3 ]; then
    printf 'curl: (35) Recv failure: Operation timed out\n' >&2
    exit 35
fi
out=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ] && [ "$#" -ge 2 ]; then
        out="$2"
        shift 2
        continue
    fi
    shift
done
: > "$out"
''')
        result = self.run_helper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "checksum.n").read_text(), "3")
        self.assertIn("retrying", result.stderr)

    def test_a_download_that_keeps_failing_ends_after_the_attempt_bound(self):
        self.tool("curl", "#!/bin/sh\nexit 35\n")
        result = self.run_helper(CMUX_CI_FETCH_ATTEMPTS="2")
        self.assertEqual(result.returncode, 3)
        self.assertIn("2 attempts", result.stderr)


if __name__ == "__main__":
    unittest.main()
