#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for ghostty_source_archive.py (stdlib unittest; no zig, no network).

The cmux-next release source archive holds Ghostty at the build's revision
and every Ghostty Zig package the build fetched, so the MPL-2.0 source offer
does not depend on upstream URLs.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import functools
import multiprocessing
import threading
import traceback
import unittest

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE))
import ghostty_source_archive as archive  # noqa: E402

COMMIT = "c" * 40
Z2D = "z2d-0.11.0-j5P_HtLzDwBGyQt49DrT0v4BuVqI_SRs6CXsuj7eBVhR"
OLD = "N-V-__8AAG02ugUcWec-Ndp-i7JTsJ0dgF8nnJRUInkGLG7G"


def git(cwd: Path, *args: str) -> None:
    env = {**os.environ, "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z"}
    subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, env=env, timeout=60)


class Fixture:
    def __init__(self, root: Path):
        self.source = root / "ghostty"
        self.source.mkdir()
        (self.source / "build.zig.zon").write_text(f'.{{ .name = .ghostty, .dependencies = .{{ .z2d = .{{ .url = "https://x/z2d.tar.gz", .hash = "{Z2D}" }} }} }}\n')
        (self.source / "LICENSE").write_text("ghostty MIT\n")
        (self.source / "src").mkdir()
        (self.source / "src/main.zig").write_text("pub fn main() void {}\n")
        git(self.source, "init", "-q")
        git(self.source, "-c", "user.email=t@t", "-c", "user.name=t", "add", ".")
        git(self.source, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "fixture")
        self.revision = subprocess.run(["git", "-C", str(self.source), "rev-parse", "HEAD"], check=True, capture_output=True, text=True, timeout=60).stdout.strip()
        # Zig 0.16 layout (zig-pkg, untracked) and the older cache layout (p/).
        z2d = self.source / "zig-pkg" / Z2D
        (z2d / "src").mkdir(parents=True)
        (z2d / "src/z2d.zig").write_text("// SPDX-License-Identifier: MPL-2.0\n")
        (z2d / "build.zig.zon").write_text(".{ .name = .z2d }\n")
        script = z2d / "tool.sh"
        script.write_text("#!/bin/sh\n")
        script.chmod(0o755)
        self.cache = root / "zig-cache"
        old = self.cache / "p" / OLD
        old.mkdir(parents=True)
        (old / "LICENSE").write_text("old package license\n")
        (old / "a.c").write_text("int a;\n")
        (old / "link").symlink_to("a.c")
        self.manifest = root / "SOURCE-MANIFEST.json"
        self.manifest.write_text(json.dumps({
            "schema": 1, "ghostty_revision": self.revision, "unresolved_packages": [],
            "license_files": [],
            "zig_packages": {
                Z2D: {"dependency": "z2d", "url": "https://x/z2d.tar.gz"},
                OLD: {"dependency": "old", "url": "https://x/old.tar.gz"},
            },
        }))

    def build(self, out: Path) -> int:
        return archive.main([
            "build", "--ghostty-source", str(self.source), "--zig-cache", str(self.cache),
            "--license-manifest", str(self.manifest), "--revision", self.revision,
            "--cmux-commit", COMMIT, "--tag", "cmux-next-src-ccccccccccc", "--out", str(out),
        ])

    def verify(self, out: Path) -> int:
        return archive.main(["verify", "--archive", str(out), "--license-manifest", str(self.manifest), "--revision", self.revision])


NEXT_PKG = "uucode-0.2.0-ZZjBPuuFVgC8YZ8eld4fOKsZANLIhTFMzULQxhkLi1C7"


