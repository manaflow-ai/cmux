#!/usr/bin/env python3
"""scripts/ci/ios_ffi_cache.py: the simulator step reuses a verified FFI build instead of rebuilding it.

2026-10-29: every cmux-next-ios-sim.sh step built CmuxMobileLinkFFI.xcframework from a fresh
checkout, 285 s of a ~350 s build phase on an AWS M4 Pro, though the FFI's inputs changed in 6 of
1846 feat-cmux-next commits over three days. Run: python3 -I THIS.
"""
import contextlib
import json
import multiprocessing
import multiprocessing.util
import shutil
import re
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
import importlib.util
import hashlib
import http.server
import io
import tarfile
import threading
import time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

# tests/git_fixture_env.py turns off git's background maintenance in the temp repos; loaded by path for python3 -I.
_git_fixture_env = importlib.util.spec_from_file_location(
    "git_fixture_env", pathlib.Path(__file__).resolve().with_name("git_fixture_env.py"))
git_fixture_env = importlib.util.module_from_spec(_git_fixture_env)
_git_fixture_env.loader.exec_module(git_fixture_env)

ROOT = pathlib.Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/ios_ffi_cache.py"
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"
XCF = "cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"
SWIFT = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"


def sh(cwd, *args):
    return subprocess.run(list(args), cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


_FFI_REPO_TEMPLATE = None


def _get_ffi_repo_template():
    global _FFI_REPO_TEMPLATE
    if _FFI_REPO_TEMPLATE is not None:
        return _FFI_REPO_TEMPLATE
    base = pathlib.Path(tempfile.mkdtemp(prefix="cmux-ios-ffi-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=base, pid=owner_pid: shutil.rmtree(p, ignore_errors=True) if os.getpid() == pid else None,
        exitpriority=0,
    )
    origin = base / "origin"
    origin.mkdir()
    sh(origin, "git", "init", "-q", "-b", "feat-cmux-next")
    sh(origin, "git", "config", "uploadpack.allowFilter", "true")
    sh(origin, "git", "config", "user.email", "t@example.com")
    sh(origin, "git", "config", "user.name", "t")
    write(origin / "cmux-next-ios/rust/Cargo.toml", "[workspace]\n")
    write(origin / "cmux-next-ios/rust/Cargo.lock", "# lock\n")
    write(origin / "cmux-next-ios/rust/.gitignore", "/target\n")
    write(origin / "cmux-tui/crates/cmux-wg/src/lib.rs", "pub fn wg() {}\n")
    write(origin / "cmux-tui/crates/unrelated/src/lib.rs", "pub fn u() {}\n")
    write(origin / SWIFT, "// committed bindings\n")
    sh(origin, "git", "add", "-A")
    sh(origin, "git", "commit", "-q", "-m", "base")
    checkout = base / "checkout"
    sh(base, "git", "clone", "-q", str(origin), str(checkout))
    sh(checkout, "git", "config", "user.email", "t@example.com")
    sh(checkout, "git", "config", "user.name", "t")
    _FFI_REPO_TEMPLATE = (origin, checkout)
    return _FFI_REPO_TEMPLATE


class FFIRepoCase(unittest.TestCase):
    """A landed repository, a step's checkout of it and a worker cache (no tests of its own)."""

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        # The landed repository (feat-cmux-next) and a step's checkout of it, cloned from a shared template.
        tpl_origin, tpl_checkout = _get_ffi_repo_template()
        self.origin = self.tmp / "origin"
        self.checkout = self.tmp / "checkout"
        shutil.copytree(tpl_origin, self.origin, symlinks=True)
        shutil.copytree(tpl_checkout, self.checkout, symlinks=True)
        cfg = self.checkout / ".git" / "config"
        raw = cfg.read_text(encoding="utf-8")
        updated = raw.replace(str(tpl_origin), str(self.origin))
        assert updated != raw, f"failed to rewrite origin URL in {cfg}"
        cfg.write_text(updated, encoding="utf-8")
        self.cache = self.tmp / "cache"
        self.work = self.tmp / "work"
        self.work.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_IOS_FFI_", "CMUX_CI_CACHE_DIR"))}
        self.env.update({
            "CMUX_CI_CACHE_DIR": str(self.cache),
            "CMUX_IOS_FFI_TOOLCHAIN": "rustc 1.91.0\nXcode 26.6",
            "CMUX_IOS_FFI_PATH_PACKAGES": "cmux-next-ios/rust/crates/cmux-mobile-link-ffi\ncmux-tui/crates/cmux-wg",
            "CMUX_IOS_FFI_TRUSTED_URL": "file://" + str(self.origin),
            "CARGO_HOME": str(self.tmp / "cargo-home-default"),  # the host's own config never leaks in
            "CMUX_IOS_FFI_SEED_URL": "",  # no R2 seed tier, except in SeedTierTest (never the real edge)
        })

    def commit(self, repo, msg):
        sh(repo, "git", "add", "-A")
        sh(repo, "git", "commit", "-q", "-m", msg)

    def run_helper(self, *args, env=None):
        return subprocess.run([sys.executable, "-I", str(HELPER), *args], env=env or self.env,
                              capture_output=True, text=True)

    def key(self):
        p = self.run_helper("key", str(self.checkout), str(self.work / "inputs.json"))
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout.strip()

    def build(self, marker="built"):
        """What build-xcframework.sh leaves: the xcframework and regenerated bindings."""
        write(self.checkout / XCF / "Info.plist", "<plist/>\n")
        write(self.checkout / XCF / "ios-arm64-simulator/F.framework/F", marker)
        write(self.checkout / SWIFT, "// generated " + marker + "\n")

    def probe_and_store(self):
        p = self.run_helper("probe", str(self.work / "inputs.json"), str(self.work / "tip.json"))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        return self.run_helper("store", str(self.checkout), str(self.work / "inputs.json"), str(self.work / "tip.json"))


class FFICacheTest(FFIRepoCase):
    def test_landed_build_is_stored_then_restored(self):
        key = self.key()
        self.assertEqual(len(key), 64)
        self.assertEqual(self.run_helper("restore", str(self.checkout), key).returncode, 1)  # miss
        self.build()
        p = self.probe_and_store()
        self.assertIn("stored", p.stdout, p.stdout + p.stderr)
        entry = self.cache / "ios-ffi" / key
        manifest = json.loads((entry / "manifest.json").read_text())
        self.assertEqual(manifest["key"], key)
        self.assertEqual(manifest["trusted"]["branch"], "feat-cmux-next")
        self.assertIs(manifest["landed"], True)
        # A later step on the same sources: a hit installs exactly the stored build.
        sh(self.checkout, "git", "checkout", "-q", "--", ".")
        sh(self.checkout, "rm", "-rf", "cmux-next-ios/CmuxMobileKit/Frameworks")
        self.assertEqual(self.key(), key)
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("hit", p.stdout)
        self.assertEqual((self.checkout / XCF / "ios-arm64-simulator/F.framework/F").read_text(), "built")
        self.assertEqual((self.checkout / SWIFT).read_text(), "// generated built\n")
        self.assertTrue((entry / "used").exists())

    def test_a_simulator_only_build_is_never_stored(self):
        # build-xcframework.sh --simulator-only (the ios fast verdict's Mac fallback) builds one slice under the same
        # input key as the full framework; stored, a worker, the fleet store or the R2 seed would hand it to a reader
        # that needs the device slice too.
        key = self.key()
        self.build()
        write(self.checkout / XCF / "simulator-only", "ios-arm64-simulator only\n")
        p = self.probe_and_store()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("not stored, a simulator-only build", p.stdout)
        self.assertFalse((self.cache / "ios-ffi" / key).exists())
        # The full build of the same inputs is stored as before.
        (self.checkout / XCF / "simulator-only").unlink()
        p = self.probe_and_store()
        self.assertIn("stored", p.stdout, p.stdout + p.stderr)
        self.assertTrue((self.cache / "ios-ffi" / key / "manifest.json").is_file())

    def test_key_follows_inputs_and_toolchain_only(self):
        key = self.key()
        write(self.checkout / "cmux-tui/crates/unrelated/src/lib.rs", "pub fn u2() {}\n")
        self.commit(self.checkout, "unrelated")
        self.assertEqual(self.key(), key)
        write(self.checkout / "cmux-tui/crates/cmux-wg/src/lib.rs", "pub fn wg2() {}\n")
        self.commit(self.checkout, "path package")
        changed = self.key()
        self.assertNotEqual(changed, key)
        env = dict(self.env, CMUX_IOS_FFI_TOOLCHAIN="rustc 1.92.0\nXcode 26.6")
        p = self.run_helper("key", str(self.checkout), str(self.work / "i2.json"), env=env)
        self.assertNotIn(p.stdout.strip(), (key, changed))

    def test_uncommitted_input_has_no_key(self):
        write(self.checkout / "cmux-next-ios/rust/Cargo.lock", "# edited\n")
        p = self.run_helper("key", str(self.checkout), str(self.work / "inputs.json"))
        self.assertEqual(p.returncode, 3)

    def test_branch_build_is_stored_under_its_own_key_and_serves_only_its_inputs(self):
        landed_key = self.key()
        write(self.checkout / "cmux-tui/crates/cmux-wg/src/lib.rs", "pub fn branch() {}\n")
        self.commit(self.checkout, "branch")
        key = self.key()
        self.assertNotEqual(key, landed_key)
        self.build("branch")
        p = self.probe_and_store()
        self.assertIn("stored %s (branch build, inputs differ from feat-cmux-next" % key[:12], p.stdout,
                      p.stdout + p.stderr)
        self.assertIn("cmux-tui/crates/cmux-wg", p.stdout)
        entry = self.cache / "ios-ffi" / key
        manifest = json.loads((entry / "manifest.json").read_text())
        self.assertIs(manifest["landed"], False)
        self.assertIsNone(manifest["trusted"])
        # The same branch rebuilt: a hit installs the branch's own build.
        sh(self.checkout, "rm", "-rf", "cmux-next-ios/CmuxMobileKit/Frameworks")
        sh(self.checkout, "git", "checkout", "-q", "--", ".")
        self.assertEqual(self.key(), key)
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertEqual((self.checkout / XCF / "ios-arm64-simulator/F.framework/F").read_text(), "branch")
        # Other inputs (the landed ones) never get the branch's build: their key misses.
        self.assertEqual(self.run_helper("restore", str(self.checkout), landed_key).returncode, 1)

    def test_branch_build_without_a_tip_is_still_stored(self):
        key = self.key()
        self.build()
        p = self.run_helper("store", str(self.checkout), str(self.work / "inputs.json"), str(self.work / "no-tip.json"))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("stored %s (branch build, no feat-cmux-next tip" % key[:12], p.stdout)
        self.assertIs(json.loads((self.cache / "ios-ffi" / key / "manifest.json").read_text())["landed"], False)

    def test_failed_publish_is_an_error_not_a_quiet_success(self):
        key = self.key()
        self.build()
        p = self.run_helper("probe", str(self.work / "inputs.json"), str(self.work / "tip.json"))
        self.assertEqual(p.returncode, 0, p.stderr)
        # A file holds the key's path: the rename of the new entry onto it fails, and no entry
        # stands there, so this is not the benign "another step published it first" race.
        (self.cache / "ios-ffi").mkdir(parents=True)
        (self.cache / "ios-ffi" / key).write_text("not an entry")
        p = self.run_helper("store", str(self.checkout), str(self.work / "inputs.json"), str(self.work / "tip.json"))
        self.assertEqual(p.returncode, 5, p.stdout + p.stderr)
        self.assertIn("could not publish", p.stderr)

    def test_tampered_entry_is_dropped(self):
        key = self.key()
        self.build()
        self.assertIn("stored", self.probe_and_store().stdout)
        entry = self.cache / "ios-ffi" / key
        (entry / "payload" / XCF / "ios-arm64-simulator/F.framework/F").write_text("other")
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 6)
        self.assertIn("dropped", p.stdout)
        self.assertFalse(entry.exists())

    def test_entry_for_another_key_is_dropped(self):
        key = self.key()
        self.build()
        self.probe_and_store()
        other = "0" * 64
        (self.cache / "ios-ffi" / key).rename(self.cache / "ios-ffi" / other)
        p = self.run_helper("restore", str(self.checkout), other)
        self.assertEqual(p.returncode, 6)
        self.assertIn("another key", p.stdout)

    def test_no_cache_dir_builds_as_before(self):
        env = {k: v for k, v in self.env.items() if k != "CMUX_CI_CACHE_DIR"}
        self.assertEqual(self.run_helper("key", str(self.checkout), str(self.work / "i.json"), env=env).returncode, 3)
        self.assertEqual(self.run_helper("restore", str(self.checkout), "a" * 64, env=env).returncode, 1)

    def test_key_follows_build_settings(self):
        key = self.key()
        env = dict(self.env, RUSTFLAGS="-C opt-level=0")
        p = self.run_helper("key", str(self.checkout), str(self.work / "i3.json"), env=env)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotEqual(p.stdout.strip(), key)

    def test_key_follows_every_cargo_and_rust_setting_but_not_locations(self):
        key = self.key()
        def key_with(**extra):
            p = self.run_helper("key", str(self.checkout), str(self.work / "ix.json"), env=dict(self.env, **extra))
            self.assertEqual(p.returncode, 0, p.stderr)
            return p.stdout.strip()
        for name, value in (("CARGO_PROFILE_RELEASE_CODEGEN_UNITS", "1"), ("CARGO_PROFILE_RELEASE_PANIC", "abort"),
                            ("CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS", "-Copt-level=1"),
                            ("CC_aarch64_apple_ios", "/opt/cc"), ("RUSTUP_TOOLCHAIN", "nightly"),
                            ("RANLIB", "/opt/ranlib"), ("ARFLAGS", "crsD"), ("RANLIB_aarch64-apple-ios", "x"),
                            ("ARFLAGS_aarch64_apple_ios_sim", "x"), ("CRATE_CC_NO_DEFAULTS", "1"),
                            ("TARGET_CFLAGS", "-O0"), ("HOST_CC", "/opt/hcc")):
            self.assertNotEqual(key_with(**{name: value}), key, name)
        self.assertEqual(key_with(CARGO_TARGET_DIR=str(self.tmp / "t"), CARGO_BUILD_JOBS="3"), key)

    def test_key_follows_cargo_home_config_content(self):
        home = self.tmp / "cargo-home"
        home.mkdir()
        key = self.key()
        p = self.run_helper("key", str(self.checkout), str(self.work / "ih.json"), env=dict(self.env, CARGO_HOME=str(home)))
        self.assertEqual(p.stdout.strip(), key)  # where CARGO_HOME is does not matter
        (home / "config.toml").write_text("[profile.release]\nopt-level = 1\n")
        p = self.run_helper("key", str(self.checkout), str(self.work / "ih.json"), env=dict(self.env, CARGO_HOME=str(home)))
        self.assertNotEqual(p.stdout.strip(), key)  # what its config says does

    def test_failed_key_command_is_exit_4_not_a_quiet_no_key(self):
        env = {k: v for k, v in self.env.items() if k != "CMUX_IOS_FFI_PATH_PACKAGES"}
        env["PATH"] = str(self.tmp / "no-cargo")  # cargo metadata cannot run
        p = subprocess.run([sys.executable, "-I", str(HELPER), "key", str(self.checkout), str(self.work / "i.json")],
                           env=env, capture_output=True, text=True)
        self.assertIn(p.returncode, (4, 5), p.stderr)
        self.assertNotEqual(p.returncode, 3)

    def test_prune_waits_for_no_restore_and_skips_while_one_copies(self):
        sys.path.insert(0, str(HELPER.parent))
        try:
            import ios_ffi_cache as m
        finally:
            sys.path.pop(0)
        root = self.tmp / "lockcache"
        old = root / ("a" * 64)
        (old / "payload").mkdir(parents=True)
        (old / "manifest.json").write_text("{}")
        os.utime(old / "manifest.json", (1, 1))  # unused for decades: prunable
        with m.cache_lock(root, exclusive=False):  # a restore is copying
            self.assertEqual(m.prune(root), [])
            self.assertTrue(old.exists())
        self.assertEqual(m.prune(root), [old.name])
        self.assertFalse(old.exists())

    def test_store_keeps_the_cache_bounded(self):
        root = self.cache / "ios-ffi"
        root.mkdir(parents=True)
        now = __import__("time").time()
        ages = {}
        keep = int(re.search(r"^KEEP_ENTRIES = (\d+)", HELPER.read_text(), re.M).group(1))
        for i in range(keep + 3):
            name = "%064x" % (i + 1)
            entry = root / name[:64]
            (entry / "payload").mkdir(parents=True)
            (entry / "manifest.json").write_text("{}")
            age = 2 * 3600 + i * 3600  # idle two hours and up: none busy
            os.utime(entry / "manifest.json", (now - age, now - age))
            ages[entry.name] = age
        busy = root / ("e" * 64)
        (busy / "payload").mkdir(parents=True)
        (busy / "manifest.json").write_text("{}")
        old_busy = now - 30 * 86400
        os.utime(busy / "manifest.json", (old_busy, old_busy))
        (busy / "used").write_text("1\n")  # restored a minute ago: never pruned mid-copy
        stale = root / ("f" * 64)
        (stale / "payload").mkdir(parents=True)
        (stale / "manifest.json").write_text("{}")
        os.utime(stale / "manifest.json", (now - 8 * 86400, now - 8 * 86400))
        key = self.key()
        self.build()
        p = self.probe_and_store()
        self.assertIn("stored", p.stdout, p.stdout + p.stderr)
        self.assertIn("pruned", p.stdout)
        left = sorted(d.name for d in root.iterdir() if d.is_dir() and not d.name.startswith("."))
        self.assertIn(key, left)
        self.assertIn(busy.name, left)
        self.assertNotIn(stale.name, left)
        # The new entry, the busy one, and the KEEP_ENTRIES - 2 most recently used of the rest.
        newest = sorted(ages, key=ages.get)[:keep - 2]
        self.assertEqual(sorted(left), sorted([key, busy.name] + newest))

    def test_simulator_step_uses_the_cache(self):
        text = SCRIPT.read_text()
        self.assertIn("ffi_cache=(python3 -I scripts/ci/ios_ffi_cache.py)", text)
        for word in ('"${ffi_cache[@]}" key ', '"${ffi_cache[@]}" restore ', '"${ffi_cache[@]}" probe ',
                     '"${ffi_cache[@]}" store ', "build-xcframework.sh", "- FFI: "):
            self.assertTrue(word in text, "cmux-next-ios-sim.sh lacks " + word)
        # A hit is the only path that skips the build.
        hit = text.index('"${ffi_cache[@]}" restore ')
        self.assertLess(hit, text.index('"${ffi_cache[@]}" build '))

    def ffi_block(self):
        text = SCRIPT.read_text()
        start = text.index("ffi_cache=(python3 -I scripts/ci/ios_ffi_cache.py)")
        end = text.index('note "- FFI: ', start)
        return text[start:text.index("\n", end) + 1]

    def run_block(self, helper_body=None, build_body='mkdir -p "$(dirname "$0")/../../CmuxMobileKit/Frameworks"; echo built >> "$OUT"'):
        """Run the FFI section with a stub build and an optional stub cache helper."""
        fake = pathlib.Path(tempfile.mkdtemp(dir=self.tmp, prefix="fake."))
        helper = fake / "scripts/ci/ios_ffi_cache.py"
        if helper_body is None:
            helper.parent.mkdir(parents=True)
            helper.symlink_to(HELPER)  # The real helper resolves its imports next to its source.
        else:
            write(helper, helper_body)
        write(fake / "cmux-next-ios/rust/scripts/build-xcframework.sh", build_body + "\n")
        work = fake / ".build/ios-sim"
        work.mkdir(parents=True)
        out = fake / "calls.txt"
        prog = ("set -euo pipefail\ntrap 'echo ERR line $LINENO >&2' ERR\n"
                'root="$PWD"; work="$PWD/.build/ios-sim"; t0=$SECONDS; summary="$work/SUMMARY.md"\n'
                "note() { printf '%s\\n' \"$*\" | tee -a \"$summary\"; }\n" + self.ffi_block()
                + 'echo "HOW=$ffi_how"\n')
        env = dict(self.env, OUT=str(out))
        p = subprocess.run(["bash", "-c", prog], cwd=fake, env=env, capture_output=True, text=True)
        calls = out.read_text() if out.exists() else ""
        summary = (work / "SUMMARY.md").read_text() if (work / "SUMMARY.md").exists() else ""
        return p, calls, summary

    def test_broken_helper_is_loud_and_the_step_builds(self):
        p, calls, summary = self.run_block("import sys; sys.stderr.write('Traceback: boom\\n'); sys.exit(7)\n")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("built", calls)
        self.assertIn("warning: ios-ffi cache: key failed (exit 7)", p.stderr)
        self.assertIn("Traceback: boom", p.stderr)
        self.assertIn("FFI cache warning: key failed (exit 7)", summary)
        self.assertIn("HOW=built", p.stdout)

    def test_mangled_key_is_refused(self):
        # A key that is not 64 hex characters (a truncated or rewritten sha) is never used.
        p, calls, summary = self.run_block(
            "import sys\nif sys.argv[1] == 'key': print('6bcdfbbe')\nelse: sys.exit(0)\n")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("built", calls)
        self.assertIn("not a sha256", summary)
        self.assertIn("HOW=built", p.stdout)

    def test_hit_without_outputs_builds(self):
        p, calls, summary = self.run_block("import sys\nif sys.argv[1] == 'key': print('a' * 64)\nelse: sys.exit(0)\n")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("built", calls)
        self.assertIn("restore reported a hit but left no", summary)

    def test_failed_probe_is_loud(self):
        helper = ("import os, sys\nif sys.argv[1] == 'key': print('a' * 64)\n"
                  "elif sys.argv[1] == 'probe': sys.exit(1)\n"
                  "elif sys.argv[1] == 'store': open(os.environ['OUT'], 'a').write('store %s\\n' % os.path.exists(sys.argv[4]))\n"
                  "else: sys.exit(1)\n")
        p, calls, summary = self.run_block(helper)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("built", calls)
        self.assertIn("probe of the feat-cmux-next tip failed, stored as a branch build", summary)
        # The build is still stored, with no tip file: the helper records it as a branch build.
        self.assertIn("store False", calls)

    def test_dropped_entry_and_tool_failure_are_loud(self):
        for code, word in ((6, "restore failed (exit 6)"), (4, "key failed (exit 4)")):
            sub = "restore" if code == 6 else "key"
            helper = ("import sys\nif sys.argv[1] == 'key' and %r != 'key': print('a' * 64)\n"
                      "elif sys.argv[1] == %r: sys.exit(%d)\nelse: sys.exit(1)\n") % (sub, sub, code)
            p, calls, summary = self.run_block(helper)
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            self.assertIn(word, summary)

    def test_no_key_builds_quietly(self):
        # The real helper's build runs the command and writes its exit code; a no-key step is quiet.
        p, calls, summary = self.run_block(
            "import subprocess, sys\nif sys.argv[1] != 'build': sys.exit(3)\n"
            "rc = subprocess.call(sys.argv[4:]); open(sys.argv[3], 'w').write('%d\\n' % rc); sys.exit(rc)\n")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("built", calls)
        self.assertNotIn("warning", p.stderr + summary)
        self.assertIn("HOW=built", p.stdout)

    def test_warm_build_runs_in_a_slot_and_its_failure_fails_the_step(self):
        build = 'mkdir -p "$(dirname "$0")/../../CmuxMobileKit/Frameworks"; echo "built in $CARGO_TARGET_DIR" >> "$OUT"'
        p, calls, summary = self.run_block(build_body=build)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("built in %s" % (self.cache / "ios-ffi-target/0"), calls)
        self.assertIn("ios-ffi target: slot 0 (cold)", summary)
        p, calls, summary = self.run_block(build_body="exit 5")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("CmuxMobileLinkFFI.xcframework build failed", p.stderr)

    def test_build_slots_trim_and_toolchain(self):
        import importlib.util as iu
        spec = iu.spec_from_file_location("ios_ffi_cache_t", HELPER)
        m = iu.module_from_spec(spec)
        spec.loader.exec_module(m)
        os.environ["CMUX_IOS_FFI_PATH_PACKAGES"] = self.env["CMUX_IOS_FFI_PATH_PACKAGES"]
        self.addCleanup(os.environ.pop, "CMUX_IOS_FFI_PATH_PACKAGES", None)
        write(self.checkout / "cmux-tui/crates/cmux-wg/Cargo.toml", '[package]\nname = "cmux-wg"\n')
        self.assertEqual(m.local_crates(self.checkout), {"cmux_wg"})
        self.assertEqual(m.crate_of("libcmux_wg-0123abcd.rlib"), "cmux_wg")
        self.assertEqual(m.crate_of("cmux-wg-0123abcd"), "cmux_wg")
        self.assertEqual(m.crate_of(".cargo-lock"), "")
        slot = self.tmp / "slot"
        deps = slot / "aarch64-apple-ios/release/deps"
        fp = slot / "aarch64-apple-ios/release/.fingerprint"
        for f in ("libcmux_wg-old.rlib", "libcmux_wg-new.rlib", "libtokio-aaaa.rlib"):
            write(deps / f, "x")
        (fp / "cmux-wg-old").mkdir(parents=True)
        (fp / "cmux-wg-new").mkdir(parents=True)
        old = 1000.0
        for f in (deps / "libcmux_wg-old.rlib", deps / "libtokio-aaaa.rlib", fp / "cmux-wg-old"):
            os.utime(f, (old, old))
        removed, _ = m.trim_target(slot, self.checkout, started=2000.0)
        self.assertEqual(removed, 2)
        self.assertEqual(sorted(os.listdir(deps)), ["libcmux_wg-new.rlib", "libtokio-aaaa.rlib"])
        self.assertEqual(os.listdir(fp), ["cmux-wg-new"])
        # A crate this build did not rebuild keeps its artifacts.
        os.utime(deps / "libcmux_wg-new.rlib", (old, old))
        self.assertEqual(m.trim_target(slot, self.checkout, started=2000.0)[0], 0)
        # Past the cap the slot is emptied, its toolchain stamp kept.
        write(slot / "toolchain.txt", "tc")
        m.TARGET_CAP_BYTES = 1
        m.trim_target(slot, self.checkout, started=2000.0)
        self.assertEqual(os.listdir(slot), ["toolchain.txt"])
        # A new toolchain empties the slot; a busy slot sends the next build to slot 1.
        os.environ["CMUX_CI_CACHE_DIR"] = str(self.cache)
        self.addCleanup(os.environ.pop, "CMUX_CI_CACHE_DIR", None)
        os.environ["CMUX_IOS_FFI_TOOLCHAIN"] = "tc1"
        self.addCleanup(os.environ.pop, "CMUX_IOS_FFI_TOOLCHAIN", None)
        m.TARGET_CAP_BYTES = 1 << 40
        rc_file = self.tmp / "rc"
        s0 = self.cache / "ios-ffi-target/0"
        self.assertEqual(m.build(self.checkout, str(rc_file), ["sh", "-c", 'touch "$CARGO_TARGET_DIR/artifact"']), 0)
        self.assertTrue((s0 / "artifact").exists())
        self.assertEqual(rc_file.read_text(), "0\n")
        os.environ["CMUX_IOS_FFI_TOOLCHAIN"] = "tc2"
        self.assertEqual(m.build(self.checkout, str(rc_file), ["sh", "-c", "exit 4"]), 4)
        self.assertEqual(rc_file.read_text(), "4\n")
        self.assertFalse((s0 / "artifact").exists())
        self.assertEqual((s0 / "toolchain.txt").read_text(), "tc2")
        import fcntl
        with open(self.cache / "ios-ffi-target/0.lock", "a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            out = subprocess.run([sys.executable, "-I", str(HELPER), "build", str(self.checkout), str(rc_file),
                                  "sh", "-c", 'echo "dir=$CARGO_TARGET_DIR"'], env=dict(self.env, CMUX_IOS_FFI_TOOLCHAIN="tc2"),
                                 capture_output=True, text=True).stdout
        self.assertIn("slot 1 (cold)", out)
        self.assertIn("dir=%s" % (self.cache / "ios-ffi-target/1"), out)

    def test_failed_build_fails_the_step(self):
        p, calls, summary = self.run_block("import sys; sys.exit(3)\n", build_body="exit 5")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("CmuxMobileLinkFFI.xcframework build failed", p.stderr)


