#!/usr/bin/env python3
"""scripts/ci/bash32_comsub_check.py: the scanner finds each $( ... ) body whole (no bash needed), and, where a
bash 3 is at hand (macOS /bin/bash or CMUX_PARSE_BASH), the check names cmux#78446's case and passes its fix."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("comsub", ROOT / "scripts/ci/bash32_comsub_check.py")
comsub = importlib.util.module_from_spec(spec)
spec.loader.exec_module(comsub)

BARE = """f() {
  archs="$(
    for arch in $1; do
      case "$arch" in
        arm64|aarch64) printf 'arm64\\n' ;;
        *) echo other ;;
      esac
    done
  )" || return 2
}
"""


def bash3() -> str:
    for cand in (os.environ.get("CMUX_PARSE_BASH", ""), "/bin/bash"):
        if cand and os.path.exists(cand):
            v = subprocess.run([cand, "-c", "echo ${BASH_VERSINFO[0]}"], capture_output=True, text=True).stdout.strip()
            if v == "3":
                return cand
    return ""


class Scanner(unittest.TestCase):
    def test_case_patterns_do_not_end_the_substitution(self):
        (line, body), = comsub.bodies(BARE)
        self.assertEqual(line, 2)
        self.assertIn("esac", body)
        self.assertTrue(body.rstrip().endswith("done"))

    def test_nested_quoted_and_arithmetic(self):
        text = 'a="$(dirname "$(pwd)")"; b=$(( 1 + (2) )); c=$(echo ")" \'(\' `echo )`)\n'
        got = [b for _, b in comsub.bodies(text)]
        self.assertIn("pwd", got)
        self.assertIn('dirname "$(pwd)"', got)
        self.assertIn("echo \")\" '(' `echo )`", got)
        self.assertEqual(len(got), 3)  # $(( )) is arithmetic, not a substitution

    def test_heredoc_body_and_comments_are_skipped(self):
        text = "x=$(python3 - <<'PY'\nprint(')')  # it's data\nPY\n)\n# $(not code)\necho done\n"
        (line, body), = comsub.bodies(text)
        self.assertEqual(line, 1)
        self.assertIn("print(')')", body)

    def test_leading_paren_patterns(self):
        text = "y=$(case $1 in (a|b) echo ab ;; (*) echo no ;; esac)\n"
        (_, body), = comsub.bodies(text)
        self.assertTrue(body.endswith("esac"))

    def test_parallel_collect_candidates_matches_serial(self):
        with tempfile.TemporaryDirectory() as d:
            paths = []
            for i in range(140):
                p = Path(d) / f"s{i:03d}.sh"
                if i % 3 == 0:
                    p.write_text(f"#!/usr/bin/env bash\nx=$(echo {i})\n")
                else:
                    p.write_text(f"#!/usr/bin/env bash\necho {i}\n")
                paths.append(str(p))
            prev = sys.modules.get(comsub.__name__)
            sys.modules[comsub.__name__] = comsub
            try:
                par = comsub._collect_candidates(paths, workers=4)
                ser = comsub._scan_bodies_chunk(paths)
            finally:
                if prev is None:
                    sys.modules.pop(comsub.__name__, None)
                else:
                    sys.modules[comsub.__name__] = prev
            self.assertEqual(par, ser)
            self.assertEqual(len(par), 47)


class IndexedScripts(unittest.TestCase):
    """cmux#80859: an artifact laid over scripts/ci replaced a tracked script before --every ran."""

    path = "scripts/ci/run-checks-concurrently.sh"
    bad = "#!/bin/bash\nwait -n 2>/dev/null || true\n"
    good = "#!/bin/bash\necho ok\n"

    def setUp(self):
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def run_every(self, staged, overlay, *, parse=False):
        with tempfile.TemporaryDirectory() as tmp:
            # cmux/ is also a subdirectory of the infra repository.
            root = Path(tmp) / "cmux"
            script = root / self.path
            script.parent.mkdir(parents=True)
            if staged is not None:
                script.write_text(staged)
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", tmp], check=True)
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "add", self.path], check=True)
            script.write_text(overlay)
            (root / "untracked.sh").write_text(self.bad)
            args = ["bash", str(ROOT / "scripts/ci/check-bash32-parse.sh"), "--every"]
            if not parse:
                args.append("--no-parse")
            result = subprocess.run(args, env={**os.environ, "CMUX_PARSE_ROOT": str(root)},
                                    capture_output=True, text=True, timeout=120)
            self.assertEqual(script.read_text(), overlay)
            return result

    def test_overlay_cannot_break_a_good_script(self):
        r = self.run_every(self.good, self.bad + "if then\n", parse=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("Parsed 1 script", r.stdout)

    def test_overlay_cannot_hide_a_bad_script_and_log_names_it(self):
        r = self.run_every(self.bad, "# bash32-parse: skip (overlay)\n" + self.good)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        tag = f"::error file={self.path},line=2::"
        self.assertIn(tag, r.stderr)
        message = r.stderr.split(tag, 1)[1].splitlines()[0]
        self.assertIn("wait -n", message)
        self.assertIn(f"{self.path}:2", message)

    def test_every_requires_git(self):
        r = self.run_every(None, self.good)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Git worktree", r.stderr)


@unittest.skipUnless(bash3(), "needs a bash 3 (macOS /bin/bash or CMUX_PARSE_BASH)")
class UnderBash3(unittest.TestCase):
    def run_check(self, text: str) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / "s.sh"
            f.write_text("#!/usr/bin/env bash\n" + text)
            return subprocess.run([sys.executable, str(ROOT / "scripts/ci/bash32_comsub_check.py"), "--bash", bash3(),
                                   str(f)], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_bare_case_is_named(self):
        r = self.run_check(BARE)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("line=3::", r.stderr)

    def test_leading_paren_fix_passes(self):
        fixed = BARE.replace("arm64|aarch64)", "(arm64|aarch64)").replace("*) echo", "(*) echo")
        r = self.run_check(fixed)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_heredoc_apostrophe_is_named(self):
        r = self.run_check("v=$(python3 - <<'PY'\n# it's here\nprint(1)\nPY\n)\n")
        self.assertEqual(r.returncode, 1, r.stderr)

    def test_check_syntax_and_parallel_ordering(self):
        with tempfile.TemporaryDirectory() as d:
            p1 = Path(d) / "a_bad_syntax.sh"
            p2 = Path(d) / "b_ok.sh"
            p3 = Path(d) / "c_bad_comsub.sh"
            p1.write_text("#!/usr/bin/env bash\nif then fi\n")
            p2.write_text("#!/usr/bin/env bash\nx=$(echo ok)\n")
            p3.write_text("#!/usr/bin/env bash\n" + BARE)
            r = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/bash32_comsub_check.py"),
                 "--bash", bash3(), "--check-syntax", "--jobs", "4", str(p1), str(p2), str(p3)],
                capture_output=True, text=True, stdin=subprocess.DEVNULL,
            )
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn(f"::error file={p1}::does not parse under", r.stderr)
            self.assertIn(f"::error file={p3},line=3::", r.stderr)
            self.assertNotIn(str(p2), r.stderr)

    def test_worker_count_respects_cmux_ci_cpu_budget(self):
        from unittest import mock
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import bash32_comsub_check
        with mock.patch.dict(os.environ, {"CMUX_PARSE_JOBS": "", "CMUX_CI_CPU_BUDGET": "3"}):
            self.assertLessEqual(bash32_comsub_check._worker_count(), 3)
            self.assertGreaterEqual(bash32_comsub_check._worker_count(), 1)



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_BASH32_COMSUB_CHECK_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()