class NextFixture:
    """A second Ghostty tree (ghostty-next, the libghostty-vt source of bin/cmux)."""

    def __init__(self, root: Path):
        self.source = root / "ghostty-next"
        self.source.mkdir()
        (self.source / "build.zig.zon").write_text(f'.{{ .name = .ghostty, .dependencies = .{{ .uucode = .{{ .url = "https://x/u.tgz", .hash = "{NEXT_PKG}" }} }} }}\n')
        (self.source / "LICENSE").write_text("ghostty MIT\n")
        git(self.source, "init", "-q")
        git(self.source, "-c", "user.email=t@t", "-c", "user.name=t", "add", ".")
        git(self.source, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "next")
        self.revision = subprocess.run(["git", "-C", str(self.source), "rev-parse", "HEAD"], check=True, capture_output=True, text=True, timeout=60).stdout.strip()
        package = self.source / "zig-pkg" / NEXT_PKG
        package.mkdir(parents=True)
        (package / "LICENSE.md").write_text("MIT\n")
        (package / "src.zig").write_text("// uucode\n")
        self.manifest = root / "NEXT-SOURCE-MANIFEST.json"
        self.manifest.write_text(json.dumps({
            "schema": 1, "ghostty_revision": self.revision, "unresolved_packages": [],
            "license_files": [], "zig_packages": {NEXT_PKG: {"dependency": "uucode", "url": "https://x/u.tgz"}},
        }))

    def build_args(self) -> list[str]:
        return ["--next-name", "ghostty-next", "--next-source", str(self.source),
                "--next-license-manifest", str(self.manifest), "--next-revision", self.revision]

    def verify_args(self) -> list[str]:
        return ["--next-name", "ghostty-next", "--next-license-manifest", str(self.manifest),
                "--next-revision", self.revision]


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        outcome = self._case_results[fn.__name__]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_CLS = None


def _run_fork_case(name: str):
    assert _FORK_CLS is not None
    inst = _FORK_CLS(methodName=name)
    inst._running_in_pool = True
    try:
        try:
            inst.setUp()
            try:
                getattr(inst, name)()
            finally:
                inst.tearDown()
        finally:
            inst.doCleanups()
        return name, None
    except unittest.SkipTest as exc:
        return name, ("skip", str(exc))
    except BaseException:
        return name, ("fail", traceback.format_exc())


def _run_cases_in_fork_pool(cls, case_names, max_workers: int):
    global _FORK_CLS
    prev = _FORK_CLS
    _FORK_CLS = cls
    try:
        workers = min(_usable_cpus(), len(case_names), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    items = pool.map(_run_fork_case, case_names)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(items)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(name) for name in case_names)
    finally:
        _FORK_CLS = prev


class GhosttyNextSourceArchiveTest(unittest.TestCase):
    """The archive also holds the ghostty-next tree and its Zig packages."""

    @classmethod
    def setUpClass(cls) -> None:
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=3)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False):
            self._tmp = None
            return
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.fx = Fixture(self.root)
        self.next = NextFixture(self.root)

    def tearDown(self) -> None:
        if self._tmp is not None:
            self._tmp.cleanup()

    def build(self, out: Path) -> int:
        return archive.main([
            "build", "--ghostty-source", str(self.fx.source), "--zig-cache", str(self.fx.cache),
            "--license-manifest", str(self.fx.manifest), "--revision", self.fx.revision,
            "--cmux-commit", COMMIT, "--tag", "cmux-next-src-ccccccccccc", "--out", str(out),
            *self.next.build_args(),
        ])

    def verify(self, out: Path) -> int:
        return archive.main(["verify", "--archive", str(out), "--license-manifest", str(self.fx.manifest),
                             "--revision", self.fx.revision, *self.next.verify_args()])

    @_fork_case
    def test_archive_holds_both_trees(self) -> None:
        out = self.root / "a.tar.gz"
        self.assertEqual(self.build(out), 0)
        self.assertEqual(self.verify(out), 0)
        p = archive.prefix(COMMIT)
        with tarfile.open(out) as tar:
            names = set(tar.getnames())
            info = json.loads(tar.extractfile(f"{p}/CORRESPONDING-SOURCE.json").read())
        self.assertIn(f"{p}/ghostty-next/build.zig.zon", names)
        self.assertIn(f"{p}/zig-packages/{NEXT_PKG}/src.zig", names)
        self.assertIn(f"{p}/zig-packages/{Z2D}/src/z2d.zig", names)
        self.assertEqual(info["ghostty_next"]["path"], "ghostty-next")
        self.assertEqual(info["ghostty_next"]["revision"], self.next.revision)
        self.assertEqual(sorted(info["ghostty_next"]["zig_packages"]), [NEXT_PKG])

    @_fork_case
    def test_verify_needs_the_second_tree(self) -> None:
        out = self.root / "a.tar.gz"
        self.assertEqual(self.fx.build(out), 0)
        self.assertNotEqual(self.verify(out), 0)

    @_fork_case
    def test_verify_needs_every_ghostty_next_package(self) -> None:
        out = self.root / "a.tar.gz"
        self.assertEqual(self.build(out), 0)
        data = json.loads(self.next.manifest.read_text())
        data["zig_packages"]["N-V-__8AAMissingNextPackageXXXXXXXXXXXXXXXXXXXXX"] = {"dependency": "m", "url": "https://x/m"}
        self.next.manifest.write_text(json.dumps(data))
        self.assertNotEqual(self.verify(out), 0)


class GhosttySourceArchiveTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=5)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False):
            self._tmp = None
            return
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.fx = Fixture(self.root)

    def tearDown(self) -> None:
        if self._tmp is not None:
            self._tmp.cleanup()

    @_fork_case
    def test_same_input_gives_byte_identical_archives(self) -> None:
        a, b = self.root / "a.tar.gz", self.root / "b.tar.gz"
        self.assertEqual(self.fx.build(a), 0)
        os.utime(self.fx.source / "LICENSE", (1, 1))  # mtimes must not matter
        self.assertEqual(self.fx.build(b), 0)
        self.assertEqual(hashlib.sha256(a.read_bytes()).hexdigest(), hashlib.sha256(b.read_bytes()).hexdigest())
        with tarfile.open(a) as tar:
            members = tar.getmembers()
        self.assertEqual([m.name for m in members], sorted(m.name for m in members))
        for member in members:
            self.assertEqual((member.mtime, member.uid, member.gid, member.uname, member.gname), (0, 0, 0, "", ""), member.name)

    @_fork_case
    def test_archive_holds_ghostty_and_every_zig_package(self) -> None:
        out = self.root / "a.tar.gz"
        self.assertEqual(self.fx.build(out), 0)
        self.assertEqual(self.fx.verify(out), 0)
        with tarfile.open(out) as tar:
            names = set(tar.getnames())
            info = json.loads(tar.extractfile(f"{archive.prefix(COMMIT)}/CORRESPONDING-SOURCE.json").read())
            mode = tar.getmember(f"{archive.prefix(COMMIT)}/zig-packages/{Z2D}/tool.sh").mode
            link = tar.getmember(f"{archive.prefix(COMMIT)}/zig-packages/{OLD}/link")
        p = archive.prefix(COMMIT)
        self.assertIn(f"{p}/ghostty/build.zig.zon", names)
        self.assertNotIn(f"{p}/ghostty/zig-pkg/{Z2D}/build.zig.zon", names)
        self.assertIn(f"{p}/zig-packages/{Z2D}/src/z2d.zig", names)
        self.assertIn(f"{p}/zig-packages/{OLD}/a.c", names)
        self.assertEqual(mode, 0o755)
        self.assertTrue(link.issym())
        self.assertEqual(info["ghostty_revision"], self.fx.revision)
        self.assertEqual(info["cmux_commit"], COMMIT)
        self.assertEqual(info["tag_url"], "https://github.com/manaflow-ai/cmux/tree/cmux-next-src-ccccccccccc")
        self.assertEqual(sorted(info["zig_packages"]), sorted([Z2D, OLD]))

    @_fork_case
    def test_archive_missing_a_zig_package_fails_verification(self) -> None:
        out = self.root / "a.tar.gz"
        self.assertEqual(self.fx.build(out), 0)
        data = json.loads(self.fx.manifest.read_text())
        data["zig_packages"]["N-V-__8AAMissingPackageXXXXXXXXXXXXXXXXXXXXXXXXXX"] = {"dependency": "missing", "url": "https://x/m.tar.gz"}
        self.fx.manifest.write_text(json.dumps(data))
        self.assertNotEqual(self.fx.verify(out), 0)

    @_fork_case
    def test_build_fails_when_a_package_is_not_fetched(self) -> None:
        import shutil

        shutil.rmtree(self.fx.cache / "p" / OLD)
        self.assertNotEqual(self.fx.build(self.root / "a.tar.gz"), 0)

    @_fork_case
    def test_offer_text_names_the_archive_and_the_tag(self) -> None:
        stdout = io.StringIO()
        sys_stdout, sys.stdout = sys.stdout, stdout
        try:
            code = archive.main(["offer"])
        finally:
            sys.stdout = sys_stdout
        self.assertEqual(code, 0)
        text = stdout.getvalue().strip()
        self.assertIn("cmux-next-source-<build>.tar.gz", text)
        self.assertIn("https://github.com/manaflow-ai/cmux/releases/download/nightly-next/", text)
        self.assertIn("https://github.com/manaflow-ai/cmux/tree/cmux-next-src-<commit, 11 characters>", text)
        self.assertNotIn("\n", text)