RESTORE = ROOT / "cmux-next-ios/rust/scripts/restore-ios-patch-lock.sh"
BUILD = ROOT / "cmux-next-ios/rust/scripts/build-xcframework.sh"

LOCK = 'version = 4\n\n[[package]]\nname = "nix"\nversion = "0.26.4"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n'
PATCHED = 'version = 4\n\n[[package]]\nname = "nix"\nversion = "0.26.4"\n'
NEWER = LOCK + '\n[[package]]\nname = "zstd"\nversion = "0.13.4"\n'


def sh_quiet(cwd, *args):
    subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True)


class FakeController:
    """The controller's component index and artifact store as a step reads them (GET only)."""

    def __init__(self):
        self.entries = {}  # key -> {"manifest", "files": [{"name","sha256","size"}], "worker"}
        self.blobs = {}    # "sha256:<hex>" -> bytes
        self.gets = []
        self.claims = {}   # key -> {"job", "worker"}: the controller's build claims (components_claim.go)
        self.claim_calls = []  # (method, key, job or wait)
        self.on_wait = None  # called at a waiting claim read of a claimed key (the holder publishes meanwhile)
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def answer(self, code, obj):
                body = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def claim_state(self, key):
                if key in owner.entries:
                    return {"state": "present"}
                if key in owner.claims:
                    return dict(owner.claims[key], state="claimed")
                return {"state": "free"}

            def do_POST(self):
                key = self.path.split("/")[5]
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                owner.claim_calls.append(("POST", key, body["job"]))
                assert hashlib.sha256(body["manifest"].encode()).hexdigest() == key, "the claim's manifest is its key"
                state = self.claim_state(key)
                if state["state"] == "free" or owner.claims.get(key, {}).get("job") == body["job"]:
                    owner.claims[key] = {"job": body["job"], "worker": "this-worker"}
                    return self.answer(200, dict(owner.claims[key], state="mine"))
                return self.answer(409, state)

            def do_DELETE(self):
                key = self.path.split("/")[5]
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                owner.claim_calls.append(("DELETE", key, body["job"]))
                if owner.claims.get(key, {}).get("job") == body["job"]:
                    del owner.claims[key]
                    return self.answer(200, {"state": "free"})
                return self.answer(409, self.claim_state(key))

            def do_GET(self):
                owner.gets.append(self.path)
                body, code = b"", 404
                path, _, query = self.path.partition("?")
                if path.startswith("/v1/components/dev/ios-ffi/") and path.endswith("/claim"):
                    key = path.split("/")[5]
                    wait = dict(q.split("=", 1) for q in query.split("&") if "=" in q).get("wait", "0")
                    owner.claim_calls.append(("GET", key, wait))
                    if wait != "0" and key in owner.claims and key not in owner.entries:
                        if owner.on_wait:
                            owner.on_wait(key)
                        else:
                            time.sleep(min(float(wait), 0.25))  # the controller holds a waiting read
                    return self.answer(200, self.claim_state(key))
                if self.path.startswith("/v1/components/dev/ios-ffi/"):
                    key = self.path.rsplit("/", 1)[1]
                    if key in owner.entries:
                        body, code = json.dumps(owner.entries[key]).encode(), 200
                elif self.path.startswith("/v1/artifacts/") and self.path.endswith("/url"):
                    digest = self.path.split("/")[3]
                    if digest in owner.blobs:
                        url = "http://127.0.0.1:%d/blob/%s" % (owner.port, digest)
                        body, code = json.dumps({"url": url}).encode(), 200
                elif self.path.startswith("/blob/"):
                    digest = self.path.split("/", 2)[2]
                    if digest in owner.blobs:
                        body, code = owner.blobs[digest], 200
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    @property
    def url(self):
        return "http://127.0.0.1:%d" % self.port

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def publish(self, out_dir, worker="aws-m4pro-2", tamper=None):
        """What the worker does with a step's component-outputs/ios-ffi/<key>/ after the step."""
        key = out_dir.name
        files = []
        for f in sorted(out_dir.iterdir()):
            if f.name == "manifest.json":
                continue
            data = f.read_bytes()
            digest = "sha256:" + hashlib.sha256(data).hexdigest()
            files.append({"name": f.name, "sha256": digest, "size": len(data)})
            self.blobs[digest] = data if tamper != f.name else data[:-1] + b"X"
        self.entries[key] = {"manifest": (out_dir / "manifest.json").read_text(), "files": files, "worker": worker}


