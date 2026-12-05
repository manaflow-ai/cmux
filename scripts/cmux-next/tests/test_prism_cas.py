"""Prism's content-addressed store (scripts/ci/prism-cas.sh): nightly inputs read by hash before the network.

Run 47442234064 (2026-12-04) published nothing because the signing runner's proxy to github.com died while the
notices step fetched the remote browser host source. These check that a stored source is read with no remote at
all, that what the store returns is checked against its key, and that a miss falls through to the fetch.
"""
import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
CAS = ROOT / "scripts/ci/prism-cas.sh"
RBH = ROOT / "scripts/cmux-next/lib/rbh-source.sh"
NOTICES = ROOT / "scripts/cmux-next/generate-third-party-notices.sh"
PATHS = ["cmux-tui/Cargo.toml", "cmux-tui/crates"]
GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main"]


class PrismCas(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="prism-cas-test."))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.store = self.tmp / "store"
        self.store.mkdir()
        self.env = {**os.environ, "PRISM_CAS_URL": f"file://{self.store}", "ORIGIN_NET_TRIES": "1",
                    "ORIGIN_NET_SLEEP_S": "0"}
        for var in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "PRISM_CAS_OFF"):
            self.env.pop(var, None)
        self.repo = self.tmp / "repo"
        (self.repo / "cmux-tui/crates/host").mkdir(parents=True)
        (self.repo / "other").mkdir()
        (self.repo / "cmux-tui/Cargo.toml").write_text("[workspace]\n")
        (self.repo / "cmux-tui/crates/host/lib.rs").write_text("one\n")
        (self.repo / "other/big.bin").write_bytes(os.urandom(200_000))
        self.git("init", "-q", str(self.repo))
        self.git("-C", str(self.repo), "add", "-A")
        self.git("-C", str(self.repo), "commit", "-qm", "one")
        self.rev = self.git("-C", str(self.repo), "rev-parse", "HEAD").strip()

    def git(self, *args):
        return subprocess.check_output([*GIT, *args], text=True, env=self.env)

    def cas(self, *args, check=True):
        return subprocess.run(["bash", str(CAS), *map(str, args)], capture_output=True, text=True, env=self.env,
                              check=check)

    def store_pack(self, data=None):
        key = self.cas("git-key", self.rev, *PATHS).stdout.strip()
        _, rev, digest = key.split(":")
        dest = self.store / "prism-cas/v1/git" / rev / f"{digest}.pack"
        dest.parent.mkdir(parents=True, exist_ok=True)
        if data is None:
            self.cas("git-pack", self.repo, self.rev, *PATHS, dest)
        else:
            dest.write_bytes(data)
        return key, dest

    def test_git_get_reads_only_the_named_paths_with_no_remote(self):
        self.store_pack()
        out = self.tmp / "out.git"
        got = self.cas("git-get", self.rev, out, *PATHS, check=False)
        self.assertEqual(got.returncode, 0, got.stderr)
        fetch_head = subprocess.check_output(["git", "-C", str(out), "rev-parse", "FETCH_HEAD"], text=True).strip()
        self.assertEqual(fetch_head, self.rev)
        listing = subprocess.check_output(
            f"git -C {out} archive FETCH_HEAD {' '.join(PATHS)} | tar -t", shell=True, text=True)
        self.assertIn("cmux-tui/crates/host/lib.rs", listing)
        big = self.git("-C", str(self.repo), "rev-parse", "HEAD:other/big.bin").strip()
        missing = subprocess.run(["git", "-C", str(out), "cat-file", "-e", big], capture_output=True)
        self.assertNotEqual(missing.returncode, 0, "the pack carried a path nobody asked for")

    def test_a_damaged_pack_is_a_miss(self):
        _, dest = self.store_pack()
        data = bytearray(dest.read_bytes())
        data[len(data) // 2] ^= 0xFF
        dest.write_bytes(bytes(data))
        got = self.cas("git-get", self.rev, self.tmp / "bad.git", *PATHS, check=False)
        self.assertEqual(got.returncode, 1, got.stderr)

    def test_a_pack_without_the_commit_is_a_miss(self):
        other = self.tmp / "other.pack"
        # A valid pack of the right paths, but of a different commit.
        (self.repo / "cmux-tui/crates/host/lib.rs").write_text("two\n")
        self.git("-C", str(self.repo), "commit", "-qam", "two")
        self.cas("git-pack", self.repo, "HEAD", *PATHS, other)
        self.store_pack(other.read_bytes())
        got = self.cas("git-get", self.rev, self.tmp / "wrong.git", *PATHS, check=False)
        self.assertEqual(got.returncode, 1, got.stderr)

    def test_sha256_get_checks_the_bytes(self):
        body = b"zig-0.15.2.tar.xz bytes\n"
        key = "sha256:" + hashlib.sha256(body).hexdigest()
        dest = self.store / "prism-cas/v1/sha256" / key.split(":")[1]
        dest.parent.mkdir(parents=True)
        dest.write_bytes(body)
        out = self.tmp / "got"
        self.assertEqual(self.cas("get", key, out, check=False).returncode, 0)
        self.assertEqual(out.read_bytes(), body)
        dest.write_bytes(b"something else\n")
        self.assertEqual(self.cas("get", key, self.tmp / "got2", check=False).returncode, 1)
        self.assertFalse((self.tmp / "got2").exists())

    def test_put_without_credentials_stores_nothing_and_says_so(self):
        f = self.tmp / "f"
        f.write_bytes(b"x")
        key = self.cas("key-of", f).stdout.strip()
        got = self.cas("put", key, f, check=False)
        self.assertEqual(got.returncode, 3)
        self.assertIn("AWS_ACCESS_KEY_ID is not set", got.stderr)

    def test_rbh_fetch_source_reads_the_store_before_a_dead_remote(self):
        self.store_pack()
        shallow_root = self.tmp / "root"
        self.git("init", "-q", str(shallow_root))
        script = f'set -euo pipefail; source "{ROOT}/scripts/cmux-next/lib/origin-net.sh"; source "{RBH}"; ' \
                 f'rbh_fetch_source "{shallow_root}" "{self.tmp}/rbh.git" {self.rev} "file://{self.tmp}/gone"; ' \
                 f'rbh_cas_has {self.rev}'
        got = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=self.env)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("content-addressed store", got.stdout)
        head = subprocess.check_output(["git", "-C", str(self.tmp / "rbh.git"), "rev-parse", "FETCH_HEAD"], text=True)
        self.assertEqual(head.strip(), self.rev)

    def test_rbh_fetch_source_falls_through_on_a_miss(self):
        root = self.tmp / "root"
        self.git("init", "-q", str(root))
        script = f'set -euo pipefail; source "{ROOT}/scripts/cmux-next/lib/origin-net.sh"; source "{RBH}"; ' \
                 f'rbh_fetch_source "{root}" "{self.tmp}/rbh.git" {self.rev} "file://{self.repo}"'
        env = {**self.env}
        got = subprocess.run(["bash", "-c", f"git -C {self.repo} config uploadpack.allowAnySHA1InWant true; {script}"],
                             capture_output=True, text=True, env=env)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("not in the store", got.stderr)

    def test_notices_skip_the_tag_check_only_when_the_source_needs_no_network(self):
        text = NOTICES.read_text()
        self.assertIn('if ((tag_status == 2)) && { [[ -d "$rbh_src" ]] || rbh_cas_has "$rbh_rev"; }; then', text)
        self.assertLess(text.index('rbh_src="$CACHE/cmux-rbh-src-$rbh_rev"'), text.index("rbh_cas_has"))


if __name__ == "__main__":
    unittest.main()