def test_source_archive_reuses_offer_and_reports_phases() -> None:
    script = ROOT / "scripts/cmux-next/build-ghostty-source-archive.sh"
    for source, tarball, failure in (
        ("ghostty-next", "0", ""),
        ("ghostty", "0", ""),
        ("ghostty-next", "1", ""),
        ("ghostty-next", "0", "offer"),
        ("ghostty-next", "0", "ghostty-next.verify"),
    ):
        with tempfile.TemporaryDirectory(prefix="cmux-archive-phases-") as raw:
            root = Path(raw)
            scripts = root / "scripts/cmux-next"
            scripts.mkdir(parents=True)
            target = scripts / script.name
            target.write_bytes(script.read_bytes())
            (root / "ghostty").mkdir()
            (root / "ghostty-next").mkdir()
            trace = root / "calls"
            out = root / "output with spaces"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            git = bin_dir / "git"
            git.write_text('#!/bin/bash\ncase "$4:$2" in\n'
                           '  HEAD:*/ghostty-next) printf "%040d\\n" 2 ;;\n'
                           '  HEAD:*/ghostty|HEAD:ghostty:*) printf "%040d\\n" 1 ;;\n'
                           '  *) printf "%040d\\n" 3 ;;\nesac\n')
            git.chmod(0o755)
            fetch = scripts / "zig-fetch-all.sh"
            fetch.write_text('#!/bin/bash\nprintf "%s.fetch:%s\\n" "${1##*/}" "$ZIG" >> "$TRACE"\n')
            fetch.chmod(0o755)
            python = bin_dir / "python3"
            python.write_text('#!' + sys.executable + '\n' + '''import os, sys
from pathlib import Path
args = sys.argv[2:]
name = Path(sys.argv[1]).name
source = os.environ["VT_SOURCE"]
trace = Path(os.environ["TRACE"])
def emit(line):
    with trace.open("a") as log:
        log.write(line + "\\n")
    if os.environ["FAIL_PHASE"] == line:
        sys.exit(23)
def arg(name):
    return args[args.index(name) + 1]
if name == "ghostty_source_archive.py":
    command = args[0]
    emit(command)
    if command == "offer":
        print("shared release offer")
    elif command == "build":
        Path(arg("--out")).write_bytes(b"deterministic archive")
    elif command == "verify":
        assert Path(arg("--archive")).read_bytes() == b"deterministic archive"
elif name == "check_ghostty_vt_notices.py":
    print("libghostty-vt source:", source, f"{2 if source == 'ghostty-next' else 1:040d}")
elif name == "collect-ghostty-licenses.py":
    tree = Path(arg("--ghostty-source")).name
    emit(tree + ".collect")
    assert arg("--release-source-offer") in ("shared release offer", "")
    Path(arg("--output")).mkdir(parents=True, exist_ok=True)
    (Path(arg("--output")) / "SOURCE-MANIFEST.json").write_text(arg("--release-source-offer"))
elif name == "verify-ghostty-license-bundle.py":
    tree = Path(arg("--root")).name.removesuffix("-licenses")
    emit(tree + ".verify")
else:
    raise AssertionError(name)
''')
            python.chmod(0o755)
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       TRACE=str(trace), VT_SOURCE=source, FAIL_PHASE=failure,
                       CMUX_NEXT_SOURCE_ARCHIVE_TARBALL=tarball,
                       CMUX_VT_ZIG="zig-next", ZIG_GLOBAL_CACHE_DIR=str(root / "cache"))
            result = subprocess.run(["bash", str(target), str(out)], env=env,
                                    capture_output=True, text=True, timeout=30)
            calls = trace.read_text().splitlines()
            assert calls.count("offer") == 1, calls
            if failure == "offer":
                assert result.returncode == 23, result
                assert calls == ["ghostty.fetch:zig", "offer"], calls
                continue
            assert (out / "ghostty-licenses/SOURCE-MANIFEST.json").read_text() == "shared release offer"
            expected = ["ghostty.fetch:zig", "offer", "ghostty.collect", "ghostty.verify"]
            phases = ["ghostty.fetch", "ghostty.collect", "ghostty.verify"]
            if source == "ghostty-next":
                expected += ["ghostty-next.fetch:zig-next", "ghostty-next.collect", "ghostty-next.verify"]
                phases += ["ghostty-next.fetch", "ghostty-next.collect", "ghostty-next.verify"]
                assert (out / "ghostty-next-licenses/SOURCE-MANIFEST.json").read_text() == "shared release offer"
            if tarball == "1":
                expected += ["build", "build", "verify"]
            assert calls == expected, calls
            assert result.returncode == (23 if failure else 0), result
            for phase in phases:
                status = 23 if phase == failure else 0
                assert re.search(rf"^Ghostty archive phase: {re.escape(phase)} seconds=\d+ status={status}$",
                                 result.stdout, re.MULTILINE), result.stdout
            archives = list(out.glob("*.tar.gz"))
            assert len(archives) == int(tarball), archives