class FleetTierTest(FFIRepoCase):
    """2026-11-27: the cache was per worker. 44 simulator steps missed in 15 h (31,407 s of FFI builds) and 13 of
    those misses were keys another worker had already built (a2b7b418 missed on 5 hosts). A step now reads the
    fleet's component store on a local miss, and its fresh build goes to the store through the worker."""

    def setUp(self):
        super().setUp()
        self.controller = FakeController()
        self.addCleanup(self.controller.close)
        self.job = self.tmp / "job"
        self.job.mkdir()
        self.env.update({"CMUX_CI_CONTROLLER": self.controller.url, "CI_JOB_DIR": str(self.job)})

    def build_on_worker_a(self):
        key = self.key()
        self.build("worker-a")
        p = self.probe_and_store()
        self.assertIn("stored", p.stdout, p.stdout + p.stderr)
        return key

    def worker_b(self):
        """Another worker: its own cache, its own fresh checkout of the same commit."""
        env = dict(self.env, CMUX_CI_CACHE_DIR=str(self.tmp / "cache-b"), CI_JOB_DIR=str(self.tmp / "job-b"))
        checkout = self.tmp / "checkout-b"
        sh(self.tmp, "git", "clone", "-q", str(self.origin), str(checkout))
        return env, checkout

    def test_a_fresh_build_is_exported_for_the_fleet_store_under_its_content_key(self):
        self.env["CARGO_REGISTRIES_PRIVATE_TOKEN"] = "s3cr3t-value"
        key = self.build_on_worker_a()
        out = self.job / "component-outputs" / "ios-ffi" / key
        # Every step can read a fleet manifest: build settings are there as hashes, never as values.
        self.assertNotIn(b"s3cr3t-value", (out / "manifest.json").read_bytes())
        self.assertIn("CARGO_REGISTRIES_PRIVATE_TOKEN", json.loads((out / "manifest.json").read_text())["env"])
        out = self.job / "component-outputs" / "ios-ffi" / key
        self.assertTrue(out.is_dir(), list(self.job.rglob("*")))
        manifest = (out / "manifest.json").read_bytes()
        # The controller accepts an entry only when sha256(manifest) is its key and the manifest names its component.
        self.assertEqual(hashlib.sha256(manifest).hexdigest(), key)
        m = json.loads(manifest)
        self.assertEqual(m["name"], "ios-ffi")
        self.assertTrue(m["v"])
        self.assertEqual(sorted(p.name for p in out.iterdir()),
                         ["CmuxMobileLinkFFI.swift", "CmuxMobileLinkFFI.xcframework.tar", "manifest.json"])
        with tarfile.open(out / "CmuxMobileLinkFFI.xcframework.tar") as tar:
            names = sorted(tar.getnames())
            self.assertIn("CmuxMobileLinkFFI.xcframework/Info.plist", names)
            self.assertTrue(all(t.mtime == 0 and t.uid == 0 for t in tar.getmembers()), "deterministic archive")

    def test_another_worker_restores_the_fleet_entry_verified(self):
        key = self.build_on_worker_a()
        self.controller.publish(self.job / "component-outputs" / "ios-ffi" / key)
        env, checkout = self.worker_b()
        p = self.run_helper("key", str(checkout), str(self.tmp / "inputs-b.json"), env=env)
        self.assertEqual(p.stdout.strip(), key, p.stderr)
        p = self.run_helper("restore", str(checkout), key, env=env)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("hit", p.stdout)
        self.assertIn("fleet", p.stdout)
        self.assertEqual((checkout / XCF / "ios-arm64-simulator/F.framework/F").read_text(), "worker-a")
        self.assertEqual((checkout / SWIFT).read_text(), "// generated worker-a\n")
        # Installed into worker B's own cache: its next step hits locally, without the controller.
        self.assertTrue((self.tmp / "cache-b" / "ios-ffi" / key / "manifest.json").is_file())
        gets = len(self.controller.gets)
        sh(checkout, "rm", "-rf", "cmux-next-ios/CmuxMobileKit/Frameworks")
        self.assertEqual(self.run_helper("restore", str(checkout), key, env=env).returncode, 0)
        self.assertEqual(len(self.controller.gets), gets)
        # A restored entry is not exported again: only a build this step made goes to the store.
        self.assertFalse((self.tmp / "job-b" / "component-outputs").exists())

    def test_bytes_that_do_not_match_the_index_are_a_miss(self):
        key = self.build_on_worker_a()
        self.controller.publish(self.job / "component-outputs" / "ios-ffi" / key, tamper="CmuxMobileLinkFFI.xcframework.tar")
        env, checkout = self.worker_b()
        p = self.run_helper("restore", str(checkout), key, env=env)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("does not match", p.stdout + p.stderr)
        self.assertFalse((checkout / XCF).exists())
        self.assertFalse((self.tmp / "cache-b" / "ios-ffi" / key).exists())

    def test_an_entry_whose_manifest_is_not_its_key_is_a_miss(self):
        key = self.build_on_worker_a()
        self.controller.publish(self.job / "component-outputs" / "ios-ffi" / key)
        self.controller.entries[key]["manifest"] += " "
        env, checkout = self.worker_b()
        p = self.run_helper("restore", str(checkout), key, env=env)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertFalse((checkout / XCF).exists())

    def test_an_archive_that_escapes_or_links_is_refused(self):
        key = self.build_on_worker_a()
        out = self.job / "component-outputs" / "ios-ffi" / key
        for bad in ("../../escape", "CmuxMobileLinkFFI.xcframework/link"):
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w") as tar:
                info = tarfile.TarInfo(bad)
                if bad.endswith("link"):
                    info.type, info.linkname = tarfile.SYMTYPE, "/etc/passwd"
                    tar.addfile(info)
                else:
                    info.size = 1
                    tar.addfile(info, io.BytesIO(b"x"))
            (out / "CmuxMobileLinkFFI.xcframework.tar").write_bytes(buf.getvalue())
            self.controller.publish(out)
            env, checkout = self.worker_b()
            p = self.run_helper("restore", str(checkout), key, env=env)
            self.assertEqual(p.returncode, 1, bad + ": " + p.stdout + p.stderr)
            self.assertFalse((self.tmp / "escape").exists())
            self.assertFalse((self.tmp / "cache-b" / "ios-ffi" / key).exists())
            shutil.rmtree(checkout)

    def test_remote_off_neither_reads_nor_exports(self):
        self.env["CMUX_CI_COMPONENT_REMOTE"] = "0"
        key = self.build_on_worker_a()
        self.assertFalse((self.job / "component-outputs").exists())
        env, checkout = self.worker_b()
        self.assertEqual(self.run_helper("restore", str(checkout), key, env=env).returncode, 1)
        self.assertEqual(self.controller.gets, [])


