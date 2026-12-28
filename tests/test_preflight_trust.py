#!/usr/bin/env python3
"""Harmless marker regressions for code execution during an ordinary Git push."""
import atexit
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import multiprocessing
import sys
import threading
import time
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


SOURCE = Path(__file__).resolve().parents[1]
MARKER = '''import os
from pathlib import Path
Path(os.environ["CMUX_FIXTURE_MARKER"]).write_text("candidate code executed")
'''
CHECK_CALLER = '''import subprocess, sys
from pathlib import Path
subprocess.run([sys.executable, str(Path(__file__).with_name("candidate-check.py"))], check=True)
'''


_TRUST_BASE: list[tuple[Path, str, str, int]] = []


def _cleanup_trust_base() -> None:
    pid = os.getpid()
    for base_dir, _, _, creator_pid in list(_TRUST_BASE):
        if creator_pid == pid:
            shutil.rmtree(base_dir, ignore_errors=True)


atexit.register(_cleanup_trust_base)


def _fast_copy(src: str, dst: str) -> str:
    if (
        "/objects/" in src
        or ("/cmux-git-hooks/" in src and not src.endswith(("/install.lock", "/.in-use")))
    ):
        try:
            os.link(src, dst)
            return dst
        except OSError:
            pass
    return shutil.copy2(src, dst)


def _relocate_trust_repo(repo: Path, old_raw: str, old_real: str, new_root: Path) -> None:
    new_raw = str(new_root)
    new_real = str(new_root.resolve())
    for rel in (".git/config", ".git/FETCH_HEAD"):
        target = repo / rel
        if not target.is_file():
            continue
        text = target.read_text(encoding="utf-8", errors="surrogateescape")
        updated = text
        if old_real != new_real:
            updated = updated.replace(old_real, new_real)
        if old_raw != old_real and old_raw != new_raw:
            updated = updated.replace(old_raw, new_raw)
        if updated != text:
            target.write_text(updated, encoding="utf-8", errors="surrogateescape")
    try:
        (repo / ".git" / "cmux-git-hooks" / "install.lock").unlink()
    except FileNotFoundError:
        pass


class PreflightTrustTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-trust-fixture-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repository"
        self.remote = self.root / "remote.git"
        self.marker = self.root / "marker"
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                        CMUX_FIXTURE_MARKER=str(self.marker), PYTHONDONTWRITEBYTECODE="1",
                        CMUX_PREPUSH_QUEUE_DIR=str(self.root))
        git_fixture_env.without_auto_maintenance(self.env)
        if _TRUST_BASE and _TRUST_BASE[0][0].is_dir():
            base_dir, old_raw, old_real, _ = _TRUST_BASE[0]
            shutil.copytree(base_dir / "repository", self.repo, symlinks=True, copy_function=_fast_copy)
            shutil.copytree(base_dir / "remote.git", self.remote, symlinks=True, copy_function=_fast_copy)
            _relocate_trust_repo(self.repo, old_raw, old_real, self.root)
            return
        self.repo.mkdir()
        self.git("init", "--quiet", "--initial-branch=main")
        self.git("config", "user.name", "Trust fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        git_fixture_env.init_repo(self.remote, "--bare", cwd=self.repo, env=self.env)
        self.git("remote", "add", "origin", str(self.remote))
        # Copy installed behavior, including the vulnerable hook when running
        # this regression against the before-fix source tree. Everything the
        # installer installs must be here, or it exits before wiring any hook.
        for relative in (
            "scripts/git-hooks",
            "scripts/install-git-hooks.sh",
            "scripts/web_lint_prepush.py",
            "scripts/cmux-next/prepush-gate.py",
            "scripts/cmux-next/push_range.py",
            "scripts/cmux-next/git_batch.py",
            "scripts/ci/base_merge_warning.py",
            "scripts/ci/github_release_download.py",
            "scripts/ci/deadline_http.py",
            "scripts/ci/workflow_job_bounds.py",
            "scripts/ci/check_reusable_workflow_permissions.py",
            "scripts/web-lint.sh",
            "scripts/merge-xcstrings.py",
            "scripts/merge-pbxproj.py",
            "scripts/merge-baseline.py",
            "scripts/merge-daemon-capabilities.py",
            "scripts/merge-insertions.py",
            "scripts/merge-cargo-lock.py",
            "scripts/ci/merge_main_resolver.py",
            "scripts/ci/validate_test_execution_registry.py",
            "scripts/ci/test_execution_registry.py",
            "scripts/ci/workload_entrypoints.py",
            "scripts/normalize-pbxproj.py",
            "scripts/webviews_bun_version.py",
            "scripts/verify-push.py",
        ):
            source, target = SOURCE / relative, self.repo / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target)
            elif source.is_file():
                shutil.copyfile(source, target)
        for hook in (self.repo / "scripts/git-hooks").iterdir():
            hook.chmod(0o755)
        (self.repo / ".gitignore").write_text(".local/\n")
        self.commit("base")
        # The base is on origin, as in a real clone: the pre-push gate judges only a push's own commits
        # (push_range.py) and refuses a push that shares no history with any origin ref.
        self.git("push", "--quiet", "--no-verify", "origin", "main")
        self.git("fetch", "--quiet", "origin")
        subprocess.run(["bash", "scripts/install-git-hooks.sh"], cwd=self.repo,
                       env=self.env, check=True, capture_output=True, stdin=subprocess.DEVNULL)
        base_dir = Path(tempfile.mkdtemp(prefix="cmux-trust-base-"))
        shutil.copytree(self.repo, base_dir / "repository", symlinks=True)
        shutil.copytree(self.remote, base_dir / "remote.git", symlinks=True)
        _TRUST_BASE[:] = [(base_dir, str(self.root), str(self.root.resolve()), os.getpid())]

    def test_hook_installation_has_no_candidate_code_runner(self):
        """The installed hook set must never execute code from a pushed tree.

        The pre-push hook (web lint, cmux-next checks) is a reviewed copy outside the
        checkout, and it runs only the helpers installed beside it, never code the push
        changes. (The web lint still runs the checkout's unchanged `check` script.)"""
        self.assertFalse((SOURCE / "scripts/verify-push.py").exists())
        common = Path(self.git("rev-parse", "--git-common-dir").stdout.strip())
        if not common.is_absolute():
            common = self.repo / common
        installed_hooks = common / "cmux-git-hooks"
        self.assertEqual(
            Path(self.git("config", "--get", "core.hooksPath").stdout.strip()).resolve(),
            installed_hooks.resolve(),
        )
        hook = installed_hooks / "pre-push"
        self.assertEqual(hook.read_bytes(), (SOURCE / "scripts/git-hooks/pre-push").read_bytes())
        text = hook.read_text()
        for helper in ("web_lint_prepush.py", "cmux_next_prepush_gate.py", "base_merge_warning.py"):
            self.assertIn(f'"$HOOK_DIR/{helper}"', text)
            self.assertTrue((installed_hooks / helper).is_file(), helper)
        self.assertNotIn("$REPO_ROOT/scripts", text)
        self.assertNotIn("verify-local.py", text)

    def git(self, *args, check=True):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env,
                              text=True, capture_output=True, check=check)

    def commit(self, title):
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", title)
        return self.git("rev-parse", "HEAD").stdout.strip()

    def prepare_candidate(self, indirect=False):
        if indirect:
            (self.repo / "scripts/verify-local.py").write_text(CHECK_CALLER)
            self.commit("existing wrapper")
        self.git("checkout", "--quiet", "-b", "candidate")
        runner = self.repo / "scripts/verify-local.py"
        if not indirect:
            runner.write_text(MARKER)
        if indirect:
            (self.repo / "scripts/candidate-check.py").write_text(MARKER)
        candidate = self.commit("candidate marker")
        self.git("checkout", "--quiet", "main")
        return candidate

    def test_push_does_not_execute_candidate_runner(self):
        sha = self.prepare_candidate()
        self.git("push", "origin", "candidate:refs/heads/candidate")
        self.assertFalse(self.marker.exists(), "push executed untrusted candidate runner on the host")
        self.assertIn(sha, self.git("ls-remote", "origin", "refs/heads/candidate").stdout)

    def test_push_does_not_execute_candidate_check_through_unchanged_wrapper(self):
        self.prepare_candidate(indirect=True)
        self.git("push", "origin", "candidate:refs/heads/candidate")
        self.assertFalse(self.marker.exists(), "trusted wrapper executed a candidate-controlled child")

    def test_annotated_tag_push_does_not_execute_candidate_code(self):
        sha = self.prepare_candidate()
        self.git("tag", "-a", "candidate-tag", sha, "-m", "fixture")
        self.git("push", "origin", "refs/tags/candidate-tag")
        self.assertFalse(self.marker.exists(), "tag push executed candidate code on the host")

    def test_push_without_checker_does_not_require_materializing_a_snapshot(self):
        before = self.git("status", "--porcelain").stdout
        self.git("push", "origin", "HEAD:refs/heads/main")
        self.assertFalse(self.marker.exists())
        self.assertFalse((self.repo / ".local/cmux-pre-push").exists())
        self.assertEqual(self.git("status", "--porcelain").stdout, before)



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


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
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
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    method_prio = {name: idx for idx, name in enumerate(())}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    warm = PreflightTrustTests(work[0][1])
    warm.setUp()
    try:
        warm.tearDown()
    finally:
        warm.doCleanups()

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_PREFLIGHT_TRUST_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
