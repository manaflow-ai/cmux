#!/usr/bin/env python3
"""The react-apps-check shards a pull request runs: shard 1, and each other shard that holds a test the change
touches. A feat-cmux-next push runs every shard (ci-web.yml calls this only on a pull request).

    webviews_pr_shards.py --base REF [--head REF] --count N [--repo DIR]
    webviews_pr_shards.py --all --count N        # every shard: a push, the full-ci label, a failed pick
    webviews_pr_shards.py --base REF [--head REF] --count N --files-of 1,3   # those shards' test files
    webviews_pr_shards.py --base REF [--head REF] --count N --direct-out F   # also shard 1's and the job's touched tests
    webviews_pr_shards.py --base REF [--head REF] --count N --files-out F    # also write picked shards' test files in one pass

Prints the shard matrix as JSON (`[{"shard": 1, "shard_count": N}, ...]`) on stdout, and why on stderr.

Leo, 2026-11-21: "id rather we simply cut stuff now and revisit later." Over 11-13..19 (16,970 pull request heads,
cmuxterm-hq docs/ci/bottleneck-and-skip-candidates-2026-11-21.md), shards 2 to 12 were 20.5% of pull request
runner-minutes and never caught a red that no other check caught (0 of 3,078 heads); shard 1 caught 9 of its own. So
a pull request runs:
  - shard 1 always (it holds the shard-independent checks: Oxlint, Oxfmt, type check, budgets, PR-scoped rules);
  - the touched tests of the shards from 2 to N, inside shard 1's job: a test file the change edits, or a test that itself
    imports a changed webviews file (one hop of webviews_affected.py's import graph, not its closure, and not its
    always-run set: the browser, Vite and file-reading tests that run on nearly every change are what the 0% above
    measured skipping; the closure put a test of every shard behind any shared module);
    shard 1 runs only those touched tests (--direct-out), not each shard's whole share of the affected closure, and
    no second job up to FOLD_MAX of them: a second job paid its own checkout, install, bundle build and engines for
    a median of 1 test file (with_shard1). Shard 1 runs all its checks and, of the tests, only the touched ones (none when the change
    touches none), not its whole share of the closure: for a source edit the closure was nearly every file (2,776 of
    3,170 test files for 56 changed paths, job 137236617956), about 37 of shard 1's 48 minutes. Its 9 own catches
    over 11-13..19 were its checks: on a pull request Test webviews is continue-on-error and the job fails only on
    its gate steps (a test red is react-apps-base-check's), and it keeps every gate step;
  - every shard for a build or runner input (webviews_affected.EVERYTHING: package.json, bun.lock, vite configs, the
    runner scripts, ci-web.yml, this file, the preload and what it imports). A path outside webviews/ that a webviews
    file names as a quoted literal (a test reading a Swift source or fixture by path, web-bundle-key.py named_paths)
    counts by those namers: the tests among them and the tests importing them. A test helper (test/support/) or
    webviews script (webviews/scripts/) counts as a source here: the tests that import it, or that are or import a
    module reading it as data. A deleted source counts by the files that still name it in an import;
  - shard 1 and two sampled shards when the change's only every-shard input is ci-web.yml or a selection script
    (SAMPLED: webviews_affected.py, focused_tests.py, this file), with shard 1 running the touched tests from the
    rest of the change. The two come from the head commit, so each push of a CI iteration runs a different pair. On 98
    replayed every-shard heads from 2026-11-21 13Z to 11-22 07Z, ci-web.yml edits were 37 heads and 39% of their
    minutes; every one changed the react-apps-check jobs, so they still run shard 1's checks and two shards' whole
    file lists rather than none. The full-ci label runs every shard (into feat-cmux-next only with
    CI_WEBVIEWS_FULL_TO_BATCH=0: its post-merge batch runs them); CI_WEBVIEWS_CI_EDIT_SAMPLE=0 (a repository
    variable) runs every shard for them again, as before.
A shard's files come from the very split it makes itself (run-webviews-tests.sh CMUX_WEB_TEST_LIST_ONLY with the
run's one duration manifest, widths and head start, passed in the environment), so the pick and the shards agree.
Every feat-cmux-next post-merge batch still runs all N shards over every file: a red a skipped shard would have
caught shows on the base's next batch run (cmux-next-post-merge.yml, suite `web`) and its base-red tracking.

Any error picks every shard: the pick may only ever run more.

--files-of prints the test files (webviews-relative, one a line) that the named shards run for this change, from the
same split. react-apps-base-early replays the base's red files only among them (RFD 0023 item 3, cmuxterm-hq
docs/rfd/0023-ci-cd-design.md): a head red can only be in a file a head shard ran, so a base verdict on any other file
is never read. Any error exits non-zero and prints nothing; the job then keeps its whole affected list.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import random
import re
import subprocess
import tempfile
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import webviews_affected as wa  # noqa: E402

RUNNER = Path(__file__).resolve().parent / "run-webviews-tests.sh"
# Build inputs webviews_affected.EVERYTHING lists that a pull request's pick treats as sources: test helpers and
# webviews scripts. On 11-20's merges they made 14 of 17 every-shard picks; the import graph reaches their tests.
HOP = re.compile(r"^webviews/(test/support/|scripts/)")
# A JS block or line comment (a line comment starts a line or follows a space, so `https://` in a string stays).
# Inputs whose edit changes how the shards run or pick, not what a test imports: every shard before; now shard 1 and
# SAMPLE_COUNT sampled shards (pick below), unless CI_WEBVIEWS_CI_EDIT_SAMPLE is 0.
SAMPLED = re.compile(r"^(\.github/workflows/ci-web\.yml|scripts/ci/(webviews_affected|focused_tests|webviews_pr_shards)\.py)$")
SAMPLE_COUNT = 2
SAMPLE_WHY = "sampled shards"
# Push classes (Leo, 2026-11-22: "there must surely be some changes which can get the fast track route. like a nexus
# card."). Every pull request push gets one, named in the step summary with the rule that fired:
#   fast:    every changed file is a doc no webviews file names, or a comment-only edit with no tool directive: shard 1
#            runs its shard-independent checks (Oxlint, Oxfmt, type check, budgets, PR-scoped rules) and no test file;
#   sampled: shard 1 and the touched tests; when the change has an every-shard input outside FULL, also two shards
#            sampled from the head commit (the base batch runs every shard and bisects a red to its PR);
#   full:    a FULL path below, the full-ci label, a base push, the base batch, or a failed pick: every shard. A FULL
#            path on a pull request into feat-cmux-next is sampled instead (full_to_batch): its batch runs every shard.
# The repository variable CI_WEBVIEWS_PUSH_CLASSES=0 runs the pick as it was before the classes.
# FULL stays short: each is an input whose miss only a full run can show, because it decides what every shard runs.
FULL = (
    (re.compile(r"^scripts/ci/run-webviews-tests\.sh$"),
     "the test runner: a slip can run no file, or skip its retries, in every shard and still pass"),
    (re.compile(r"^scripts/ci/webviews_test_shards\.py$"),
     "the shard splitter: a bad split drops or repeats files between shards, which sampled shards cannot see"),
    (re.compile(r"^scripts/ci/webviews_test_results\.py$"),
     "the result parser: a misread turns reds green in every shard"),
    (re.compile(r"^webviews/(package\.json|bun\.lock|bunfig\.toml)$"),
     "a dependency or toolchain pin: a new bun, React or test library version changes every test file"),
    (re.compile(r"^webviews/test/preload"), "the test preload: every test file loads it first"),
)
DOCS = re.compile(r"\.(md|markdown|rst|txt)$", re.I)
SLASH_COMMENT = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".mts", ".cts", ".css")
HASH_COMMENT = (".py", ".sh", ".bash", ".yml", ".yaml", ".toml")
# A comment some tool reads: an edit to one is a code change (types, lint, bundling, test environment, tree shaking).
DIRECTIVE = re.compile(r"@ts-|eslint|oxlint|oxfmt|biome|prettier|@vite|@vitest|@jest|@jsx|@refresh|webpack|"
                       r"__PURE__|__NO_SIDE_EFFECTS__|istanbul|c8 |<reference|sourceMappingURL|noqa|type:|"
                       r"shellcheck|yaml-language-server|#!|-\*-", re.I)
COMMENT = re.compile(r"/\*[\s\S]*?\*/|(?:^|(?<=\s))//[^\n]*", re.M)


def matrix(shards: list[int], count: int) -> str:
    return json.dumps([{"shard": shard, "shard_count": count} for shard in shards], separators=(",", ":"))


def read_beyond_imports(selector: "wa.Selector", f: str) -> tuple[str, set[str]]:
    """Why a helper or script change must run every shard ("" when it need not), and the modules that read it.

    A vite or compiler config (a code file at the top of webviews/) that imports it, directly or not, or names its
    path (`new URL("./scripts/lint/x.mjs")`) feeds every bundle a test may load: every shard. A module some test
    reaches that names its path without importing it reads it as data, and one that reads files and quotes its
    basename (10 or more characters, outside comments) may read it by a joined path: none of those is an import edge,
    so those readers stand for it as a changed source would (their tests, and the tests importing them). On
    2026-11-21 13Z to 11-22 07Z such reads sent baselines and capture files to all 12 shards. A script only shard 1's
    checks run (package.json scripts, a check's own baseline) needs no other shard: shard 1 always runs.
    """
    rel = f.removeprefix(wa.WEB)
    name = Path(f).name
    importers = selector.graph.importers.get(f, set())
    for source in selector.text:
        if "/" not in source.removeprefix(wa.WEB) and source.endswith(wa.ft.EXTENSIONS) and wa.EVERYTHING.search(source) \
                and (f in selector.closure(source) or rel in selector.text[source]):
            return f"{f} is loaded by the build input {source}", set()
    reached = set().union(*(selector.closure(t) for t in selector.graph.tests))
    # The route-mapped browser tests (selector.gallery) left the always-run set but still reach the reviewed harness,
    # which reads files: their modules may read a script by name as before.
    readers_of = selector.always | set(getattr(selector, "gallery", {}))
    reads = set().union(*(selector.closure(t) for t in readers_of)) if readers_of else set()
    quoted = re.compile(r"[\"'`]" + re.escape(name) + r"[\"'`]")
    readers: set[str] = set()
    for source in sorted(reached - importers - {f}):
        text = COMMENT.sub("", selector.text.get(source, ""))
        if rel in text or f in text or source in reads and len(name) >= wa.NAME_MIN and quoted.search(text):
            if not wa.NARROW:
                return f"{f} is read as data by {source}", set()
            readers.add(source)
    return "", readers


WEB_BUNDLE_KEY = Path(__file__).resolve().parents[1] / "cmux-next" / "web-bundle-key.py"


def out_of_tree_reads(selector: "wa.Selector") -> dict[str, set[str]]:
    """{path outside webviews/: the webviews files naming it} by web-bundle-key.py's named_paths, the rule that routes
    react-apps-check on such a path (its --checked inputs), so the router and the pick agree. Raises when the key
    script will not load: touched() then runs every shard."""
    # Kept on the selector itself: a cache keyed by id(selector) handed a new Selector the reads of a freed one that
    # had the same id (a test building one Selector per change saw another tree's reads).
    reads = getattr(selector, "_out_of_tree_reads", None)
    if reads is None:
        import importlib.util
        spec = importlib.util.spec_from_file_location("cmux_web_bundle_key", WEB_BUNDLE_KEY)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        tops = module.repo_tops(str(selector.root))
        reads = {}
        for source, text in selector.text.items():
            for target in module.named_paths(source, text, tops):
                reads.setdefault(target, set()).add(source)
        selector._out_of_tree_reads = reads
    return reads


def build_input(f: str) -> str:
    return f"{f} is a build or runner input" if wa.EVERYTHING.search(f) and not HOP.search(f) else ""


def touched(selector: "wa.Selector", files: list[str]) -> tuple[set[str] | None, str]:
    """The tests the change touches directly (repo paths), or None for every shard, and why."""
    out: set[str] = set()
    for f in files:
        if f in selector.preload or build_input(f):
            return None, f"{f} is a build or runner input"
        if wa.EVERYTHING.search(f):
            # A test helper or webviews script (not the preload's): the tests that import it, as for a source, unless a
            # build input loads it or a file reads it as data (below). A file nothing imports or names touches none.
            why, readers = read_beyond_imports(selector, f)
            if why:
                return None, why
            for source in readers | {f}:
                out |= {source} & selector.graph.tests
                out |= {t for t in selector.graph.importers.get(source, ()) if t in selector.graph.tests}
            continue
        if not f.startswith(wa.WEB):
            # A path outside webviews/ that a webviews file names (a test reading a Swift source, fixture or schema by
            # path): those namers stand for it as a changed source would, one hop (the tests among them, and the tests
            # importing them). #64614 deleted a Swift file heldMessage.test.tsx read by path and it went red on base
            # unseen. Any other path outside webviews/ touches no test (shard 1's checks still run).
            try:
                namers = out_of_tree_reads(selector).get(f, set())
            except Exception as error:  # noqa: BLE001  (the pick may only ever run more)
                return None, f"the webviews reads of {f} are unknown ({error})"
            out |= {t for t in namers if t in selector.graph.tests}
            out |= {t for n in namers for t in selector.graph.importers.get(n, ()) if t in selector.graph.tests}
            continue
        if f in selector.graph.tests:
            out.add(f)
            continue
        if not (selector.root / f).exists() and f.endswith(wa.ft.EXTENSIONS) and not wa.ft.WEB_TEST.search(f):
            # A deleted source: the files that still name it in an import stand for it (a broken one fails the type
            # check, an edited one is in the diff): those that are tests, and the tests importing them.
            namers = selector.deleted_namers(f)
            if namers is None:
                return None, f"{f} was deleted, and a non-code file or a short name may load it"
            out |= {t for t in namers if t in selector.graph.tests}
            out |= {t for n in namers for t in selector.graph.importers.get(n, ()) if t in selector.graph.tests}
            continue
        # One hop: the tests that import the changed file themselves. The whole import closure reached 278 to 1,856
        # tests for one source edit on 2026-11-20's feat-cmux-next commits, every shard every time.
        out |= {t for t in selector.graph.importers.get(f, ()) if t in selector.graph.tests}
    return out, ""


def shard_files(repo: Path, shard: int, count: int, selected: set[str] | None) -> set[str]:
    """SHARD's test files (repo paths), as run-webviews-tests.sh splits them with this environment."""
    env = dict(os.environ, CMUX_WEB_TEST_LIST_ONLY="1", CMUX_WEB_TEST_SHARD=str(shard), CMUX_WEB_TEST_SHARD_COUNT=str(count))
    env.pop("CMUX_WEB_TEST_FILES", None)
    env.pop("CMUX_WEB_TEST_FILES_FROM", None)
    with tempfile.NamedTemporaryFile("w", suffix=".files", delete=False) as listing:
        if selected:  # an empty selection lists every file, as an empty CMUX_WEB_TEST_FILES did
            # Through a file: a full-ci closure is past the 128 KiB one environment variable may hold (E2BIG),
            # and that failed pick ran all 8 shards in place of the sampled 3.
            listing.write("\n".join(sorted(f.removeprefix(wa.WEB) for f in selected)) + "\n")
            env["CMUX_WEB_TEST_FILES_FROM"] = listing.name
    try:
        out = subprocess.run(["bash", str(RUNNER)], cwd=repo / "webviews", env=env, capture_output=True, text=True,
                             check=True).stdout
    except subprocess.CalledProcessError as err:
        # The runner's own words, so a failed pick (which runs every shard) says why (run 45934349255 did not).
        tail = (err.stderr or "").strip().splitlines()[-3:]
        raise RuntimeError(f"run-webviews-tests.sh exit {err.returncode}: {' | '.join(tail)[-400:]}") from err
    finally:
        os.unlink(listing.name)
    return {wa.WEB + line for line in out.splitlines() if line}


_DEFAULT_SHARD_FILES = shard_files


def all_shard_files(repo: Path, count: int, selected: set[str] | None,
                    shards: list[int] | None = None) -> dict[int, set[str]]:
    """Every requested shard's test files (repo paths) in one run-webviews-tests.sh pass (instead of COUNT spawns).

    When a test monkeypatches shard_files, delegates to shard_files for each requested shard so test doubles keep
    working identically.
    """
    wanted = list(range(1, count + 1)) if shards is None else list(shards)
    if shard_files is not _DEFAULT_SHARD_FILES:
        return {shard: shard_files(repo, shard, count, selected) for shard in wanted}
    env = dict(os.environ, CMUX_WEB_TEST_LIST_ALL_SHARDS="1", CMUX_WEB_TEST_SHARD_COUNT=str(count))
    env.pop("CMUX_WEB_TEST_SHARD", None)
    env.pop("CMUX_WEB_TEST_LIST_ONLY", None)
    env.pop("CMUX_WEB_TEST_FILES", None)
    env.pop("CMUX_WEB_TEST_FILES_FROM", None)
    with tempfile.NamedTemporaryFile("w", suffix=".files", delete=False) as listing:
        if selected:
            listing.write("\n".join(sorted(f.removeprefix(wa.WEB) for f in selected)) + "\n")
            env["CMUX_WEB_TEST_FILES_FROM"] = listing.name
    try:
        out = subprocess.run(["bash", str(RUNNER)], cwd=repo / "webviews", env=env, capture_output=True, text=True,
                             check=True).stdout
    except subprocess.CalledProcessError as err:
        tail = (err.stderr or "").strip().splitlines()[-3:]
        raise RuntimeError(f"run-webviews-tests.sh exit {err.returncode}: {' | '.join(tail)[-400:]}") from err
    finally:
        os.unlink(listing.name)
    by_shard: dict[int, set[str]] = {s: set() for s in range(1, count + 1)}
    for line in out.splitlines():
        if not line:
            continue
        shard_str, _, rel = line.partition("\t")
        by_shard[int(shard_str)].add(wa.WEB + rel)
    return by_shard


def with_shard1(repo: Path, count: int, selected: set[str] | None, direct: set[str],
                hits: dict[int, set[str]], split: dict[int, set[str]] | None = None) -> dict[int, list[str]]:
    """Shard 1's touched tests (webviews-relative, maybe none): its own, as it splits SELECTED (None: every file), and
    every touched test in the shards past 1 that HITS holds (each shard's touched tests, repo paths).

    An entry for shard 1, even an empty one, runs those tests in place of its share of the closure; an every-shard
    pick writes none, and shard 1 runs its whole share. The touched tests outside shard 1 ran in a second job before
    (the lowest shard holding one): that job paid its own checkout, install, bundle build and engines, about 5 min
    on the owned runner, for a median of 1 test file (11-22 20Z to 11-23 02Z), and shard 1 pays them already.
    """
    mine = ((split[1] if split is not None and 1 in split else shard_files(repo, 1, count, selected)) & direct) if direct else set()
    for hit in hits.values():
        mine |= hit
    return {1: sorted(f.removeprefix(wa.WEB) for f in mine)}


# A pull request's touched tests outside shard 1 run in shard 1's own job when they are this many or fewer: a second
# job paid its own runner start, checkout, install, bundle build and engines (about 10 of the 17 minutes a median
# one-file second job took, 891 of them a day) to run a handful of files. More than this keep their own job, so shard 1
# does not become the long pole. Leo, 2026-11-24: "de facto, im asking for 99% fewer minutes of ci time, period."
FOLD_MAX = 40
# When CMUX_WEB_TEST_DURATIONS is present, also avoid piling >4 min of slow browser/dev-server tests into one job:
# PR #87524 put 80 touched tests (including 8 dev-server/browser files, 760 s) into shard 2 while shard 1 ran in 12 s.
FOLD_MAX_SECONDS = 240.0
DIRECT_SHARD_TARGET_SECONDS = 180.0
DIRECT_DEFAULT_SECONDS = 4.0
MAX_DIRECT_EXTRA_SHARDS = 4


def load_durations() -> dict[str, float]:
    path = os.environ.get("CMUX_WEB_TEST_DURATIONS", "").strip()
    if not path:
        return {}
    try:
        raw = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    return {
        str(k): float(v)
        for k, v in raw.items()
        if isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v < 86400
    }


def split_outside(
    outside: list[str],
    hits: dict[int, set[str]],
    count: int,
    durations: dict[str, float] | None = None,
) -> tuple[list[int], dict[int, list[str]]]:
    """Pack OUTSIDE (webviews-relative touched tests outside shard 1) across 1..MAX_DIRECT_EXTRA_SHARDS shards
    using longest-processing-time-first duration balancing."""
    dur = load_durations() if durations is None else durations
    by_files = max(1, math.ceil(len(outside) / max(FOLD_MAX, 40)))
    has_measured = any(f in dur for f in outside)
    total_s = sum(dur.get(f, DIRECT_DEFAULT_SECONDS) for f in outside)
    by_dur = max(1, math.ceil(total_s / DIRECT_SHARD_TARGET_SECONDS)) if has_measured else 1
    extra_count = min(MAX_DIRECT_EXTRA_SHARDS, max(1, count - 1), len(outside), max(by_files, by_dur))
    chosen = sorted(hits)[:extra_count]
    if len(chosen) < extra_count:
        extra = [s for s in range(2, count + 1) if s not in chosen][: extra_count - len(chosen)]
        chosen = sorted([*chosen, *extra])
    if len(chosen) == 1:
        return chosen, {chosen[0]: sorted(outside)}
    loads = {s: 0.0 for s in chosen}
    buckets: dict[int, list[str]] = {s: [] for s in chosen}
    for f in sorted(outside, key=lambda x: (-dur.get(x, DIRECT_DEFAULT_SECONDS), x)):
        target = min(chosen, key=lambda s: (loads[s], len(buckets[s]), s))
        buckets[target].append(f)
        loads[target] += dur.get(f, DIRECT_DEFAULT_SECONDS)
    return chosen, {s: sorted(files) for s, files in buckets.items()}


def should_fold(outside: list[str], durations: dict[str, float] | None = None) -> bool:
    if len(outside) > FOLD_MAX:
        return False
    dur = load_durations() if durations is None else durations
    if not any(f in dur for f in outside):
        return True
    return sum(dur.get(f, DIRECT_DEFAULT_SECONDS) for f in outside) <= FOLD_MAX_SECONDS


def fold_into_shard1(repo: Path, count: int, selected: set[str] | None, direct: set[str],
                     own: dict[int, list[str]], split: dict[int, set[str]] | None = None) -> dict[int, list[str]]:
    """Shard 1's touched tests plus every test OWN names, as one list for shard 1 alone."""
    mine = with_shard1(repo, count, selected, direct, {}, split=split)[1]
    extra = [f for files in own.values() for f in files]
    return {1: sorted({*mine, *extra})}


def distribute_sampled_hits(
    repo: Path,
    count: int,
    direct: set[str],
    hits: dict[int, set[str]],
    sample: list[int],
    needed: list[int],
    split: dict[int, set[str]] | None = None,
) -> tuple[list[int], dict[int, list[str]], str]:
    """Place touched tests from non-sampled shards (`hits`) on shard 1 up to FOLD_MAX, or spread them round-robin
    across extra shards from `needed` so shard 1 never overflows FOLD_MAX extra tests on a wide/sampled PR.
    """
    if not hits:
        return sorted({1, *sample}), with_shard1(repo, count, None, direct, {}, split=split), ""
    all_outside = sorted({f.removeprefix(wa.WEB) for hit in hits.values() for f in hit})
    outside = len(all_outside)
    if outside <= FOLD_MAX or not needed:
        return (
            sorted({1, *sample}),
            with_shard1(repo, count, None, direct, hits, split=split),
            f", and {outside} touched tests in shard 1",
        )
    cap = max(1, FOLD_MAX)
    k = min(len(needed), (outside + cap - 1) // cap)
    extra = sorted((sorted(hits) + [s for s in needed if s not in hits])[:k])
    buckets: dict[int, list[str]] = {s: [] for s in extra}
    for idx, path in enumerate(all_outside):
        buckets[extra[idx % k]].append(path)
    own = {**{s: sorted(files) for s, files in buckets.items()}, **with_shard1(repo, count, None, direct, {}, split=split)}
    return (
        sorted({1, *sample, *extra}),
        own,
        f", and {outside} touched tests across {k} extra shards ({','.join(map(str, extra))})",
    )


def sampled_shards(head_sha: str, count: int) -> list[int]:
    """SAMPLE_COUNT shards from 2 to COUNT, the same for one head commit and different across commits."""
    rest = list(range(2, count + 1))
    return sorted(random.Random(head_sha).sample(rest, min(SAMPLE_COUNT, len(rest))))


def pick(repo: Path, base: str, head: str, count: int,
         _ctx: dict | None = None) -> tuple[list[int], str, dict[int, list[str]]]:
    """The shards to run, why, and for each shard from 2 to N its touched tests (webviews-relative)."""
    everything = list(range(1, count + 1))
    try:
        files = wa.changed(repo, base, head)
    except subprocess.CalledProcessError as err:
        return everything, f"cannot diff {base}..{head} ({err.stderr.strip()})", {}
    selector = wa.Selector(repo)
    if _ctx is not None:
        _ctx["files"] = files
        _ctx["selector"] = selector
    sampled_inputs = sorted(f for f in files if SAMPLED.search(f))
    if sampled_inputs and os.environ.get("CI_WEBVIEWS_CI_EDIT_SAMPLE", "1") != "0":
        # The rest of the change decides as it would alone: a build input there still runs every shard.
        direct, why = touched(selector, [f for f in files if not SAMPLED.search(f)])
        if direct is None:
            return everything, why, {}
        head_sha = subprocess.run(["git", "-C", str(repo), "rev-parse", head], capture_output=True, text=True,
                                  check=True, timeout=30).stdout.strip()
        sample = sampled_shards(head_sha, count)
        # The sampled shards run their whole split (the selection is every file for these inputs); touched tests
        # in the other shards past 1 run in shard 1 up to FOLD_MAX, or spread across extra shards past FOLD_MAX.
        needed = [shard for shard in everything[1:] if shard not in sample]
        split = all_shard_files(repo, count, None, needed) if direct else {}
        hits = {shard: split[shard] & direct for shard in needed if direct}
        hits = {shard: hit for shard, hit in hits.items() if hit}
        picked_shards, own, extra_why = distribute_sampled_hits(repo, count, direct, hits, sample, needed, split=split)
        why = (f"{', '.join(sampled_inputs)} changed: shard 1 and {SAMPLE_WHY} {','.join(map(str, sample))} of "
               f"{count} (from head {head_sha[:12]}){extra_why}")
        return picked_shards, why, own
    direct, why = touched(selector, files)
    if direct is None:
        return everything, why, {}
    if not direct:
        return [1], "the change touches no webviews test", {1: []}
    selected, _ = selector.select(files)  # what each shard runs (None: every file), as the shards pick it
    split = all_shard_files(repo, count, selected, everything[1:])
    if _ctx is not None:
        _ctx["selected"] = selected
        _ctx["has_selected"] = True
        _ctx["split"] = split
    hits = {shard: split[shard] & direct for shard in everything[1:]}
    hits = {shard: hit for shard, hit in hits.items() if hit}
    if not hits:
        return [1], f"{len(direct)} touched tests, all in shard 1", with_shard1(repo, count, selected, direct, {}, split=split)
    # One job carries every touched test outside shard 1: a dozen files do not need a runner each, and each shard
    # job pays its own checkout, install and engines before its first test. It takes the lowest picked number.
    outside = sorted(f.removeprefix(wa.WEB) for hit in hits.values() for f in hit)
    if should_fold(outside):
        return ([1], f"{len(direct)} touched tests, {len(outside)} outside shard 1 folded into shard 1's job",
                fold_into_shard1(repo, count, selected, direct, {min(hits): outside}, split=split))
    chosen, own = split_outside(outside, hits, count)
    if len(chosen) == 1:
        why = f"{len(direct)} touched tests, {len(outside)} outside shard 1 in one job"
    else:
        why = f"{len(direct)} touched tests, {len(outside)} outside shard 1 balanced across {len(chosen)} jobs"
    return ([1, *chosen], why, {**own, **with_shard1(repo, count, selected, direct, {}, split=split)})


def classes_on() -> bool:
    return os.environ.get("CI_WEBVIEWS_PUSH_CLASSES", "1") != "0"


# The base whose post-merge batch runs every shard (cmux-next-post-merge.yml, suite `web`): a pull request into it
# with a FULL path runs the sampled pick, and the full matrix runs once per batch, which bisects a red to its pull
# request and opens the revert. Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period."
# Over 11-24T01..11-25T01, 44 pull request runs ran all 8 shards: 21.2k runner-minutes, about 480 a run, against
# 38k for the 1,639 runs of one or two shards. CI_WEBVIEWS_FULL_TO_BATCH=0 (a repository variable) runs every shard
# for them again; another base still runs every shard, and so does the full-ci label on another base. Into
# feat-cmux-next a full-ci (land-tier) head picks too (ci-web.yml, 2026-11-26): the batch runs the matrix after merge.
BATCHED_BASE = "feat-cmux-next"
BATCHED_WHY = "every shard runs in the feat-cmux-next post-merge batch"


def full_to_batch() -> bool:
    """A FULL path on this pull request runs the sampled pick: its base batches every shard after the merge."""
    return (os.environ.get("CI_WEBVIEWS_PR_BASE", "") == BATCHED_BASE
            and os.environ.get("CI_WEBVIEWS_FULL_TO_BATCH", "1") != "0")


# webviews/package.json is on FULL for its pins: a new bun, React or test library version changes every test file. An
# edit to its "scripts" alone moves no pin (bun.lock, a FULL path of its own, holds the versions). package.json alone
# made 20 of the 38 every-shard pull request picks of 11-23 18Z..11-24 18Z, and this rule passes 4 of its 7 merged
# edits of 11-18..24 (each a new check:NAME and its check:pieces line). Such an edit is an every-shard input outside
# FULL, so sampled, unless the test run names a script it changes (`run NAME` in the runner or under webviews/test/,
# a comment or a fixture string too): then that script may be a runner input, and the edit stays FULL.
PACKAGE = "webviews/package.json"
SCRIPT_CALLERS = ("scripts/ci/run-webviews-tests.sh", "webviews/test/")


def json_or_none(text: str | None) -> dict | None:
    try:
        value = json.loads(text) if text is not None else None
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def scripts_only(repo: Path, base: str, head: str) -> bool:
    """Whether webviews/package.json's edit changes only "scripts", and none the test run calls."""
    before, after = json_or_none(git_show(repo, base, PACKAGE)), json_or_none(git_show(repo, head, PACKAGE))
    if before is None or after is None:
        return False
    rest = lambda value: {k: v for k, v in value.items() if k != "scripts"}  # noqa: E731
    if rest(before) != rest(after):
        return False
    old, new = before.get("scripts") or {}, after.get("scripts") or {}
    if not isinstance(old, dict) or not isinstance(new, dict):
        return False
    names = sorted(k for k in set(old) | set(new) if old.get(k) != new.get(k))
    if not names:
        return True
    callers = subprocess.run(["git", "-C", str(repo), "grep", "-I", "-h", "-E", "-e", r"\brun\b", head, "--",
                              *SCRIPT_CALLERS], capture_output=True, text=True)
    if callers.returncode not in (0, 1):
        return False
    called = re.compile(r"\brun[\s\"',]+(" + "|".join(re.escape(n) for n in names) + r")(?![\w:-])")
    return not called.search(callers.stdout)


def full_rule(files: list[str], repo: Path | None = None, base: str = "", head: str = "") -> str:
    """Why the change needs every shard as a FULL path ("" when none is)."""
    for f in files:
        if f == PACKAGE and repo is not None and scripts_only(repo, base, head):
            continue
        for pattern, why in FULL:
            if pattern.search(f):
                return f"{f} is {why}"
    return ""


def git_show(repo: Path, ref: str, path: str) -> str | None:
    """PATH's text at REF, or None when it is absent or not text (a font or an image is never a comment-only edit)."""
    # A blobless checkout may need the network for the parent. A slow optional
    # comment check must leave time for the conservative code-change path.
    try:
        out = subprocess.run(["git", "-C", str(repo), "show", f"{ref}:{path}"], capture_output=True, timeout=10)
    except subprocess.TimeoutExpired:
        return None
    if out.returncode != 0:
        return None
    try:
        return out.stdout.decode("utf-8")
    except UnicodeDecodeError:
        return None


def _git_show_many(repo: Path, specs: list[str], *, timeout: float = 20.0) -> dict[str, str | None] | None:
    """Read many `<ref>:<path>` UTF-8 blobs in one `git cat-file --batch` call; None on error/timeout."""
    unique = list(dict.fromkeys(specs))
    if not unique:
        return {}
    if any("\n" in s or "\r" in s for s in unique):
        return None
    payload = "".join(f"{s}\n" for s in unique).encode("utf-8")
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "cat-file", "--batch"],
            input=payload,
            capture_output=True,
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    stdout = proc.stdout
    pos = 0
    n = len(stdout)
    obj_types = (b"blob", b"tree", b"commit", b"tag")
    result: dict[str, str | None] = {}
    for spec in unique:
        if pos >= n:
            result[spec] = None
            continue
        nl = stdout.find(b"\n", pos)
        if nl < 0:
            result[spec] = None
            pos = n
            continue
        header = stdout[pos:nl]
        pos = nl + 1
        parts = header.split(b" ")
        if len(parts) == 3 and parts[1] in obj_types and parts[2].isdigit():
            size = int(parts[2])
            body = stdout[pos:pos + size]
            pos += size + 1
            if parts[1] == b"blob":
                try:
                    result[spec] = body.decode("utf-8")
                except UnicodeDecodeError:
                    result[spec] = None
            else:
                result[spec] = None
        else:
            result[spec] = None
    return result


_DEFAULT_GIT_SHOW = git_show


def strip_comments(text: str, path: str) -> str:
    """TEXT without its comments and blank space, for telling a comment-only edit."""
    if path.endswith(SLASH_COMMENT):
        text = COMMENT.sub("", text)
    else:
        text = re.sub(r"(?m)^\s*#.*$", "", text)
    return re.sub(r"\s+", " ", text).strip()


def changed_lines(before: str, after: str) -> list[str]:
    import difflib
    return [line[1:] for line in difflib.unified_diff(before.splitlines(), after.splitlines(), lineterm="", n=0)
            if line[:1] in "+-" and not line.startswith(("+++", "---"))]


def comment_only(path: str, before: str | None, after: str | None) -> bool:
    """Whether BEFORE to AFTER changes only comments (and blank lines), none of them a tool directive.

    Both checks must hold: every changed line is blank or a comment line, and the text without comments is the same
    (so a `* factor` continuation line, or a `//` inside a string, is never taken for a comment)."""
    if before is None or after is None or before == after:
        return False
    if path.endswith(SLASH_COMMENT):
        markers = ("//", "/*", "*")
    elif path.endswith(HASH_COMMENT):
        markers = ("#",)
    else:
        return False
    for line in changed_lines(before, after):
        stripped = line.strip()
        if stripped and (not stripped.startswith(markers) or DIRECTIVE.search(stripped)):
            return False
    return strip_comments(before, path) == strip_comments(after, path)


def doc_unread(selector: "wa.Selector", f: str) -> bool:
    """Whether F is a doc that no webviews file imports or names (its basename anywhere counts: `./x.md?raw`)."""
    if not DOCS.search(f) or selector.graph.importers.get(f):
        return False
    name = Path(f).name
    return not any(name in text for text in selector.text.values())


def fast_why(
    repo: Path,
    selector: "wa.Selector | None",
    base: str,
    head: str,
    f: str,
    *,
    _blobs: dict[str, str | None] | None = None,
) -> str:
    """Why F alone is a fast-track change ("" when it is not)."""
    if selector is not None and doc_unread(selector, f):
        return f"{f} is a doc no webviews file reads"
    if not (f.endswith(SLASH_COMMENT) or f.endswith(HASH_COMMENT)):
        return ""
    if _blobs is not None:
        before = _blobs.get(f"{base}:{f}")
        after = _blobs.get(f"{head}:{f}")
    else:
        before = git_show(repo, base, f)
        after = git_show(repo, head, f)
    if comment_only(f, before, after):
        return f"{f} changes only comments"
    return ""


_DEFAULT_FAST_WHY = fast_why


def classify(repo: Path, base: str, head: str, count: int,
             _ctx: dict | None = None) -> tuple[str, list[int], str, dict[int, list[str]]]:
    """(class, the shards to run, the rule that fired, the touched tests of the one shard past 1)."""
    everything = list(range(1, count + 1))
    try:
        files = wa.changed(repo, base, head)
    except subprocess.CalledProcessError as err:
        return "full", everything, f"cannot diff {base}..{head} ({err.stderr.strip()})", {}
    why = full_rule(files, repo, base, head)
    if why and not full_to_batch():
        return "full", everything, why, {}
    # For global inputs both touched() and Selector.select() decide from the path alone.
    # Building the import graph first can exhaust the 150s pick budget (job 155490065377)
    # and force all 24 shards. Keep doc reads and mixed changes on the normal path.
    global_only = bool(files) and all(build_input(f) and wa.EVERY_TEST.search(f) and not DOCS.search(f)
                                      for f in files)
    selector = None if global_only else wa.Selector(repo)
    if _ctx is not None:
        _ctx["files"] = files
        _ctx["selector"] = selector
        if global_only:
            _ctx["has_selected"] = True
            _ctx["selected"] = None
    batched_blobs: dict[str, str | None] | None = None
    if git_show is _DEFAULT_GIT_SHOW and fast_why is _DEFAULT_FAST_WHY and len(files) > 1:
        comment_specs: list[str] = []
        for f in files:
            if (f.endswith(SLASH_COMMENT) or f.endswith(HASH_COMMENT)) and not (
                selector is not None and doc_unread(selector, f)
            ):
                comment_specs.append(f"{base}:{f}")
                comment_specs.append(f"{head}:{f}")
        if comment_specs:
            batched_blobs = _git_show_many(repo, comment_specs)
    if batched_blobs is not None and fast_why is _DEFAULT_FAST_WHY:
        fast = {f: fast_why(repo, selector, base, head, f, _blobs=batched_blobs) for f in files}
    else:
        fast = {f: fast_why(repo, selector, base, head, f) for f in files}
    rest = [f for f in files if not fast[f]]
    if not rest and not why:
        shown = "; ".join(fast[f] for f in files[:3]) + (f"; and {len(files) - 3} more" if len(files) > 3 else "")
        return "fast", [1], f"{shown or 'no file changed'}: shard 1's checks, no test file", {}
    direct: set[str] = set()
    # A FULL path into the batched base: sampled, as a wide input is, and the batch runs every shard.
    wide: list[str] = [f"{why} ({BATCHED_WHY})"] if why else []
    for f in rest:
        if selector is None:
            wide.append(build_input(f))
            continue
        found, reason = touched(selector, [f])
        if found is None:
            wide.append(reason)
        else:
            direct |= found
    if wide:
        head_sha = subprocess.run(["git", "-C", str(repo), "rev-parse", head], capture_output=True, text=True,
                                  check=True, timeout=30).stdout.strip()
        sample = sampled_shards(head_sha, count)
        needed = [shard for shard in everything[1:] if shard not in sample]
        split = all_shard_files(repo, count, None, needed) if direct else {}
        hits = {shard: split[shard] & direct for shard in needed if direct}
        hits = {shard: hit for shard, hit in hits.items() if hit}
        picked_shards, own, extra_why = distribute_sampled_hits(repo, count, direct, hits, sample, needed, split=split)
        more = f" (and {len(wide) - 1} more)" if len(wide) > 1 else ""
        why = (f"{wide[0]}{more}: shard 1 and {SAMPLE_WHY} {','.join(map(str, sample))} of {count} (from head "
               f"{head_sha[:12]}){extra_why}")
        return "sampled", picked_shards, why, own
    if not direct:
        return "sampled", [1], "the change touches no webviews test: shard 1's checks, no test file", {1: []}
    selected, _ = selector.select(rest)
    split = all_shard_files(repo, count, selected, everything[1:])
    if _ctx is not None and rest == files:
        _ctx["selected"] = selected
        _ctx["has_selected"] = True
        _ctx["split"] = split
    hits = {shard: split[shard] & direct for shard in everything[1:]}
    hits = {shard: hit for shard, hit in hits.items() if hit}
    if not hits:
        return ("sampled", [1], f"{len(direct)} touched tests, all in shard 1",
                with_shard1(repo, count, selected, direct, {}, split=split))
    outside = sorted(f.removeprefix(wa.WEB) for hit in hits.values() for f in hit)
    if should_fold(outside):
        return ("sampled", [1], f"{len(direct)} touched tests, {len(outside)} outside shard 1 folded into shard 1's job",
                fold_into_shard1(repo, count, selected, direct, {min(hits): outside}, split=split))
    chosen, own = split_outside(outside, hits, count)
    if len(chosen) == 1:
        why = f"{len(direct)} touched tests, {len(outside)} outside shard 1 in one job"
    else:
        why = f"{len(direct)} touched tests, {len(outside)} outside shard 1 balanced across {len(chosen)} jobs"
    return ("sampled", [1, *chosen], why, {**own, **with_shard1(repo, count, selected, direct, {}, split=split)})


HOW_FULL = ("To run every shard, add the `full-ci` label and re-run (into feat-cmux-next the post-merge batch runs "
            "every shard, and the label runs them here only with the repository variable `CI_WEBVIEWS_FULL_TO_BATCH` at "
            "`0`). To turn the classes off for every pull request, set the repository variable `CI_WEBVIEWS_PUSH_CLASSES` "
            "to `0`.")


def summary(cls: str, shards: list[int], count: int, why: str, route: str = "") -> str:
    """The step summary's section: the class, the rule that fired, how to get a full run, and the route edges' state
    (webviews_affected.Selector.route_status): off, its browser tests run only in the post-merge batch."""
    head = f"### react-apps-check: {cls or 'pick'}, {len(shards)} of {count} shards ({','.join(map(str, shards))})\n\n"
    return (head + f"Rule: {why}.\n" + ("" if cls == "full" else f"\n{HOW_FULL}\n")
            + (f"\n{route_line(route)}\n" if route else ""))


def route_line(route: str) -> str:
    if route.startswith("on:"):
        return f"Route edges {route}."
    return (f"**Route edges {route}.** Until that is fixed in cmux-infra's webviews_affected.py, those browser tests "
            "run only in the post-merge batch, never on a pull request.")


def route_status(ctx: dict) -> str:
    """The pick's Selector's route status, or "" when the pick built none (an every-shard rule fired first)."""
    selector = ctx.get("selector")
    try:
        return selector.route_status() if selector is not None else ""
    except Exception as err:  # noqa: BLE001 - the summary line never fails the pick
        return f"unknown ({type(err).__name__}: {err})"


def files_of(repo: Path, base: str, head: str, count: int, shards: list[int],
             direct: dict[str, list[str]] | None = None,
             *, selector: "wa.Selector | None" = None,
             changed_files: list[str] | None = None,
             cached_selected: tuple[bool, set[str] | None] | None = None,
             cached_split: dict[int, set[str]] | None = None) -> list[str]:
    """The test files SHARDS run for BASE..HEAD (webviews-relative), as each splits them, and every touched test list
    DIRECT (--direct-out's map) hands a shard: shard 1 runs touched tests from the other shards' shares."""
    if cached_selected is not None and cached_selected[0]:
        selected = cached_selected[1]
    else:
        sel = selector if selector is not None else wa.Selector(repo)
        files = changed_files if changed_files is not None else wa.changed(repo, base, head)
        selected, _ = sel.select(files)
    if cached_split is not None and all(s in cached_split for s in shards):
        split = cached_split
    else:
        split = all_shard_files(repo, count, selected, shards)
    out: set[str] = set()
    for shard in shards:
        out |= split[shard]
    names = {f.removeprefix(wa.WEB) for f in out}
    for listed in (direct or {}).values():
        names |= set(listed)
    return sorted(names)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--count", type=int, required=True)
    ap.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--all", action="store_true", help="every shard (a push, full-ci): print the whole matrix")
    ap.add_argument("--files-of", help="comma-separated shards: print the test files they run, one a line")
    ap.add_argument("--direct-out", type=Path,
                    help="write {shard: [touched test files]}: shard 1's, every touched test outside a sampled shard (JSON)")
    ap.add_argument("--direct-in", type=Path,
                    help="with --files-of: also print the touched tests of this --direct-out map (a missing file adds none)")
    ap.add_argument("--files-out", type=Path,
                    help="when picking fewer than --count shards: also write the picked shards' test files (one a line) in this pass")
    ap.add_argument("--summary", type=Path, help="append the pick to this Markdown file (the job's step summary)")
    ap.add_argument("--class-out", type=Path, help="write the push class (fast, sampled, full) to this file")
    ap.add_argument("--full-why", help="with --all: the rule that ran every shard, for --summary (a push, full-ci)")
    args = ap.parse_args(argv)
    if args.files_of:
        if not args.base:
            ap.error("--base is required with --files-of")
        shards = [int(x) for x in args.files_of.split(",") if x.strip()]
        if not shards or any(not 1 <= x <= args.count for x in shards):
            ap.error(f"--files-of names shards outside 1..{args.count}")
        direct = json.loads(args.direct_in.read_text()) if args.direct_in and args.direct_in.is_file() else None
        files = files_of(args.repo, args.base, args.head, args.count, shards, direct)
        print(f"webviews pr shards: {len(files)} test files in shards {args.files_of}", file=sys.stderr)
        sys.stdout.write("".join(f + "\n" for f in files))
        return 0
    if args.all:
        everything = list(range(1, args.count + 1))
        if args.class_out:
            args.class_out.write_text("full\n")
        if args.summary and args.full_why:
            with args.summary.open("a") as out:
                out.write(summary("full", everything, args.count, args.full_why))
        print(matrix(everything, args.count))
        return 0
    if not args.base:
        ap.error("--base is required without --all")
    own: dict[int, list[str]] = {}
    cls = ""
    ctx: dict = {}
    try:
        if classes_on():
            cls, shards, why, own = classify(args.repo, args.base, args.head, args.count, _ctx=ctx)
        else:
            shards, why, own = pick(args.repo, args.base, args.head, args.count, _ctx=ctx)
    except Exception as err:  # noqa: BLE001 - any failure runs every shard
        cls, shards, why, own = ("full" if classes_on() else ""), list(range(1, args.count + 1)), \
            f"the pick failed ({type(err).__name__}: {err})", {}
    if args.class_out:
        args.class_out.write_text(cls + "\n")
    direct_map = {str(k): v for k, v in own.items()}
    if args.direct_out:
        # No entry for a shard (an empty map on every-shard picks) runs that shard's whole affected split; shard 1's
        # entry, even an empty list, runs just those tests.
        args.direct_out.write_text(json.dumps(direct_map, separators=(",", ":")) + "\n")
    if args.files_out:
        args.files_out.unlink(missing_ok=True)
        if len(shards) < args.count:
            try:
                cached_sel = (True, ctx["selected"]) if ctx.get("has_selected") else None
                picked_files = files_of(
                    args.repo, args.base, args.head, args.count, shards, direct_map,
                    selector=ctx.get("selector"),
                    changed_files=ctx.get("files"),
                    cached_selected=cached_sel,
                    cached_split=ctx.get("split"),
                )
                tmp = args.files_out.with_name(args.files_out.name + ".tmp")
                tmp.write_text("".join(f + "\n" for f in picked_files))
                os.replace(tmp, args.files_out)
                print(f"webviews pr shards: {len(picked_files)} test files in shards {chr(44).join(map(str, shards))}",
                      file=sys.stderr)
            except Exception as err:  # noqa: BLE001 - best-effort handoff, matches ci-web.yml fallback
                print(f"webviews pr shards: --files-out skipped ({type(err).__name__}: {err})", file=sys.stderr)
    print(f"webviews pr shards: {len(shards)} of {args.count} ({','.join(map(str, shards))}): {why}", file=sys.stderr)
    route = route_status(ctx)
    if route:
        print(f"webviews pr shards: route edges {route}", file=sys.stderr)
    if args.summary and cls:
        with args.summary.open("a") as out:
            out.write(summary(cls, shards, args.count, why, route))
    elif args.summary:
        with args.summary.open("a") as out:
            out.write(f"### react-apps-check shards: {len(shards)} of {args.count} ({','.join(map(str, shards))})\n\n{why}.\n")
            if route:
                out.write(f"\n{route_line(route)}\n")
            if SAMPLE_WHY in why:
                out.write("\nThis run samples shards instead of running all of them. To run every shard, add the "
                          "`full-ci` label and re-run; to turn sampling off for every pull request, set the repository "
                          "variable `CI_WEBVIEWS_CI_EDIT_SAMPLE` to `0`.\n")
    print(matrix(shards, args.count))
    return 0


if __name__ == "__main__":
    sys.exit(main())