class ClaimTest(FFIRepoCase):
    """2026-11-28: after the fleet tier went live, 5 of the 6 repeat FFI builds in 8.6 h were steps that missed one
    key at the same time on different workers, and each built it. A step that misses claims the key at the
    controller; a step that finds it claimed waits for the holder's entry (a bounded time) instead of building."""

    worker_b = FleetTierTest.worker_b

    def setUp(self):
        super().setUp()
        self.controller = FakeController()
        self.addCleanup(self.controller.close)
        self.job = self.tmp / "job"
        self.job.mkdir()
        self.env.update({"CMUX_CI_CONTROLLER": self.controller.url, "CI_JOB_DIR": str(self.job)})
        # A worker that publishes a ready output while the step runs tells the step it may claim (components_ready.go).
        self.env.update({"CMUX_CI_JOB_ID": "job-a", "CMUX_CI_COMPONENT_EARLY": "1"})

    def restore(self, checkout, key, env, inputs):
        return self.run_helper("restore", str(checkout), key, str(inputs), env=env)

    def test_the_first_step_that_misses_claims_the_key_and_marks_its_export_ready(self):
        key = self.key()
        p = self.restore(self.checkout, key, self.env, self.work / "inputs.json")
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("claimed", p.stdout)
        self.assertEqual(self.controller.claims[key]["job"], "job-a")
        self.build("worker-a")
        self.assertIn("stored", self.probe_and_store().stdout)
        out = self.job / "component-outputs" / "ios-ffi"
        # The marker comes after the finished output: the worker spools only a marked one while the step runs.
        self.assertTrue((out / key / "manifest.json").is_file())
        self.assertTrue((out / (key + ".ready")).is_file(), sorted(p.name for p in out.iterdir()))

    def test_a_step_that_finds_the_key_claimed_waits_for_the_entry_and_does_not_build(self):
        key = self.key()
        self.build("worker-a")
        self.assertIn("stored", self.probe_and_store().stdout)
        published = self.job / "component-outputs" / "ios-ffi" / key
        self.controller.claims[key] = {"job": "job-x", "worker": "aws-m4pro-2"}
        self.controller.on_wait = lambda k: (self.controller.publish(published), self.controller.claims.pop(k))
        env, checkout = self.worker_b()
        env["CMUX_CI_JOB_ID"] = "job-b"
        p = self.run_helper("key", str(checkout), str(self.tmp / "inputs-b.json"), env=env)
        p = self.restore(checkout, key, env, self.tmp / "inputs-b.json")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("waiting", p.stdout)
        self.assertIn("hit %s (fleet store" % key[:12], p.stdout)
        self.assertEqual((checkout / SWIFT).read_text(), "// generated worker-a\n")
        self.assertNotIn(("POST", key, "job-b"), self.controller.claim_calls[1:], "it claimed while another held it")

    def test_the_wait_is_bounded_and_then_the_step_builds_it_too(self):
        key = self.key()
        self.controller.claims[key] = {"job": "job-x", "worker": "aws-m4pro-2"}
        env = dict(self.env, CMUX_IOS_FFI_CLAIM_WAIT="1")
        p = self.restore(self.checkout, key, env, self.work / "inputs.json")
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("building it too", p.stdout)
        self.assertEqual(self.controller.claims[key]["job"], "job-x")

    def test_when_the_holder_ends_without_an_entry_the_waiter_claims_and_builds(self):
        key = self.key()
        self.controller.claims[key] = {"job": "job-x", "worker": "aws-m4pro-2"}
        self.controller.on_wait = lambda k: self.controller.claims.pop(k)  # its step failed
        p = self.restore(self.checkout, key, self.env, self.work / "inputs.json")
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual(self.controller.claims[key]["job"], "job-a")

    def test_a_step_on_an_older_worker_waits_but_never_claims(self):
        key = self.key()
        env = {k: v for k, v in self.env.items() if k not in ("CMUX_CI_JOB_ID", "CMUX_CI_COMPONENT_EARLY")}
        p = self.restore(self.checkout, key, env, self.work / "inputs.json")
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual([c[0] for c in self.controller.claim_calls], ["GET"])
        self.assertEqual(self.controller.claims, {})

    def test_a_holder_whose_build_is_not_stored_releases_its_claim(self):
        key = self.key()
        self.assertEqual(self.restore(self.checkout, key, self.env, self.work / "inputs.json").returncode, 1)
        self.assertIn(key, self.controller.claims)
        self.build("worker-a")
        write(self.checkout / "cmux-tui/crates/cmux-wg/src/lib.rs", "pub fn changed() {}\n")  # inputs changed mid-build
        p = self.probe_and_store()
        self.assertIn("not stored", p.stdout)
        self.assertNotIn(key, self.controller.claims)
        self.assertIn(("DELETE", key, "job-a"), self.controller.claim_calls)

    def test_a_step_that_cannot_write_its_job_dir_still_records_and_releases_its_claim(self):
        # 2026-11-28 probe: on lent workers the step runs as another user and $CI_JOB_DIR is the worker's
        # ("claim of 4e0686530131 not recorded ([Errno 13] Permission denied: .../.ios-ffi-claim')"), so a holder
        # whose build stored nothing never released its claim. component-outputs/ is the step's own (export writes it).
        (self.job / "component-outputs" / "ios-ffi").mkdir(parents=True)
        self.job.chmod(0o555)
        self.addCleanup(self.job.chmod, 0o755)
        key = self.key()
        p = self.restore(self.checkout, key, self.env, self.work / "inputs.json")
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertNotIn("not recorded", p.stdout)
        self.build("worker-a")
        write(self.checkout / "cmux-tui/crates/cmux-wg/src/lib.rs", "pub fn changed() {}\n")  # nothing is stored
        self.probe_and_store()
        self.assertIn(("DELETE", key, "job-a"), self.controller.claim_calls)

    def test_remote_off_never_claims(self):
        key = self.key()
        env = dict(self.env, CMUX_CI_COMPONENT_REMOTE="0")
        self.assertEqual(self.restore(self.checkout, key, env, self.work / "inputs.json").returncode, 1)
        self.assertEqual(self.controller.claim_calls, [])

    def test_the_simulator_step_passes_its_inputs_to_restore(self):
        self.assertIn('"${ffi_cache[@]}" restore "$root" "$ffi_key" "$work/ffi-inputs.json"', SCRIPT.read_text())


