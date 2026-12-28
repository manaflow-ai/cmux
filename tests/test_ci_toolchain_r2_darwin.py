#!/usr/bin/env python3
"""The nightly Macs install the pinned Bun (and Node) from the CI cache bucket, never anonymously from github.com.

Runs 45765712386 and 45756842046 (2026-11-26) failed "nightly webview checks before the signer" at Set up Bun:
oven-sh/setup-bun read github.com/oven-sh/bun/releases without a token from a self-hosted signing Mac and got
`Unexpected HTTP response: 403`. scripts/ci/toolchain-r2.sh restore ran first but was Linux-only and Freestyle-only,
so on a Mac nothing stood between setup-bun and that download.

Holds:

1. toolchain-r2.sh restore on Darwin (a fake `uname`, so this runs on Linux) with TOOLCHAIN_R2_ALL=1 puts bun at
   ~/.bun/bin/bun and node in RUNNER_TOOL_CACHE from the bucket's macOS-<arch> namespace, after checking the
   upstream archive's pin. setup-bun then finds the right version there and downloads nothing.
2. A miss, a copy that does not match its pin, or no TOOLCHAIN_R2_ALL on a non-Freestyle Mac leave the installer
   to run and exit 0.
3. `seed all` on the Linux seeder covers the Darwin pins too, each in its own platform's namespace (the archives
   are verified bytes; nothing runs them), so the Macs' keys get filled by the job that has the write credentials.
4. The real pins file holds the Darwin Bun 1.4.4 archives' upstream sha256, and every setup-bun step in nightly.yml
   comes right after a restore of the same version that runs on any runner (TOOLCHAIN_R2_ALL "1") under the same
   condition; every Node or Bun version nightly restores has its Darwin pins.
"""

from __future__ import annotations

import hashlib
import http.server
import os
import re
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path

import yaml
import concurrent.futures
import time

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "toolchain-r2.sh"
PINS = ROOT / "scripts" / "ci" / "toolchain-archives.sha256"
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"
RESTORE = re.compile(r"toolchain-r2\.sh\"? restore (node|bun) (\S+) \|\| true")
GO_DEFAULTS = "GOPROXY=https://proxy.golang.org,direct\nGOSUMDB=sum.golang.org\n"

# Upstream sha256 of the Bun 1.4.4 macOS archives (github.com/oven-sh/bun bun-v1.4.4 SHASUMS256.txt, and the zips
# themselves, downloaded and hashed 2026-11-26).
BUN_144_DARWIN = {
    "bun-v1.4.4-darwin-aarch64.zip": "c240d7f0ccb90c263a849fcdb09b7ee62630d921348ed6aafda86b9d577bc510",
    "bun-v1.4.4-darwin-x64.zip": "50a3491f73abc2fe81673171a85762d3bc2cc1680ccecadd983de99adf77977e",
}


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def whole_runtime(go_root: Path) -> None:
    (go_root / "src/runtime").mkdir(parents=True)
    (go_root / "src/runtime/proc.go").write_text("package runtime\n")


class _Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):  # noqa: D401 - silence the test server
        pass