def test_source_archive_defaults_to_existing_home_zig_cache() -> None:
    script = ROOT / "scripts/cmux-next/build-ghostty-source-archive.sh"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "repo"
        scripts = root / "scripts/cmux-next"
        notices = root / "cmux-tui/build-support/notices/ghostty"
        (root / "ghostty").mkdir(parents=True)
        scripts.mkdir(parents=True)
        notices.mkdir(parents=True)
        target = scripts / "build-ghostty-source-archive.sh"
        target.write_text(script.read_text(encoding="utf-8"), encoding="utf-8")
        target.chmod(0o755)
        home = Path(tmp) / "home"
        home_cache = home / ".cache" / "zig"
        (home_cache / "p").mkdir(parents=True)
        seen_cache = Path(tmp) / "seen_cache.txt"
        fetch = scripts / "zig-fetch-all.sh"
        fetch.write_text(f"#!/bin/bash\necho \"$ZIG_GLOBAL_CACHE_DIR\" > {seen_cache}\nexit 1\n", encoding="utf-8")
        fetch.chmod(0o755)
        bin_dir = Path(tmp) / "bin"
        bin_dir.mkdir()
        git = bin_dir / "git"
        git.write_text("#!/bin/bash\nprintf '%040d\\n' 1\n", encoding="utf-8")
        git.chmod(0o755)
        env = {k: v for k, v in os.environ.items() if k != "ZIG_GLOBAL_CACHE_DIR"}
        env.update(PATH=str(bin_dir) + os.pathsep + os.environ["PATH"], HOME=str(home), RUNNER_TEMP=str(Path(tmp) / "rt"))
        subprocess.run(["bash", str(target), str(Path(tmp) / "out")], env=env, capture_output=True, text=True, timeout=30)
        assert seen_cache.read_text(encoding="utf-8").strip() == str(home_cache), seen_cache.read_text(encoding="utf-8")


class SourceArchivePhaseTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=2)

    @_fork_case
    def test_archive_phases(self) -> None:
        test_source_archive_reuses_offer_and_reports_phases()

    @_fork_case
    def test_default_zig_cache_reuses_home_cache(self) -> None:
        test_source_archive_defaults_to_existing_home_zig_cache()


if __name__ == "__main__":
    unittest.main()
