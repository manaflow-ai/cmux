#!/usr/bin/env python3
"""docs/benches/relevance-map.toml and `cmux-bench for-paths`: correct, joined with the coverage map, and fast.

Leo, 2026-11-27: "like we can have fast retrieval of bench reference per product area".

  - model-based: the prefix index answers exactly what the old whole-table scan answers, on every tracked path's
    shape and on random paths built from the map's own globs (the scan is the oracle);
  - budget, counted (Leo: "minimally rigorous things to be proving correctness and perf in fast fail open ways"):
    ten times the rules tries exactly the same globs (the index reads only a path's own ancestors' buckets), at
    most 64 a path, and twice the paths is twice the work; the 1 s wall check runs only with CMUX_BENCH_WALL=1;
  - joined: each [[area]] names a risky path row of docs/benches/coverage-map.md (same paths), and each bench it
    names is a row of that page (when the page is on this branch);
  - whole: every [[situation]] names a template that exists, every area's situations exist, and the generated
    [[unit]] section matches the repo layout (`scripts/bench/cmux-bench for-paths --write`);
  - one table, two consumers: the [[live_rule]] table is live_apply.py's path rules, its literal block generated;
  - fail open: an unmapped path warns and takes its default; a broken map never blocks.
"""
from __future__ import annotations

import functools
import multiprocessing
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/bench"))

from benchlib import relevance as rel  # noqa: E402

COVERAGE_MAP = ROOT / "docs/benches/coverage-map.md"
CLI = ROOT / "scripts/bench/cmux-bench"


def same(a: rel.Hit, b: rel.Hit) -> bool:
    name = lambda r: r.name if r else None  # noqa: E731
    return (name(a.area), name(a.unit), [s.name for s in a.situations], [s.name for s in a.steps]) == \
           (name(b.area), name(b.unit), [s.name for s in b.situations], [s.name for s in b.steps])


@functools.lru_cache(maxsize=1)
def _tracked_tuple() -> tuple[str, ...]:
    out = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, check=True, capture_output=True, timeout=60).stdout
    return tuple(p for p in out.decode().split("\0") if p)


def tracked() -> list[str]:
    return list(_tracked_tuple())


@functools.lru_cache(maxsize=1)
def _default_index() -> rel.Index:
    return rel.load()


@functools.lru_cache(maxsize=1)
def _default_rules() -> tuple[rel.Rule, ...]:
    return tuple(rel.parse(rel.MAP.read_text(encoding="utf-8")))


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome



def random_paths(rules: list[rel.Rule], n: int, seed: int) -> list[str]:
    """Paths made from the map's globs (fill each wildcard with a random segment) plus near misses."""
    rng = random.Random(seed)
    segs = ["a", "Foo.swift", "x.ts", "lib.rs", "Tests", "src", "b/c", "View.swift", "mod.proto", "q.tsx", ""]
    globs = [g for r in rules for g in r.globs]
    out = []
    for _ in range(n):
        g = rng.choice(globs)
        p = re.sub(r"\*\*", lambda _: rng.choice(segs), g)
        p = re.sub(r"[*?]", lambda _: rng.choice(["z", "View", "q"]), p)
        if rng.random() < 0.3:
            p = p.rsplit("/", 1)[0] + "/" + rng.choice(segs[:-1])
        if rng.random() < 0.1:
            p = p.replace("/", "_", 1)
        out.append(p.strip("/") or "x")
    return out


class RelevanceIndexTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.index = _default_index()
        cls.scan = rel.Scan(cls.index.rules)
        cls.files = tracked()

    @_fork_case
    def test_index_matches_the_scan_on_tracked_paths(self):
        sample = random.Random(7).sample(self.files, min(4000, len(self.files)))
        bad = [p for p in sample if not same(self.index.match(p), self.scan.match(p))]
        self.assertFalse(bad[:10], "the prefix index and the scan disagree on tracked paths")

    @_fork_case
    def test_index_matches_the_scan_on_random_paths(self):
        for seed in range(3):
            paths = random_paths(self.index.rules, 1500, seed)
            bad = [p for p in paths if not same(self.index.match(p), self.scan.match(p))]
            self.assertFalse(bad[:10], f"seed {seed}: the prefix index and the scan disagree")

    @_fork_case
    def test_matcher_and_suffix_agree_with_the_regex(self):
        """The index's shortcuts (a bare path matched by prefix, a literal-suffix compare before the regex) against
        pattern_of's regex, on globs and paths drawn from the characters that decide them: `**/` matching nothing,
        `[` taken literally, a bare folder against its sibling `a/bc`."""
        rng = random.Random(11)
        globs = ["**/Cargo.toml", "a/b", "a/b/", "**/*.rs", "a/*/c", "x[1]", "a/**", "?b", "**"]
        globs += ["".join(rng.choice(["a", "b", "/", "*", "**", "?", ".rs", "[", "**/", "Cargo.toml"])
                          for _ in range(rng.randint(1, 5))) for _ in range(600)]
        paths = ["Cargo.toml", "a/Cargo.toml", "x.rs", "a/b", "a/bc", "a/b/c", "x[1]", "ab"]
        paths += ["".join(rng.choice(["a", "b", "/", "x", ".rs", "Cargo.toml", "[", "."])
                          for _ in range(rng.randint(1, 6))) for _ in range(300)]
        bad = []
        for g in globs:
            rx = re.compile(rel.pattern_of(g))
            suf = rel.literal_suffix(g)
            matcher = rel.matcher(g)
            for p in paths:
                if bool(rx.match(p)) != (p.endswith(suf) and bool(matcher.match(p))):
                    bad.append((g, p))
                    if len(bad) >= 10:
                        break
            if len(bad) >= 10:
                break
        self.assertFalse(bad[:10], "the index's matcher or suffix compare disagrees with the glob's regex")

    def test_specificity_and_bare_paths(self):
        rules = rel.parse('''
[[area]]
name = "wide"
paths = ["a/**"]
[[area]]
name = "narrow"
paths = ["a/b"]
[[unit]]
name = "u"
paths = ["a/b/*.rs"]
[[situation]]
name = "s"
paths = ["**/*.rs"]
''')
        idx = rel.Index(rules)
        h = idx.match("a/b/c/d.rs")
        self.assertEqual((h.area.name, h.unit, [s.name for s in h.situations]), ("narrow", None, ["s"]))
        self.assertEqual(idx.match("a/b/x.rs").unit.name, "u")
        self.assertEqual(idx.match("a/bc").area.name, "wide", "a bare path covers its folder, not a name prefix")
        self.assertIsNone(idx.match("b/x").area)

    def test_an_area_filed_twice_is_one_area(self):
        # Model picker search was filed twice; a path matching the first entry got none of the second's `run`.
        rules = rel.parse('''
[[area]]
name = "picker"
paths = ["a/search.ts"]
tests = ["t1"]
[[area]]
name = "picker"
paths = ["a/search.ts", "bench/picker.ts"]
tests = ["t2"]
run = ["bun bench/picker.ts"]
budget_s = 20.0
''')
        idx = rel.Index(rules)
        for path in ("a/search.ts", "bench/picker.ts"):
            (a,) = rel.plan(idx, [path])["areas"]
            self.assertEqual((a["run"], a["tests"], a["budget_s"]), (["bun bench/picker.ts"], ["t1", "t2"], 20.0), path)
        self.assertEqual([r["cmd"] for r in rel.runs_for(rel.plan(idx, ["a/search.ts"]))], ["bun bench/picker.ts"])

    def test_a_path_runs_its_narrowest_tests(self):
        # cmux#63214 (updater): its files took the Update flow area's tests and also the generated unit's
        # `swift test --filter CmuxNextAppTests`, the whole app test target; a changed test file ran nothing of its own.
        rules = rel.parse('''
[[area]]
name = "update"
paths = ["Packages/macOS/CmuxNext/Sources/CmuxNextUpdater"]
tests = ["update tests"]
[[unit]]
name = "swift:CmuxNextUpdater"
paths = ["Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/**"]
tests = ["whole updater target"]
[[unit]]
name = "swift:CmuxNextAppTests"
paths = ["Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/**"]
tests = ["whole app test target"]
[[unit]]
name = "rust:x"
paths = ["cmux-tui/crates/x/**"]
tests = ["cargo x"]
''')
        idx = rel.Index(rules)
        got = rel.plan(idx, ["Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/TipUpdateCheck.swift",
                             "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/TipUpdateCheckTests.swift",
                             "cmux-tui/crates/x/src/lib.rs"])["tests"]
        self.assertEqual(got, ["update tests",
                               "swift test --package-path Packages/macOS/CmuxNext --filter TipUpdateCheckTests",
                               "cargo x"])

    def test_step_ignore_last_match_decides(self):
        rules = rel.parse_steps('''
[step.s]
job = "linux"
run = "true"
inputs = ["a/**"]
ignore = ["a/**/*.md", "!a/keep/*.md"]
''')
        idx = rel.Index(rules)
        self.assertEqual([s.name for s in idx.match("a/x.rs").steps], ["s"])
        self.assertEqual(idx.match("a/x/y.md").steps, [])
        self.assertEqual([s.name for s in idx.match("a/keep/y.md").steps], ["s"])

    @_fork_case
    def test_counted_work_is_flat_at_ten_times_the_rules(self):
        """Counted work, not a clock: a loaded host (load 30 failed the old 1 s wall assert at base) cannot fail it.

        `probes` is glob patterns match() tried, `compiles` is globs compiled into buckets. The scan tries every
        glob on every path; the index tries only the globs filed under a path's own ancestors.
        """
        paths = random.Random(3).sample(self.files, min(2000, len(self.files)))
        half = paths[: len(paths) // 2]

        def work(rules, ps):
            idx = rel.Index(rules)
            rel.plan(idx, ps)
            return idx.probes, idx.compiles

        rules = list(self.index.rules)
        one, ten = work(rules, paths), work(rel.scaled(rules, 10), paths)
        self.assertEqual(ten, one, f"10x rules: (probes, compiles) {ten} vs {one} (want identical: flat)")
        globs = sum(len(r.globs) for r in rules)
        per_path = one[0] / len(paths)
        # Budget: 64 probes a path (32 today); the scan would try all `globs` (2,815 today) on each.
        self.assertLessEqual(per_path, 64, f"{per_path:.1f} probes a path (budget 64; a scan is {globs})")
        small = work(rules, half)
        self.assertLessEqual(one[0], small[0] * 2.2, f"2x paths: {one[0]} probes vs {small[0]} (want linear)")

    @unittest.skipUnless(os.environ.get("CMUX_BENCH_WALL"), "wall-clock check: set CMUX_BENCH_WALL=1 (a quiet host)")
    def test_wall_budget_on_a_quiet_host(self):
        paths = random.Random(3).sample(self.files, min(2000, len(self.files)))
        def once():
            t = time.perf_counter()
            rel.plan(rel.load(), paths)
            return time.perf_counter() - t

        one = min(once() for _ in range(3))
        self.assertLess(one, 1.0, f"for-paths on 2,000 paths took {one:.2f} s (budget 1 s)")


class RelevanceMapFileTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rules = list(_default_rules())

    def test_templates_exist(self):
        situations = {r.name for r in self.rules if r.kind == "situation"}
        for r in self.rules:
            if r.kind == "situation":
                self.assertTrue(r.template and (ROOT / r.template).is_file(), f"situation {r.name}: no template {r.template}")
            for s in r.situations:
                self.assertIn(s, situations, f"{r.kind} {r.name} names situation {s}, which the map lacks")

    def test_area_paths_exist(self):
        for r in self.rules:
            if r.kind != "area":
                continue
            for g in r.globs:
                lead = rel.literal_prefix(g).rstrip("/")
                self.assertTrue((ROOT / lead).exists(), f"area {r.name}: {g} names {lead}, which does not exist")

    @_fork_case
    def test_generated_units_are_fresh(self):
        text = rel.MAP.read_text(encoding="utf-8")
        self.assertIn(rel.GENERATED_MARK, text)
        # The base branch adds and removes packages under every open PR, so a little drift is normal and fails open
        # (an unlisted folder takes its default and warns). Only real rot, over 5% of units, fails.
        want = {u["name"]: u for u in rel.generate_units(ROOT, tracked())}
        have = {r.name: r for r in rel.parse(text) if r.kind == "unit"}
        drift = set(want) ^ set(have)
        drift |= {n for n in set(want) & set(have)
                  if tuple(want[n]["paths"]) != have[n].globs or tuple(want[n]["tests"]) != have[n].tests}
        if drift:
            print(f"warning: {len(drift)} generated units drifted ({sorted(drift)[:5]}...): "
                  "run scripts/bench/cmux-bench for-paths --write", file=sys.stderr)
        self.assertLess(len(drift), max(5, len(want) // 20),
                        "the [[unit]] section is stale: run scripts/bench/cmux-bench for-paths --write")

    @_fork_case
    def test_every_package_file_is_mapped(self):
        # lane/swift-out-rd-phone-4's advisory log (run 46166834064): "default:Packages has no mapping". A package's
        # Package.swift, Package.resolved and non-Sources folders (CEFShim/, Plugins/, Demo/) take the package's
        # unit; a module file still takes its narrower module unit.
        index = _default_index()
        files = [f for f in tracked() if f.startswith("Packages/")]
        unmapped = [f for f in files if not index.match(f).mapped]
        self.assertEqual(unmapped, [], f"{len(unmapped)} Packages/ files fall back to default:Packages")
        if (ROOT / "Packages/macOS/CmuxNext/Package.swift").is_file():
            self.assertEqual(index.match("Packages/macOS/CmuxNext/Package.swift").unit.name,
                             "swiftpkg:Packages/macOS/CmuxNext")
        if (ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar").is_dir():
            self.assertEqual(index.match("Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/x.swift").unit.name,
                             "swift:CmuxNextSidebar")

    @_fork_case
    def test_every_tracked_file_is_mapped(self):
        # Advisory job 141105799487 (run 46185961880): "default:cmux-next-ios has no mapping"; repo-wide 4,441 of
        # 78,494 tracked files fell back to a default (cmux-next-ios 2,935, Resources 690, ios 216, art 179, ...).
        # Every top-level folder now has second-level units and a top-level unit, and repo-root files have one.
        index = _default_index()
        unmapped = [f for f in tracked() if not index.match(f).mapped]
        self.assertEqual(unmapped[:20], [], f"{len(unmapped)} tracked files fall back to a default")
        self.assertEqual(index.match("README.md").unit.name, "(repo root)")
        if any(f.startswith("cmux-next-ios/verify/") for f in tracked()):
            self.assertEqual(index.match("cmux-next-ios/verify/ACCEPTANCE.md").unit.name, "cmux-next-ios:verify")

    def test_units_do_not_depend_on_a_sparse_checkout(self):
        # A folder hidden by a sparse checkout (cmux-next-ios/verify/ on lane checkouts) still gets its unit: the
        # folder list comes from git ls-files, not the disk.
        units = rel.generate_units(ROOT, ["zz-not-on-disk/sub/a.txt", "zz-not-on-disk/b.txt", "root.txt"])
        names = {u["name"] for u in units}
        self.assertLessEqual({"zz-not-on-disk:sub", "zz-not-on-disk:(top level)", "(repo root)"}, names)

    @_fork_case
    def test_write_in_a_sparse_checkout_keeps_every_unit(self):
        # `for-paths --write` in a sparse `wt` checkout dropped every crate, Swift module and package root whose
        # folder was not checked out (about 4,000 lines of the map): the kinds came from the disk. They come from the
        # git index now (rel.layout_root), so a sparse checkout writes the same units as a full one.
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            git = lambda *a: subprocess.run(["git", "-C", tmp, *a], check=True, capture_output=True, timeout=60)
            git("init", "-q")
            for rel_path, body in (("w/Cargo.toml", '[workspace]\nmembers = ["crates/*"]\n'),
                                   ("w/crates/a/Cargo.toml", '[package]\nname = "a"\n'),
                                   ("w/crates/a/src/lib.rs", ""),
                                   ("w/crates/b/Cargo.toml", '[package]\nname = "b"\n[dependencies]\na = { path = "../a" }\n'),
                                   ("w/crates/b/src/lib.rs", ""),
                                   ("Pkg/Package.swift", "// swift-tools-version:5.9\n"),
                                   ("Pkg/Sources/M/M.swift", ""), ("Pkg/Tests/MTests/T.swift", ""),
                                   ("web/package.json", '{"scripts": {"test": "x"}}'),
                                   ("docs/a.md", ""), ("README.md", "")):
                (repo / rel_path).parent.mkdir(parents=True, exist_ok=True)
                (repo / rel_path).write_text(body)
            git("add", "-A")
            git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x")
            full = rel.render_units(rel.generate_units(repo))
            git("sparse-checkout", "set", "--no-cone", "/*", "!/w/", "!/Pkg/", "!/web/")
            self.assertFalse((repo / "w/crates/a/Cargo.toml").exists())
            sparse = rel.render_units(rel.generate_units(repo))
            self.assertEqual(sparse, full)
            for name in ("rust:a", "rust:b", "swift:M", "swiftpkg:Pkg", "node:web"):
                self.assertIn(f'name = "{name}"', sparse)

    def test_a_crate_routes_its_direct_dependents_tests(self):
        # The 20-merge backtest's two misses (ask-5ad71ec59c): a path took only its own folder's unit.
        # #63799 changed cmux-history's Visit (cmux-tui-core opens VisitStores); #54760 added a cmux-action-catalog
        # action (cmux-palette-eval and cmux-layout-reducer iterate actions()).
        index = _default_index()
        for path, crate, dependents in (
                ("cmux-tui/crates/cmux-history/src/lib.rs", "cmux-history", {"cmux-tui-core"}),
                ("cmux-tui/crates/cmux-action-catalog/src/lib.rs", "cmux-action-catalog",
                 {"cmux-palette-eval", "cmux-layout-reducer"})):
            if not (ROOT / "cmux-tui/crates" / crate).is_dir():
                continue
            tests = " ".join(rel.plan(index, [path])["tests"])
            self.assertIn(f"-p {crate}", tests)
            for d in dependents:
                self.assertIn(f"-p {d}", tests, f"{path}: {d} depends on {crate} and its tests are not routed")

    def test_reverse_dependents_reads_renames_and_targets(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        for name, body in (("a", ""), ("b", '[dependencies]\na = { path = "../a" }\n'),
                           ("c", '[target.\'cfg(unix)\'.dev-dependencies]\nalias = { package = "a", path = "../a" }\n'),
                           ("d", "[dependencies]\nserde = \"1\"\n")):
            (root / "w/crates" / name).mkdir(parents=True)
            (root / "w/crates" / name / "Cargo.toml").write_text(f'[package]\nname = "{name}"\n{body}')
        got = rel.reverse_dependents(root, [f"w/crates/{n}" for n in "abcd"])
        self.assertEqual(got, {"a": ["b", "c"], "b": [], "c": [], "d": []})

    @_fork_case
    def test_every_cargo_package_is_in_its_workspace(self):
        # `--manifest-path cmux-tui/Cargo.toml -p cmux-app-ffi` named no package (cmux-app-ffi and the crates it
        # lists are their own workspace), so its area and unit tests never ran. Ask cargo, not our resolver, which
        # packages each workspace has, for every cargo command in the map, hand-written and generated.
        import json
        import shlex
        import shutil
        if not shutil.which("cargo"):
            self.skipTest("no cargo on this machine")
        wanted: dict[str, set[str]] = {}
        for r in self.rules:
            for cmd in r.tests:
                lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
                lex.whitespace_split = True
                tokens, parts = list(lex), [[]]
                for t in tokens:
                    parts.append([]) if t in ("&&", "||", ";", "|") else parts[-1].append(t)
                for words in parts:
                    part = " ".join(words)
                    if words[:1] != ["cargo"] or "-p" not in words:
                        continue
                    self.assertIn("--manifest-path", words, f"{r.kind} {r.name}: {part.strip()!r} has no --manifest-path")
                    manifest = words[words.index("--manifest-path") + 1]
                    wanted.setdefault(manifest, set()).update(
                        w for i, w in enumerate(words) if i and words[i - 1] in ("-p", "--package"))
        missing = []
        for manifest, names in sorted(wanted.items()):
            out = subprocess.run(["cargo", "metadata", "--no-deps", "--offline", "--format-version", "1",
                                  "--manifest-path", manifest], cwd=ROOT, capture_output=True, text=True, timeout=120)
            self.assertEqual(out.returncode, 0, f"cargo metadata {manifest}: {out.stderr[-500:]}")
            have = {pkg["name"] for pkg in json.loads(out.stdout)["packages"]}
            missing += [f"-p {n} in {manifest}" for n in sorted(names - have)]
        self.assertEqual(missing, [], "these cargo commands name a package their workspace lacks")

    def test_cargo_workspace_follows_cargo(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        for path, body in (("w/Cargo.toml", '[workspace]\nmembers = ["crates/a"]\nexclude = ["crates/x"]\n'),
                           ("w/crates/a/Cargo.toml", '[package]\nname = "a"\n'),
                           ("w/crates/f/Cargo.toml", '[package]\nname = "f"\n[workspace]\nmembers = ["../s"]\n'),
                           ("w/crates/s/Cargo.toml", '[package]\nname = "s"\nworkspace = "../f"\n'),
                           ("w/crates/x/Cargo.toml", '[package]\nname = "x"\n')):
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(body)
        self.assertEqual({c: rel.cargo_workspace(root, f"w/crates/{c}") for c in "afsx"},
                         {"a": "w", "f": "w/crates/f", "s": "w/crates/f", "x": "w/crates/x"})
        self.assertEqual(rel.cargo_test_commands(root, ["w/crates/a", "w/crates/s", "w/crates/f"]),
                         ["cargo test --manifest-path w/Cargo.toml -p a",
                          "cargo test --manifest-path w/crates/f/Cargo.toml -p s -p f"])

    def test_top_level_tests_are_mapped(self):
        hit = _default_index().match("tests/test_bench_relevance_map.py")
        self.assertTrue(hit.mapped, "a top-level tests/ file took the default:tests area")

    @unittest.skipUnless(COVERAGE_MAP.is_file(), "docs/benches/coverage-map.md is not on this branch yet")
    def test_joined_with_the_coverage_map(self):
        text = COVERAGE_MAP.read_text(encoding="utf-8")
        risky: dict[str, set[str]] = {}
        part = text.split("## Risky paths", 1)[1].split("\n## ", 1)[0]
        for line in part.splitlines():
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if len(cells) >= 4 and not set(line) <= set("|-: ") and cells[0] != "rank":
                risky.setdefault(cells[1], set()).update(re.findall(r"`([^`]+)`", cells[2]))
        listed = set(re.findall(r"`([^`]+)`", text))
        mapped: dict[str, set[str]] = {}
        for r in self.rules:
            if r.kind == "area":
                mapped.setdefault(r.name, set()).update(r.globs)
                for b in r.benches:
                    self.assertIn(b, listed, f"area {r.name} names bench {b}, which coverage-map.md does not list")
        for area, paths in risky.items():
            self.assertIn(area, mapped, f"coverage-map.md's risky area {area!r} has no [[area]] in relevance-map.toml")
            self.assertFalse(paths - mapped[area], f"area {area!r}: risky paths missing from relevance-map.toml")


class LiveRulesTest(unittest.TestCase):
    """The map's [[live_rule]] table is scripts/cmux-next/live_apply.py's path rules (shadow-leo: "the same map
    should answer landings-skip-rebuild too: a path that maps to web-only is exactly the hot-swap case, so one table,
    two consumers"): live_apply.py's literal block is generated from it, so the two never differ."""

    def test_live_apply_block_is_generated_from_the_map(self):
        text = rel.LIVE_APPLY.read_text(encoding="utf-8")
        want = rel.render_live_rules(rel.load_live_rules())
        self.assertIn(want, text, "live_apply.py's live rules differ from the map: "
                      "run scripts/bench/cmux-bench for-paths --write")

    def test_live_apply_checks_the_map_rules_in_map_order(self):
        sys.path.insert(0, str(rel.LIVE_APPLY.parent))
        try:
            import live_apply
        finally:
            sys.path.remove(str(rel.LIVE_APPLY.parent))
        got = [(rx.pattern, cls, reason or "") for rx, cls, reason in live_apply.PATH_RULES]
        want = [(r["pattern"], r["class"], r["reason"]) for r in rel.load_live_rules()]
        self.assertEqual(got, want)
        self.assertTrue(want, "the map has no [[live_rule]]")

    def test_each_rule_is_one_literal_hq_can_parse(self):
        # cmuxterm-hq tools/fleet-reconcilers/now_code_shape.py reads `NAME = re.compile(<one str literal>)` with ast.
        import ast
        tree = ast.parse(rel.LIVE_APPLY.read_text(encoding="utf-8"))
        literal = {}
        for node in tree.body:
            if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name) \
                    and isinstance(node.value, ast.Call) and len(node.value.args) == 1 \
                    and isinstance(node.value.args[0], ast.Constant) and isinstance(node.value.args[0].value, str):
                literal[node.targets[0].id] = node.value.args[0].value
        for r in rel.load_live_rules():
            self.assertEqual(literal.get(r["name"]), r["pattern"], r["name"])

    def test_bad_rules_are_refused(self):
        for body in ('name = "X"\nclass = "hot"\npattern = "a"', 'name = "x"\nclass = "no-app"\npattern = "a"',
                     'name = "X"\nclass = "no-app"\npattern = "("', "name = 'X'\nclass = 'no-app'\npattern = 'a\"'"):
            with self.assertRaises(rel.MapError, msg=body):
                rel.parse_live_rules("[[live_rule]]\n" + body + "\n")
        self.assertEqual([r["name"] for r in rel.parse_live_rules(
            '[[live_rule]]\nname = "B"\nclass = "daemon"\npattern = "b"\n'
            '[[live_rule]]\nname = "A"\nclass = "web-live"\npattern = "a"\n')], ["B", "A"])
        rel.parse(rel.MAP.read_text(encoding="utf-8"))  # the area parser accepts the table


class ForPathsCliTest(unittest.TestCase):
    def run_cli(self, *args, map_text=None):
        cmd = [sys.executable, "-I", str(CLI), "for-paths", *args]
        if map_text is not None:
            tmp_dir = Path(tempfile.mkdtemp())
            self.addCleanup(shutil.rmtree, tmp_dir, True)
            tmp = tmp_dir / "map.toml"
            tmp.write_text(map_text)
            cmd += ["--map", str(tmp)]
        return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=60)

    @_fork_case
    def test_unmapped_path_warns_and_passes(self):
        got = self.run_cli("--json", "no-such-top/file.txt")
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn("warning", got.stderr)
        self.assertIn("default:no-such-top", got.stdout)

    @_fork_case
    def test_broken_map_fails_open(self):
        got = self.run_cli("Packages/x.swift", map_text="[[area]]\nname = 1\n")
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn("area default", got.stderr)

    @_fork_case
    def test_known_path_names_benches_tests_and_template(self):
        got = self.run_cli("--json", "cmux-tui/crates/cmux-app-ffi/src/lib.rs")
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn("Swift↔Rust bridge", got.stdout)
        self.assertIn("docs/benches/templates/bridge.md", got.stdout)
        self.assertIn("cargo test --manifest-path cmux-tui/crates/cmux-app-ffi/Cargo.toml -p cmux-app-ffi", got.stdout)



class AreaOwnsReds(unittest.TestCase):
    """shadow-leo push 3 (ask c-5ad71ec59c): nightly and probe reds resolve to an area, and an area can carry a
    count budget (`checks`) that fails the PR job when a count is over."""

    MAP = """
[[area]]
name = "pane"
paths = ["p"]
benches = ["local-start-matrix-nightly"]
probes = ["local-chat-replies-nightly"]
goals = ["local-chat-replies"]
[[area]]
name = "ci"
paths = ["ci"]
nightly = ["nightly-next-one"]
checks = ["exit 0"]
"""

    def test_probe_goal_nightly_and_bench_each_name_their_area(self):
        rules = rel.parse(self.MAP)
        self.assertEqual([(h["area"], h["via"]) for h in rel.area_for(rules, "local-chat-replies-nightly")],
                         [("pane", "probe")])
        self.assertEqual([h["area"] for h in rel.area_for(rules, "local-chat-replies")], ["pane"])
        self.assertEqual([(h["area"], h["via"]) for h in rel.area_for(rules, "nightly-next-one / cmux-tui tree")],
                         [("ci", "nightly")])
        self.assertEqual([(h["area"], h["via"]) for h in rel.area_for(rules, "local-start-matrix-nightly")],
                         [("pane", "bench")])
        self.assertEqual(rel.area_for(rules, "no-such-probe"), [])

    def test_a_non_list_owner_key_is_a_map_error(self):
        for key in ("checks", "probes", "goals", "nightly"):
            with self.assertRaises(rel.MapError, msg=key):
                rel.parse(f'[[area]]\nname = "a"\npaths = ["p"]\n{key} = "x"\n')

    def test_the_real_map_names_the_local_chat_probe_and_the_nightly_build(self):
        rules = rel.load_rules(rel.MAP, None)
        self.assertEqual([h["area"] for h in rel.area_for(rules, "local-chat-replies-nightly")],
                         ["Agent pane transport (daemon → pane)"])
        self.assertEqual([h["area"] for h in rel.area_for(rules, "nightly-reliability")],
                         ["CI pipeline and workflows"])
        page = [r for r in rules if r.name == "Sidebar chats page (web)"]
        self.assertEqual(len(page), 1)
        self.assertTrue(page[0].checks, "the sidebar chats page carries a count budget")

    def test_checks_fail_red_on_exit_and_warn_on_a_missing_tool(self):
        plan = {"areas": [{"name": "a", "checks": ["exit 0", "exit 3", "no-such-tool-xyz"]},
                          {"name": "b", "checks": ["exit 0"]}]}
        got = {r["cmd"]: (r["status"], r["areas"]) for r in rel.run_checks(plan, timeout=10)}
        self.assertEqual(got, {"exit 0": (rel.OK, ["a", "b"]), "exit 3": (rel.FAILED, ["a"]),
                               "no-such-tool-xyz": (rel.MISSING, ["a"])})

    def run_cli(self, *args, map_text=None):
        cmd = [sys.executable, "-I", str(CLI), *args]
        if map_text is not None:
            tmp_dir = Path(tempfile.mkdtemp())
            self.addCleanup(shutil.rmtree, tmp_dir, True)
            tmp = tmp_dir / "map.toml"
            tmp.write_text(map_text)
            cmd += ["--map", str(tmp)]
        return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=60)

    @_fork_case
    def test_area_for_cli_exits_1_on_an_unknown_name(self):
        got = self.run_cli("area-for", "--json", "local-chat-replies-nightly", map_text=self.MAP)
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn('"area": "pane"', got.stdout)
        got = self.run_cli("area-for", "local-chat-replies-nightly", "nope", map_text=self.MAP)
        self.assertEqual(got.returncode, 1, got.stdout)
        self.assertIn("nope: no area", got.stdout)

    @_fork_case
    def test_for_paths_checks_is_red_when_a_count_is_over(self):
        over = self.MAP.replace('checks = ["exit 0"]', 'checks = ["echo drew 2 rows, budget 1; exit 1"]')
        got = self.run_cli("for-paths", "--checks", "ci/x", map_text=over)
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertIn("count budget failed", got.stderr)
        self.assertIn("drew 2 rows", got.stderr)
        got = self.run_cli("for-paths", "--checks", "ci/x", map_text=self.MAP)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)


def old_literal_prefix(glob: str) -> str:
    """The per-segment walk literal_prefix replaced: the oracle for the one-search version."""
    lead: list[str] = []
    for part in glob.split("/"):
        if any(ch in part for ch in "*?["):
            return "/".join(lead)
        lead.append(part)
    return glob


class ForPathsRunTest(unittest.TestCase):
    """`for-paths --run`: only a measured over-budget result fails; a missing or failing bench, or a broken map,
    warns and passes."""

    @staticmethod
    def area(run: str, budget_s: float | None = 1.0) -> str:
        budget = f"budget_s = {budget_s}\n" if budget_s is not None else ""
        return f'[[area]]\nname = "t"\npaths = ["zz-run"]\nrun = ["""{run}"""]\n{budget}'

    def run_cli(self, map_text: str, *extra):
        return ForPathsCliTest.run_cli(self, "--run", "--timeout", "20", *extra, "zz-run/x.py", map_text=map_text)

    @_fork_case
    def test_over_budget_fails(self):
        got = self.run_cli(self.area("echo bench_seconds=5.0", 1.0))
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertIn("over-budget", got.stdout)
        self.assertIn("over its 1 s budget", got.stderr)

    @_fork_case
    def test_under_budget_passes_and_reports_the_bench_measurement(self):
        got = self.run_cli(self.area("echo bench_seconds=0.25", 1.0), "--json")
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn('"seconds": 0.25', got.stdout)
        self.assertIn('"measured": "bench"', got.stdout)

    @_fork_case
    def test_missing_bench_passes(self):
        got = self.run_cli(self.area("no-such-bench-tool-zz --scale 10"))
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("missing", got.stdout)
        self.assertIn("fail open", got.stderr)

    @_fork_case
    def test_failing_bench_passes(self):
        got = self.run_cli(self.area("echo bench_seconds=9; exit 3"))
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("error", got.stdout)

    @_fork_case
    def test_no_budget_never_fails(self):
        got = self.run_cli(self.area("echo bench_seconds=99", None))
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)

    @_fork_case
    def test_broken_map_passes(self):
        for text in ("[[area]]\nname = 1\n", self.area("true", -1), '[[area]]\nname = "t"\npaths = ["zz-run"]\nrun = "true"\n'):
            got = self.run_cli(text)
            self.assertEqual(got.returncode, 0, got.stderr)
            self.assertIn("area default", got.stderr)

    def test_one_run_per_command_under_the_tightest_budget(self):
        rules = rel.parse('''
[[area]]
name = "a"
paths = ["p"]
run = ["b1"]
budget_s = 3
[[area]]
name = "b"
paths = ["p/q"]
run = ["b1", "b2"]
budget_s = 2
''')
        runs = rel.runs_for(rel.plan(rel.Index(rules), ["p/x", "p/q/y"]))
        self.assertEqual([(r["cmd"], r["budget_s"]) for r in runs], [("b1", 2.0), ("b2", 2.0)])

    def test_literal_prefix_matches_the_segment_walk(self):
        globs = [g for r in _default_index().rules for g in r.globs] + ["*.rs", "**/x", "a/b*/c", "a/[x]/y", "a/b/"]
        self.assertEqual([g for g in globs if rel.literal_prefix(g) != old_literal_prefix(g)], [])

    @unittest.skipUnless(os.environ.get("CMUX_BENCH_WALL"), "wall-clock check: set CMUX_BENCH_WALL=1 (a quiet host)")
    def test_mapped_self_bench_runs_flat_at_ten_times_the_rules(self):
        one, ten = (min(rel.self_bench(2000, k) for _ in range(2)) for k in (1, 10))
        self.assertLess(ten, one * 3 + 0.1, f"self-bench: 10x rules {ten:.2f} s vs {one:.2f} s (want < 3x)")



def setUpModule() -> None:
    RelevanceIndexTest.setUpClass()
    RelevanceMapFileTest.setUpClass()
    _run_cases_in_fork_pool(
        RelevanceIndexTest,
        RelevanceMapFileTest,
        ForPathsCliTest,
        AreaOwnsReds,
        ForPathsRunTest,
    )


if __name__ == "__main__":
    unittest.main()