def zstd_bytes(data):
    exe = shutil.which("zstd") or next((p for p in ("/opt/homebrew/bin/zstd",) if os.access(p, os.X_OK)), None)
    if exe:
        return subprocess.run([exe, "-q", "-c"], input=data, capture_output=True, check=True).stdout
    try:
        from compression import zstd
    except ImportError:
        return None
    return zstd.compress(data)


def key_python():
    """An interpreter with tomllib for ios_link_ffi_key.py, as seed_key picks it."""
    if sys.version_info >= (3, 11):
        return sys.executable
    return next((p for p in ("/opt/homebrew/bin/python3", "/usr/local/bin/python3") if os.access(p, os.X_OK)), None)


class SeedTierTest(FFIRepoCase):
    """2026-11-29, Leo: "can we do faster iphone builds?" His phone's try step at 1e45d133 missed the worker and fleet
    tiers and built the FFI for 394 s, while ios-link-ffi-cache-seed.yml had put that exact xcframework in R2 17
    minutes earlier. A miss of both tiers now reads the seed under ios_link_ffi_key.py's key of the step's HEAD."""

    def setUp(self):
        super().setUp()
        if key_python() is None:
            self.skipTest("ios_link_ffi_key.py needs tomllib (Python 3.11+)")
        self.controller = FakeController()  # the fleet store, empty: every step misses it
        self.addCleanup(self.controller.close)
        self.job = self.tmp / "job"
        self.job.mkdir()
        # What ios_link_ffi_key.py walks: the FFI crate, its path dependency, the fixed files.
        write(self.checkout / "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml",
              '[package]\nname = "cmux-mobile-link-ffi"\n[dependencies]\n'
              'cmux-wg = { path = "../../../../cmux-tui/crates/cmux-wg" }\n')
        write(self.checkout / "cmux-tui/crates/cmux-wg/Cargo.toml", '[package]\nname = "cmux-wg"\n')
        write(self.checkout / "cmux-tui/rust-toolchain.toml", '[toolchain]\nchannel = "1.91.0"\n')
        write(self.checkout / "cmux-next-ios/rust/scripts/build-xcframework.sh", "#!/bin/bash\n")
        self.commit(self.checkout, "ffi crate")
        self.objects = {}
        self.gets = []
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                owner.gets.append(self.path)
                body = owner.objects.get(self.path.rsplit("/", 1)[1])
                self.send_response(200 if body is not None else 404)
                self.send_header("Content-Length", str(len(body or b"")))
                self.end_headers()
                self.wfile.write(body or b"")

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.env.update({"CMUX_CI_CONTROLLER": self.controller.url, "CI_JOB_DIR": str(self.job),
                         "CMUX_IOS_FFI_SEED_URL": "http://127.0.0.1:%d/v1/any/objects/" % server.server_address[1]})

    def narrow_key(self):
        return sh(self.checkout, key_python(), "-I", str(ROOT / "scripts/ci/ios_link_ffi_key.py"))

    def seed(self, members=None):
        """What r2-cache.sh save leaves: the xcframework's contents, rooted at ./, zstd-compressed."""
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as tar:
            for name, data in (members or [("./Info.plist", b"<plist seed/>"),
                                           ("./ios-arm64/F.framework/F", b"seeded")]):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        data = zstd_bytes(buf.getvalue())
        if data is None:
            self.skipTest("no zstd command or module")
        self.objects["cmux-next-ios-link-ffi-xcf-fleet-v1-%s.tar.zst" % self.narrow_key()] = data

    def test_a_miss_of_both_tiers_installs_the_seed_and_keeps_the_checked_in_bindings(self):
        key = self.key()
        self.seed()
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("R2 seed " + self.narrow_key()[:12], p.stdout)
        self.assertEqual((self.checkout / XCF / "Info.plist").read_bytes(), b"<plist seed/>")
        self.assertEqual((self.checkout / XCF / "ios-arm64/F.framework/F").read_bytes(), b"seeded")
        self.assertEqual((self.checkout / SWIFT).read_text(), "// committed bindings\n")
        # A local entry now: the next step on this worker hits without the edge, and nothing goes to the fleet store.
        gets = len(self.gets)
        sh(self.checkout, "rm", "-rf", "cmux-next-ios/CmuxMobileKit/Frameworks")
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertEqual(len(self.gets), gets)
        self.assertFalse((self.job / "component-outputs").exists())

    def test_no_seed_is_a_miss(self):
        key = self.key()
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("no R2 seed", p.stdout)
        self.assertFalse((self.checkout / XCF).exists())

    def test_edited_bindings_never_take_the_seed(self):
        key = self.key()  # the wide key does not name the bindings: the seed's key does
        self.seed()
        write(self.checkout / SWIFT, "// edited\n")
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertEqual(self.gets, [])
        self.assertFalse((self.checkout / XCF).exists())

    def test_a_seed_that_escapes_is_refused(self):
        key = self.key()
        self.seed([("./Info.plist", b"x"), ("../../escape", b"x")])
        p = self.run_helper("restore", str(self.checkout), key)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("not used", p.stdout)
        self.assertFalse((self.tmp / "escape").exists())
        self.assertFalse((self.cache / "ios-ffi" / key).exists())

    def test_remote_off_never_reads_the_seed(self):
        key = self.key()
        self.seed()
        env = dict(self.env, CMUX_CI_COMPONENT_REMOTE="0")
        self.assertEqual(self.run_helper("restore", str(self.checkout), key, env=env).returncode, 1)
        self.assertEqual(self.gets, [])