class DarwinRestore(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp())
        t = cls.tmp
        cls.bucket = t / "bucket"
        # A fake bun 8.8.8 and node 9.9.9 for macOS arm64, packed as upstream packs them.
        (t / "b" / "bun-darwin-aarch64").mkdir(parents=True)
        bun = t / "b" / "bun-darwin-aarch64" / "bun"
        bun.write_text("#!/bin/sh\necho 8.8.8\n")
        bun.chmod(0o755)
        cls.bun_name = "bun-v8.8.8-darwin-aarch64.zip"
        with zipfile.ZipFile(t / cls.bun_name, "w") as z:
            z.write(bun, "bun-darwin-aarch64/bun")
        node_dir = t / "n" / "node-v9.9.9-darwin-arm64" / "bin"
        node_dir.mkdir(parents=True)
        (node_dir / "node").write_text("#!/bin/sh\necho v9.9.9\n")
        (node_dir / "node").chmod(0o755)
        cls.node_name = "node-v9.9.9-darwin-arm64.tar.gz"
        with tarfile.open(t / cls.node_name, "w:gz") as tf:
            tf.add(t / "n" / "node-v9.9.9-darwin-arm64", "node-v9.9.9-darwin-arm64")
        # The upstream Go tarball has a go/ root. Test both Mac cache namespaces.
        cls.go_names = {}
        for arch in ("arm64", "amd64"):
            go_dir = t / arch / "go" / "bin"
            go_dir.mkdir(parents=True)
            go = go_dir / "go"
            go.write_text(f"#!/bin/sh\necho go version go7.6.5 darwin/{arch}\n")
            go.chmod(0o755)
            (go_dir.parent / "go.env").write_text(GO_DEFAULTS)
            whole_runtime(go_dir.parent)
            name = f"go7.6.5.darwin-{arch}.tar.gz"
            cls.go_names[arch] = name
            with tarfile.open(t / name, "w:gz") as tf:
                tf.add(go_dir.parent, "go")
        # A Linux one beside them, for the seed check.
        cls.linux_name = "bun-v8.8.8-linux-x64.zip"
        shutil.copy(t / cls.bun_name, t / cls.linux_name)
        cls.sums = {n: sha256(t / n) for n in (cls.bun_name, cls.node_name, cls.linux_name, *cls.go_names.values())}
        (t / "pins").write_text("# test pins\n" + "".join(f"{s}  {n}\n" for n, s in cls.sums.items()))
        cls.put(cls.bun_name, "macOS-ARM64")
        cls.put(cls.node_name, "macOS-ARM64")
        cls.put(cls.linux_name, "Linux-X64")
        cls.put(cls.go_names["arm64"], "macOS-ARM64")
        cls.put(cls.go_names["amd64"], "macOS-X64")
        # A Rust key on this host's Linux namespace so `seed all` finds Rust held and downloads nothing.
        (t / "rust-toolchain.toml").write_text('[toolchain]\nchannel = "7.7.7"\nprofile = "minimal"\ncomponents = []\n')
        # A fake uname saying Darwin arm64.
        (t / "fakebin").mkdir()
        (t / "fakebin" / "uname").write_text(
            '#!/bin/sh\ncase "$1" in -s) echo Darwin ;; -m) echo "${FAKE_MAC_ARCH:-arm64}" ;; *) echo Darwin ;; esac\n'
        )
        (t / "fakebin" / "uname").chmod(0o755)
        handler = lambda *a, **k: _Quiet(*a, directory=str(cls.bucket), **k)  # noqa: E731
        cls.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), handler)
        cls.port = cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()

    @classmethod
    def put(cls, name: str, namespace: str, content: Path | None = None):
        objects = cls.bucket / "v1" / namespace / "objects"
        objects.mkdir(parents=True, exist_ok=True)
        with tarfile.open(objects / f"toolchain-{name}-{cls.sums[name][:16]}.tar.gz", "w:gz") as tf:
            tf.add(content or (cls.tmp / name), name)

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def run_script(self, *args: str, darwin: bool = True, prepare=None, **env: str) -> subprocess.CompletedProcess:
        home = Path(tempfile.mkdtemp(dir=self.tmp))
        self.home = home
        if prepare:
            prepare(home)
        base = {
            "PATH": (f"{self.tmp / 'fakebin'}:" if darwin else "") + "/usr/bin:/bin",
            "HOME": str(home),
            "RUNNER_OS": "macOS" if darwin else "Linux",
            "RUNNER_ARCH": "ARM64" if darwin else "X64",
            "RUNNER_NAME": "mac-mini-signer-1",
            "RUNNER_TOOL_CACHE": str(home / "tool"),
            "TOOLCHAIN_PINS_FILE": str(self.tmp / "pins"),
            "TOOLCHAIN_R2_URL": f"http://127.0.0.1:{self.port}",
            "CMUX_LAN_CACHE_SOCKET": str(self.tmp / "none.sock"),
        }
        base.update(env)
        return subprocess.run(
            ["bash", str(SCRIPT), *args], env=base, capture_output=True, text=True, timeout=120
        )

    def test_bun_restores_on_a_mac(self):
        out = self.run_script("restore", "bun", "8.8.8", TOOLCHAIN_R2_ALL="1")
        self.assertEqual(out.returncode, 0, out.stderr)
        bun = self.home / ".bun" / "bin" / "bun"
        self.assertTrue(bun.exists(), out.stdout + out.stderr)
        self.assertEqual(subprocess.run([str(bun), "--version"], capture_output=True, text=True).stdout.strip(), "8.8.8")
        self.assertIn("sha256 matches the pin", out.stdout)

    def test_node_restores_on_a_mac(self):
        out = self.run_script("restore", "node", "9.9.9", TOOLCHAIN_R2_ALL="1")
        self.assertEqual(out.returncode, 0, out.stderr)
        tool = self.home / "tool" / "node" / "9.9.9"
        self.assertTrue((tool / "arm64.complete").exists(), out.stdout + out.stderr)
        self.assertTrue((tool / "arm64" / "bin" / "node").exists())

    def test_go_restores_both_mac_arches_into_setup_go_cache(self):
        for arch, tool_arch, machine, runner_arch in (
            ("arm64", "arm64", "arm64", "ARM64"), ("amd64", "x64", "x86_64", "X64"),
        ):
            with self.subTest(arch=arch):
                out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1",
                                      FAKE_MAC_ARCH=machine, RUNNER_ARCH=runner_arch)
                self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                tool = self.home / "tool" / "go" / "7.6.5"
                self.assertTrue((tool / f"{tool_arch}.complete").exists(), out.stdout + out.stderr)
                self.assertEqual(subprocess.check_output([str(tool / tool_arch / "bin/go"), "version"], text=True).strip(),
                                 f"go version go7.6.5 darwin/{arch}")
                self.assertIn("sha256 matches the pin", out.stdout)

    def test_go_incomplete_local_store_falls_back_to_the_pinned_archive(self):
        for defaults in (None, "GOPROXY=\nGOSUMDB=\n", GO_DEFAULTS):  # the last one lost only its sources
            def prepare(home):
                store = home / ".cache/cmux-toolchains/go/7.6.5/arm64"
                (store / "bin").mkdir(parents=True)
                binary = store / "bin/go"
                binary.write_text("#!/bin/sh\necho go version go7.6.5 darwin/arm64\n")
                binary.chmod(0o755)
                if defaults is not None:
                    (store / "go.env").write_text(defaults)

            with self.subTest(defaults=defaults):
                out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", prepare=prepare)
                self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                self.assertIn("sha256 matches the pin", out.stdout)
                tool = self.home / "tool/go/7.6.5/arm64"
                self.assertEqual((tool / "go.env").read_text(), GO_DEFAULTS)
                self.assertTrue(tool.with_suffix(".complete").exists())

    def test_go_husk_in_the_tool_cache_is_set_aside_and_restored(self):
        # A CI Mac, 12-23..26: setup-go took such an entry 44 times ("GOPROXY list ... contains no entries").
        def husk(home, lost):
            tool = home / "tool/go/7.6.5/arm64"
            (tool / "bin").mkdir(parents=True)
            (tool / "bin/go").write_text("#!/bin/sh\necho go version go7.6.5 darwin/arm64\n")
            (tool / "bin/go").chmod(0o755)
            (tool / "src/runtime/cgo").mkdir(parents=True)  # the emptied folders were still there
            if lost != "go.env":
                (tool / "go.env").write_text(GO_DEFAULTS)
            if lost != "src/runtime":
                (tool / "src/runtime/proc.go").write_text("package runtime\n")
            tool.with_suffix(".complete").touch()
            old = home / "tool/.set-aside/go-7.6.5-arm64"
            old.mkdir(parents=True)
            (old / "older").touch()
        for lost in ("go.env", "src/runtime"):
            for url in ("", "http://127.0.0.1:1"):  # with the archive at hand, and with nothing to restore from
                with self.subTest(lost=lost, url=url):
                    env = {"TOOLCHAIN_R2_URL": url} if url else {}
                    out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1",
                                          prepare=lambda home: husk(home, lost), **env)
                    self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                    self.assertIn("set aside", out.stdout)
                    tool, aside = self.home / "tool/go/7.6.5/arm64", self.home / "tool/.set-aside/go-7.6.5-arm64"
                    self.assertTrue((aside / "arm64/bin/go").exists())
                    self.assertFalse((aside / "older").exists())  # one per version, never a growing pile
                    self.assertEqual(tool.exists(), not url)
                    self.assertEqual(tool.with_suffix(".complete").exists(), not url)  # else setup-go downloads it
                    if not url:
                        self.assertEqual((tool / "go.env").read_text(), GO_DEFAULTS)
                        self.assertTrue((tool / "src/runtime/proc.go").exists())

    @staticmethod
    def go_store(home: Path, whole: bool) -> Path:
        store = home / ".cache/cmux-toolchains/go/7.6.5/arm64"
        (store / "bin").mkdir(parents=True)
        (store / "bin/go").write_text("#!/bin/sh\necho go version go7.6.5 darwin/arm64\n")
        (store / "bin/go").chmod(0o755)
        if whole:
            (store / "go.env").write_text(GO_DEFAULTS)
            whole_runtime(store)
        else:
            (store / "src/runtime/cgo").mkdir(parents=True)
        return store

    def assert_whole_go(self, go_root: Path, out) -> None:
        self.assertEqual((go_root / "go.env").read_text(), GO_DEFAULTS, out.stdout + out.stderr)
        self.assertTrue((go_root / "src/runtime/proc.go").exists(), out.stdout + out.stderr)

    def cp_that(self, home: Path, script: str) -> dict[str, str]:
        """A PATH whose cp runs SCRIPT ($2 is the source, $3 the copy); cp -R is the copy where clonefile is not."""
        (home / "fakecp").mkdir()
        (home / "fakecp/cp").write_text("#!/bin/sh\n" + script)
        (home / "fakecp/cp").chmod(0o755)
        return {"PATH": f"{home / 'fakecp'}:{self.tmp / 'fakebin'}:/usr/bin:/bin"}

    @unittest.skipIf(sys.platform == "darwin", "clonefile copies there, not cp")
    def test_go_copy_that_lost_files_is_never_installed_or_saved(self):
        for lost in ("go.env", "src/runtime/proc.go"):
            for side, stored in (("$2", True), ("$3", False)):  # out of the store, and into it
                with self.subTest(lost=lost, side=side):
                    home = Path(tempfile.mkdtemp(dir=self.tmp))
                    env = self.cp_that(home, f'/bin/cp "$@" || exit 1\ncase "{side}" in */cmux-toolchains/*) '
                                             f'rm "$3/{lost}" ;; esac\n')
                    store = home / ".cache/cmux-toolchains/go/7.6.5/arm64"
                    if stored:
                        self.go_store(home, whole=True)
                    out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", HOME=str(home),
                                          RUNNER_TOOL_CACHE=str(home / "tool"), **env)
                    self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                    self.assertIn("sha256 matches the pin", out.stdout)
                    self.assert_whole_go(home / "tool/go/7.6.5/arm64", out)
                    self.assertTrue((home / "tool/go/7.6.5/arm64.complete").exists())
                    self.assertEqual(sorted(p.name for p in store.parent.iterdir()), ["arm64"] if stored else [])
                    if stored:
                        self.assert_whole_go(store, out)

    def test_go_half_store_is_replaced_and_serves_the_next_runner(self):
        def prepare(home):
            self.go_store(home, whole=False)
            old = home / ".cache/cmux-toolchains/go/.set-aside/go-7.6.5-arm64"
            old.mkdir(parents=True)
            (old / "older").touch()
        out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", prepare=prepare)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        home, stores = self.home, self.home / ".cache/cmux-toolchains/go"
        self.assert_whole_go(stores / "7.6.5/arm64", out)
        self.assertEqual([p.name for p in (stores / ".set-aside").iterdir()], ["go-7.6.5-arm64"])
        self.assertTrue((stores / ".set-aside/go-7.6.5-arm64/bin/go").exists())
        self.assertFalse((stores / ".set-aside/go-7.6.5-arm64/older").exists())
        out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", HOME=str(home),
                              RUNNER_TOOL_CACHE=str(home / "tool2"), TOOLCHAIN_R2_URL="http://127.0.0.1:1")
        self.assertIn("from local store", out.stdout, out.stderr)
        self.assert_whole_go(home / "tool2/go/7.6.5/arm64", out)

    @unittest.skipIf(sys.platform == "darwin", "clonefile copies there, not cp")
    def test_go_store_entry_another_runner_saved_meanwhile_stays(self):
        for half in (True, False):
            with self.subTest(half=half):
                home = Path(tempfile.mkdtemp(dir=self.tmp))
                if half:
                    self.go_store(home, whole=False)
                winner = home / "winner/.cache/cmux-toolchains/go/7.6.5/arm64"
                self.go_store(home / "winner", whole=True)
                (winner / "winner").touch()
                entry = home / ".cache/cmux-toolchains/go/7.6.5/arm64"
                env = self.cp_that(home, f'case "$3" in {entry}*)\n  [ ! -e {entry} ] || mv {entry} {home}/loser\n'
                                         f'  mv {winner} {entry} ;;\nesac\nexec /bin/cp "$@"\n')
                out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", HOME=str(home),
                                      RUNNER_TOOL_CACHE=str(home / "tool"), **env)
                self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                self.assert_whole_go(home / "tool/go/7.6.5/arm64", out)
                self.assertTrue((entry / "winner").exists(), out.stdout + out.stderr)
                self.assertEqual([p.name for p in entry.parent.iterdir()], ["arm64"])
                self.assertFalse((home / ".cache/cmux-toolchains/go/.set-aside/go-7.6.5-arm64").exists())

    def test_go_two_runners_at_once_leave_one_whole_store_entry(self):
        home = Path(tempfile.mkdtemp(dir=self.tmp))
        self.go_store(home, whole=False)
        outs: list = [None] * 4

        def runner(k: int) -> None:
            outs[k] = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", HOME=str(home),
                                      RUNNER_TOOL_CACHE=str(home / f"tool{k}"))
        threads = [threading.Thread(target=runner, args=(k,)) for k in range(len(outs))]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        stores = home / ".cache/cmux-toolchains/go"
        for k, out in enumerate(outs):
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assert_whole_go(home / f"tool{k}/go/7.6.5/arm64", out)
        self.assert_whole_go(stores / "7.6.5/arm64", outs[0])
        self.assertEqual([p.name for p in (stores / "7.6.5").iterdir()], ["arm64"])
        self.assertFalse((stores / ".set-aside/go-7.6.5-arm64/go.env").exists())  # the half one, never a whole one

    def test_go_warm_cache_and_partial_cache_are_left_alone(self):
        def prepare(home):
            tool = home / "tool" / "go" / "7.6.5"
            (tool / "arm64").mkdir(parents=True)
            (tool / "arm64" / "owner").write_text("keep")
        for complete in (True, False):
            def setup(home):
                prepare(home)
                if complete:
                    (home / "tool" / "go" / "7.6.5" / "arm64.complete").touch()
                    (home / "tool/go/7.6.5/arm64/go.env").write_text(GO_DEFAULTS)
                    whole_runtime(home / "tool/go/7.6.5/arm64")
            with self.subTest(complete=complete):
                out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1", prepare=setup,
                                      TOOLCHAIN_R2_URL="http://127.0.0.1:1")
                self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                tool = self.home / "tool" / "go" / "7.6.5"
                self.assertEqual((tool / "arm64" / "owner").read_text(), "keep")
                self.assertEqual((tool / "arm64.complete").exists(), complete)
                self.assertNotIn("fetched", out.stdout)
                if complete:
                    self.assertIn("is in the tool cache", out.stdout)

    def test_go_rejects_bad_bytes_and_unpinned_versions(self):
        bad = self.tmp / "bad-go"
        bad.write_bytes(b"tampered")
        name = self.go_names["arm64"]
        self.put(name, "macOS-ARM64", bad)
        try:
            out = self.run_script("restore", "go", "7.6.5", TOOLCHAIN_R2_ALL="1")
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertIn("does not match its pin", out.stdout)
            self.assertFalse((self.home / "tool" / "go" / "7.6.5").exists())
        finally:
            self.put(name, "macOS-ARM64")
        out = self.run_script("restore", "go", "7.6.6", TOOLCHAIN_R2_ALL="1")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("no pin", out.stdout)

    def test_node_restores_on_a_self_hosted_mac_without_opt_in(self):
        # Run 46245088990: setup-node on a self-hosted Mac hit the installation API rate limit.
        out = self.run_script("restore", "node", "9.9.9", RUNNER_ENVIRONMENT="self-hosted")
        self.assertEqual(out.returncode, 0, out.stderr)
        tool = self.home / "tool" / "node" / "9.9.9"
        self.assertTrue((tool / "arm64.complete").exists(), out.stdout + out.stderr)

    def test_github_hosted_mac_is_left_alone(self):
        out = self.run_script("restore", "node", "9.9.9", RUNNER_ENVIRONMENT="github-hosted")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("not a Freestyle or self-hosted runner", out.stdout)
        self.assertFalse((self.home / "tool" / "node" / "9.9.9").exists())

    def test_mac_without_opt_in_is_left_alone(self):
        out = self.run_script("restore", "bun", "8.8.8")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("not a Freestyle or self-hosted runner", out.stdout)
        # No bun is put there; only the directory setup-bun's own mkdir wants.
        self.assertFalse((self.home / ".bun" / "bin" / "bun").exists())
        self.assertTrue((self.home / ".bun" / "bin").is_dir())

    def test_dangling_bun_link_gets_its_target_back(self):
        # base autofix 46214877420 (a cloud Mac): setup-bun's mkdir of ~/.bun/bin answered ENOENT.
        out = self.run_script("restore", "bun", "8.8.8", prepare=lambda h: (h / ".bun").symlink_to(h / "gone" / "bun-home"))
        gone = self.home / "gone" / "bun-home"
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("which was gone; made it again", out.stdout)
        self.assertTrue((self.home / ".bun").is_symlink())
        self.assertTrue((gone / "bin").is_dir())

    def test_miss_and_bad_copy_leave_setup_bun_to_run(self):
        out = self.run_script("restore", "bun", "8.8.8", TOOLCHAIN_R2_ALL="1", TOOLCHAIN_R2_URL="http://127.0.0.1:1")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("no cached", out.stdout)
        self.assertFalse((self.home / ".bun" / "bin" / "bun").exists())
        out = self.run_script("restore", "bun", "8.8.9", TOOLCHAIN_R2_ALL="1")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("no pin", out.stdout)
        bad = self.tmp / "bad" / self.bun_name
        bad.parent.mkdir(exist_ok=True)
        bad.write_text("tampered")
        self.put(self.bun_name, "macOS-ARM64", bad)
        try:
            out = self.run_script("restore", "bun", "8.8.8", TOOLCHAIN_R2_ALL="1")
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertIn("does not match its pin", out.stdout)
            self.assertFalse((self.home / ".bun" / "bin" / "bun").exists())
        finally:
            self.put(self.bun_name, "macOS-ARM64")

    def test_seed_all_on_linux_covers_the_darwin_pins(self):
        machine = os.uname().machine
        triple = {"x86_64": "x86_64-unknown-linux-gnu", "aarch64": "aarch64-unknown-linux-gnu"}.get(machine)
        if os.uname().sysname != "Linux" or triple is None:
            self.skipTest("the seeder is Linux")
        ns = "Linux-X64" if machine == "x86_64" else "Linux-ARM64"
        rkey = f"toolchain-rust-7.7.7-{triple}-minimal--v1"
        objects = self.bucket / "v1" / ns / "objects"
        objects.mkdir(parents=True, exist_ok=True)
        with tarfile.open(objects / f"{rkey}.tar.gz", "w:gz") as tf:
            tf.add(self.tmp / "rust-toolchain.toml", "x")
        creds = dict(AWS_ACCESS_KEY_ID="x", AWS_SECRET_ACCESS_KEY="x", CI_CACHE_R2_ENDPOINT="x", CI_CACHE_R2_BUCKET="x")
        out = self.run_script(
            "seed", "all", str(self.tmp / "rust-toolchain.toml"), darwin=False,
            RUNNER_ARCH="X64" if machine == "x86_64" else "ARM64", **creds,
        )
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        for name in (self.bun_name, self.node_name, self.linux_name, *self.go_names.values()):
            self.assertIn(f"already holds toolchain-{name}-", out.stdout, out.stdout + out.stderr)


    def test_restore_go_reuses_persistent_local_store_without_network_and_exports_gomodcache(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tc1 = root / "tc1"
            go_store = root / "go-store"
            gh_env = root / "github_env"
            gh_env.write_text("")
            go_mod = root / "go.mod"
            go_mod.write_text("module example.com/test\n\ngo 1.25.0\ntoolchain go1.26.10\n")
            resident = root / "resident-tools" / "go-1.26.10" / "bin"
            resident.mkdir(parents=True)
            go_bin = resident / "go"
            go_bin.write_text("#!/bin/sh\necho 'go version go1.26.10 darwin/arm64'\n")
            go_bin.chmod(0o755)
            (resident.parent / "go.env").write_text(GO_DEFAULTS)
            whole_runtime(resident.parent)
            env = {
                **os.environ,
                "PATH": f"{self.tmp / 'fakebin'}:{os.environ.get('PATH', '')}",
                "RUNNER_OS": "macOS",
                "RUNNER_ARCH": "ARM64",
                "RUNNER_TOOL_CACHE": str(tc1),
                "TOOLCHAIN_R2_ALL": "1",
                "TOOLCHAIN_R2_URL": "",
                "TOOLCHAIN_GO_STORE": str(go_store),
                "TOOLCHAIN_RESIDENT_GO_ROOT": str(root / "resident-tools"),
                "GITHUB_ENV": str(gh_env),
                "HOME": str(root / "home"),
            }
            env.pop("GOMODCACHE", None)
            (root / "home").mkdir()
            res = subprocess.run(
                ["bash", str(SCRIPT), "restore", "go", str(go_mod)],
                env=env, capture_output=True, text=True, check=True,
            )
            self.assertIn("from local store", res.stdout)
            self.assertTrue((tc1 / "go/1.26.10/arm64.complete").is_file())
            self.assertTrue((tc1 / "go/1.26.10/arm64/bin/go").is_file())
            self.assertIn("GOMODCACHE=", gh_env.read_text())


class RealPinsAndNightlyWiring(unittest.TestCase):
    def test_pins_hold_the_darwin_bun_archives(self):
        pins = {}
        for line in PINS.read_text().splitlines():
            if line and not line.startswith("#"):
                digest, name = line.split()
                pins[name] = digest
        for name, digest in BUN_144_DARWIN.items():
            self.assertEqual(pins.get(name), digest, name)
        data = yaml.safe_load(NIGHTLY.read_text())
        for job, body in data["jobs"].items():
            for step in body.get("steps") or []:
                m = RESTORE.search(str(step.get("run", "")))
                if not m:
                    continue
                kind, version = m.groups()
                for arch in ("aarch64", "x64") if kind == "bun" else ("arm64", "x64"):
                    name = f"bun-v{version}-darwin-{arch}.zip" if kind == "bun" else f"node-v{version}-darwin-{arch}.tar.gz"
                    self.assertIn(name, pins, f"{job}: nightly restores {kind} {version} but has no pin for {name}")

    def test_every_nightly_setup_bun_follows_a_restore_any_runner_takes(self):
        data = yaml.safe_load(NIGHTLY.read_text())
        seen = 0
        for job, body in data["jobs"].items():
            steps = body.get("steps") or []
            for index, step in enumerate(steps):
                uses = str(step.get("uses", ""))
                m = RESTORE.search(str(step.get("run", "")))
                if m:
                    self.assertEqual(
                        str((step.get("env") or {}).get("TOOLCHAIN_R2_ALL", "")), "1",
                        f"{job}: the restore of {m.group(1)} {m.group(2)} skips non-Freestyle runners (the Macs)",
                    )
                if "oven-sh/setup-bun@" not in uses:
                    continue
                seen += 1
                version = str((step.get("with") or {}).get("bun-version", "")).strip()
                prev = steps[index - 1] if index else {}
                m = RESTORE.search(str(prev.get("run", "")))
                self.assertTrue(m and m.group(1) == "bun", f"{job}: setup-bun step {index} has no bun restore before it")
                self.assertEqual(m.group(2).strip("'\""), version, f"{job}: restore and setup-bun disagree on the version")
                self.assertEqual(prev.get("if"), step.get("if"), f"{job}: the restore runs under another condition")
        self.assertGreaterEqual(seen, 5)






def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_threaded_case(item):
    cls, method_name = item
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    bucket_mutators = {
        "test_go_rejects_bad_bytes_and_unpinned_versions",
        "test_miss_and_bad_copy_leave_setup_bun_to_run",
        "test_seed_all_on_linux_covers_the_darwin_pins",
    }
    darwin_names = list(loader.getTestCaseNames(DarwinRestore))
    parallel_work = [(DarwinRestore, m) for m in darwin_names if m not in bucket_mutators]
    parallel_work += [(RealPinsAndNightlyWiring, m) for m in loader.getTestCaseNames(RealPinsAndNightlyWiring)]
    serial_work = [(DarwinRestore, m) for m in darwin_names if m in bucket_mutators]
    workers = min(len(parallel_work), min(_available_cpus(), 4))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    DarwinRestore.setUpClass()
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_threaded_case, parallel_work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
        for item in serial_work:
            ran, fails, errs, sk, xf, xp = _run_one_threaded_case(item)
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        DarwinRestore.tearDownClass()

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n" + err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n" + err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + f"\nRan {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK\n" if ok else f"FAILED (failures={len(all_failures)}, errors={len(all_errors)})\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_CI_TOOLCHAIN_R2_DARWIN_SERIAL") != "1"
        and _available_cpus() > 1
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
