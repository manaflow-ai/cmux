"""r2-cache.sh restore moves the live cache directory only by rename(2), never by a copy.

cmux-tui headless debug, job 153199264209 (2026-12-16): the registry restore of /opt/cargo/registry
timed out, and ~40 s into the next step's `cargo build` cargo failed with "failed to unpack
zerocopy-derive-0.8.62/.cargo_vcs_info.json ... No such file or directory". On a one-job runner
container /opt/cargo is in the image's lower overlayfs layer, where rename(2) of a directory fails
with EXDEV; `mv "$dir" "$aside"` then falls back to copying the whole registry and deleting it in
place, so the swap is no longer atomic. It ran on past the step's timeout and deleted files under
the registry the next step's cargo was unpacking into.

The first test runs the restore with an `mv` that does what mv does across devices (copy, then
remove the source in place) for every directory; the live directory must never be handed to it.
The second, on Linux with unprivileged overlayfs, restores into a real lower-layer directory: the
restore is a miss and leaves the directory as it was.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tarfile
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "r2-cache.sh"

FAKE_CURL = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    # Serves "$FAKE_BUCKET/<last path segment>" for -o; anything else is a miss (curl --fail's 22).
    out="" url=""
    while (($#)); do
      case "$1" in
        -o) out="$2"; shift ;;
        --retry|--retry-delay|--connect-timeout|--max-time|--speed-limit|--speed-time) shift ;;
        -*) ;;
        *) url="$1" ;;
      esac
      shift
    done
    f="$FAKE_BUCKET/${url##*/}"
    [[ -n "$out" && -f "$f" ]] || exit 22
    cp "$f" "$out"
    """
)

# mv across filesystems (an overlayfs lower-layer directory answers rename(2) with EXDEV): copy the
# tree to the destination, then remove the source where it stands. Every directory move is logged.
COPYING_MV = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    args=()
    for a in "$@"; do [[ "$a" == -* ]] || args+=("$a"); done
    src="${args[0]}" dst="${args[1]}"
    if [[ -d "$src" && ! -L "$src" ]]; then
      echo "$src" >> "$MV_LOG"
      cp -R "$src" "$dst" && rm -rf "$src"
      exit
    fi
    exec "$REAL_MV" "$@"
    """
)


def _archive(bucket: Path, key: str) -> None:
    src = bucket.parent / "archive-src"
    (src / "deps").mkdir(parents=True)
    (src / "deps" / "libserde.rmeta").write_bytes(os.urandom(4096))
    with tarfile.open(bucket / f"{key}.tar.gz", "w:gz") as tar:
        tar.add(src, arcname=".")


class LiveDirectoryRenameTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="r2-live-dir-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.bucket = self.tmp / "bucket"
        self.bucket.mkdir()
        _archive(self.bucket, "k1")
        curl = self.bin / "curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(0o755)
        env = {k: v for k, v in os.environ.items()
               if k not in ("GITHUB_OUTPUT", "CMUX_HOST_OBJECT_CACHE", "CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS")}
        env.update(
            PATH=f"{self.bin}:{env.get('PATH', '/usr/bin:/bin')}",
            FAKE_BUCKET=str(self.bucket),
            RUNNER_OS="Linux",
            RUNNER_ARCH="X64",
            CI_CACHE_R2_PUBLIC_URL="https://pub.example",
            CMUX_LAN_CACHE_SOCKET=str(self.tmp / "no-socket"),
        )
        self.env = env

    def test_the_live_directory_is_never_copied_aside(self) -> None:
        mv = self.bin / "mv"
        mv.write_text(COPYING_MV)
        mv.chmod(0o755)
        log = self.tmp / "mv.log"
        log.touch()
        env = dict(self.env, MV_LOG=str(log), REAL_MV=shutil.which("mv") or "/bin/mv")
        live = self.tmp / "cargo" / "registry"
        live.mkdir(parents=True)
        (live / "sentinel").write_text("before")

        out = subprocess.run(["bash", str(SCRIPT), "restore", str(live), "k1"], env=env,
                             capture_output=True, text=True, timeout=120)

        moved = [Path(line) for line in log.read_text().splitlines()]
        self.assertNotIn(live, moved,
                         "the live cache directory went through mv, which copies it and deletes it in place "
                         f"when rename(2) fails across devices; output:\n{out.stdout}{out.stderr}")
        self.assertIn("r2-cache: restored k1", out.stdout, out.stdout + out.stderr)
        self.assertTrue((live / "deps" / "libserde.rmeta").is_file())

    @unittest.skipUnless(shutil.which("unshare") and Path("/proc/filesystems").exists()
                         and "overlay" in Path("/proc/filesystems").read_text(),
                         "needs Linux with overlayfs and unshare")
    def test_a_directory_on_a_lower_overlay_layer_is_left_as_it_was(self) -> None:
        lower, upper, work, merged = (self.tmp / n for n in ("lower", "upper", "work", "merged"))
        for d in (upper, work, merged):
            d.mkdir()
        (lower / "registry" / "src").mkdir(parents=True)
        (lower / "registry" / "src" / "sentinel").write_text("image")
        probe = subprocess.run(
            ["unshare", "-rm", "sh", "-c",
             f"mount -t overlay o -o lowerdir={lower},upperdir={upper},workdir={work} {merged}"],
            capture_output=True, text=True)
        if probe.returncode != 0:
            self.skipTest(f"unprivileged overlayfs is not available: {probe.stderr.strip()}")
        script = (
            f'mount -t overlay o -o lowerdir="{lower}",upperdir="{upper}",workdir="{work}" "{merged}" || exit 90\n'
            f'bash "{SCRIPT}" restore "{merged}/registry" k1\n'
            f'echo "sentinel=$(cat "{merged}/registry/src/sentinel" 2>/dev/null)"\n'
        )
        out = subprocess.run(["unshare", "-rm", "bash", "-c", script], env=self.env,
                             capture_output=True, text=True, timeout=120)
        self.assertNotEqual(out.returncode, 90, out.stderr)
        self.assertIn("sentinel=image", out.stdout,
                      "a restore replaced a directory the kernel cannot rename, by copying and deleting it "
                      f"in place; output:\n{out.stdout}{out.stderr}")
        self.assertIn("cannot be renamed in place", out.stdout, out.stdout + out.stderr)
        self.assertNotIn("r2-cache: restored k1", out.stdout, out.stdout + out.stderr)


if __name__ == "__main__":
    unittest.main()