class RestorePatchLock(unittest.TestCase):
    """A build-xcframework.sh killed mid-build (a CI step timeout reaps it without its EXIT trap) left Cargo.lock
    patched, and the next `cargo fetch --locked` failed "cannot update the lock file" (cmux#49999's ios job,
    2026-11-26). restore-ios-patch-lock.sh, which both entry points run first, puts the checked-in lock back."""
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.ws = self.tmp / "cmux-next-ios/rust"
        (self.ws / "scripts").mkdir(parents=True)
        shutil.copy(RESTORE, self.ws / "scripts" / RESTORE.name)
        self.lock = self.ws / "Cargo.lock"
        self.saved = self.ws / "target/ios-patches/Cargo.lock.orig"
        sh_quiet(self.tmp, "git", "init", "-q")
        sh_quiet(self.tmp, "git", "config", "user.email", "t@example.com")
        sh_quiet(self.tmp, "git", "config", "user.name", "t")

    def commit_lock(self, text):
        self.lock.write_text(text)
        sh_quiet(self.tmp, "git", "add", "-A")
        sh_quiet(self.tmp, "git", "commit", "-qm", "lock")

    def save(self, text):
        self.saved.parent.mkdir(parents=True, exist_ok=True)
        self.saved.write_text(text)

    def run_helper(self):
        p = subprocess.run(["bash", str(self.ws / "scripts" / RESTORE.name)], capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stderr

    def test_a_killed_build_s_patched_lock_is_put_back(self):
        self.commit_lock(LOCK)
        self.save(LOCK)
        self.lock.write_text(PATCHED)
        self.assertIn("put back", self.run_helper())
        self.assertEqual(self.lock.read_text(), LOCK)
        self.assertFalse(self.saved.exists())

    def test_a_saved_lock_from_an_older_checkout_is_dropped_not_restored(self):
        # target/ outlives a reused CI workspace; the new checkout's committed lock stays.
        self.commit_lock(NEWER)
        self.save(LOCK)
        self.assertIn("dropped", self.run_helper())
        self.assertEqual(self.lock.read_text(), NEWER)
        self.assertFalse(self.saved.exists())

    def test_a_lock_with_uncommitted_edits_is_never_overwritten(self):
        self.commit_lock(LOCK)
        self.save(NEWER)  # saved before the patch, with an edit nobody committed
        self.lock.write_text(PATCHED)
        self.run_helper()
        self.assertEqual(self.lock.read_text(), PATCHED)

    def test_no_saved_lock_is_a_no_op(self):
        self.commit_lock(LOCK)
        self.assertEqual(self.run_helper(), "")
        self.assertEqual(self.lock.read_text(), LOCK)

    def test_a_saved_lock_equal_to_the_checkout_s_is_cleared(self):
        self.commit_lock(LOCK)
        self.save(LOCK)
        self.run_helper()
        self.assertEqual(self.lock.read_text(), LOCK)
        self.assertFalse(self.saved.exists())


class EntryPointsCallIt(unittest.TestCase):
    def test_build_xcframework_restores_before_its_locked_fetch_and_on_signals(self):
        text = BUILD.read_text()
        self.assertLess(text.index("restore-ios-patch-lock.sh"), text.index("cargo fetch --locked"))
        for line in ("trap 'exit 129' HUP", "trap 'exit 130' INT", "trap 'exit 143' TERM"):
            self.assertIn(line, text)
        # The saved lock sits where the helper looks (this checkout's target/, not the shared
        # CARGO_TARGET_DIR), and a normal restore removes it.
        self.assertIn('lock_orig="$rust_dir/target/ios-patches/Cargo.lock.orig"', text)
        self.assertIn('rm -f "$lock_orig"', text)

    def test_ios_ffi_cache_restores_before_its_locked_fetch(self):
        text = HELPER.read_text()
        self.assertLess(text.index("restore-ios-patch-lock.sh"), text.index('"cargo", "fetch", "--locked"'))



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    return (result.testsRun, len(result.skipped), failures, errors)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_IOS_FFI_CACHE_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    _get_ffi_repo_template()
    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    all_failures = []
    all_errors = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, failures, errors in pool.imap_unordered(_run_case_worker, work, chunksize=1):
            total_run += tests_run
            total_skipped += skipped
            all_failures.extend(failures)
            all_errors.extend(errors)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    if total_skipped:
        sys.stderr.write(f"OK (skipped={total_skipped})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == "__main__":
    _run_parallel_or_main()
