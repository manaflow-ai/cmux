#!/usr/bin/env python3
"""No cache is saved under a key that names one run or one commit.

The repository's cache store holds 10 GB and evicts the least recently used entry first. A
save keyed by `github.run_id`, `run_number`, `run_attempt` or `github.sha` writes a new entry on
every run (or every commit), and nothing ever reads most of them again. On 2026-11-18 setup-zig's
own cache (`setup-zig-cache-<job>-<tarball>--<run_id>-<attempt>`, up to 2 GiB each, saved on
every branch) filled the store to 10.59 GB, and the cargo caches it evicted made the acpmux test
job build from nothing ("No cache found").

Key a cache by what is in it (a lockfile hash, a tool version, a week), save it once per key
from feat-cmux-next pushes, and restore it everywhere else (.github/actions/zig-global-cache,
.github/actions/ghostty-zig-packages). This test rejects:

- a cache save (actions/cache, actions/cache/save, WarpBuilds/cache/save or
  ./.github/actions/cache-save) whose key names the run or the commit, and
- a mlugg/setup-zig step that keeps its own per-run cache (it needs `use-cache: false`), and
- a Swatinem/rust-cache step that can save under its environment hash. That hash covers every
  toolchain `rustup toolchain list` shows, and pool runners keep different leftovers, so the key
  changes with the runner: on 2026-12-05 cloud-journey-prod saved a new 667 MB entry every run
  and no run restored one. It needs `add-rust-environment-hash-key: false` and a `shared-key` or
  `key` built from its inputs (`hashFiles(...)` of the toolchain file and lockfile), and
- a new cache save (those, or rust-cache) that a lane branch or pull request can run: its
  entry is read only by that ref again. tests/ci_per_ref_cache_saves_baseline.txt holds the
  ones from before this rule.

ALLOWED lists the saves that stay, as `file: step name`, each with why. Shrink it; do not grow
it without a reason the review accepts.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
ACTIONS = ROOT / ".github" / "actions"

RUN_SCOPED = re.compile(r"github\.(run_id|run_number|run_attempt|sha)\b")
SAVES = (
    "actions/cache@",
    "actions/cache/save@",
    "WarpBuilds/cache@",
    "WarpBuilds/cache/save@",
    "./.github/actions/cache-save",
)
SETUP_ZIG = "mlugg/setup-zig@"
RUST_CACHE = "Swatinem/rust-cache@"

# Workflows whose schedule runs main's copy: a change here reaches production only through a
# twin PR against main, so they keep setup-zig's cache until that lands.
SETUP_ZIG_ON_MAIN: dict[str, str] = {}

ALLOWED: dict[str, str] = {
    "ci-web.yml: Save the duration manifest":
        "a few kB of test durations; the next run restores the newest by prefix",
    "indexnow.yml: Save submitted URLs":
        "a few kB of submitted URLs, one scheduled job; the next run restores the newest by prefix",
    "base-coalesce.yml: Record this tip as tested":
        "a 41-byte marker per tip a coalesced run started on (one a window); the next push finds the newest by prefix",
    "cmux-next-web.yml: Record this push as the last covered one":
        "an empty marker per feat-cmux-next push that the next push reads to coalesce",
    "cmux-next.yml: Save the DEV compile cache (Blacksmith)":
        "per-commit compile cache for the DEV build, restored by prefix; a candidate for a stable key",
    "ios-appstore-upload.yml: Save iOS compilation cache":
        "a release upload, by hand: per-commit Xcode compilation cache; a candidate for a stable key",
    "ios-testflight.yml: Save iOS compilation cache":
        "per TestFlight upload: per-commit Xcode compilation cache; a candidate for a stable key",
    "cmux-tui-spec.yml: Save the base's last test log":
        "a few hundred kB gzipped log per feat-cmux-next push of the acpmux tests; pull requests restore the newest by prefix "
        "so their reds need no rebuild of the merge parent",
    "cmux-next-guards.yml: Save it for pull requests":
        "a few-byte base-red verdict per guards run; pull requests miss the `-none` key and restore the newest by prefix "
        "(scripts/ci/base_red_skip.py)",
    "cmux-tui-clippy-seed.yml: Save the clippy verdict to R2":
        "a few kB of red packages per seeded feat-cmux-next sha (at most one every 120 min), in R2, not the 10 GB store; "
        "clippy-changed reads the base's own key, else the newest by prefix, to skip base-red crates",
}


def _files() -> list[Path]:
    return sorted(
        [*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml"),
         *ACTIONS.glob("*/action.yml"), *ACTIONS.glob("*/action.yaml")]
    )


def _steps(doc: object):
    if not isinstance(doc, dict):
        return
    for job in (doc.get("jobs") or {}).values():
        if isinstance(job, dict):
            yield from (s for s in job.get("steps") or [] if isinstance(s, dict))
    runs = doc.get("runs")
    if isinstance(runs, dict):
        yield from (s for s in runs.get("steps") or [] if isinstance(s, dict))


def _label(path: Path) -> str:
    return path.name if path.parent == WORKFLOWS else f"{path.parent.name}/{path.name}"


def _rust_cache_key_violations(where: str, inputs: dict) -> list[str]:
    """A rust-cache step that can save must key on its inputs, not on the runner's toolchains."""
    if str(inputs.get("save-if", "true")).strip().lower() == "false":
        return []
    if str(inputs.get("add-rust-environment-hash-key", "true")).strip().lower() != "false":
        return [
            f"{where}: rust-cache keys on the runner's toolchains; set `add-rust-environment-hash-key: false` "
            "and a `shared-key` with hashFiles of the toolchain file and lockfile"
        ]
    named = f"{inputs.get('shared-key', '')} {inputs.get('key', '')}"
    if "${{" not in named:
        return [f"{where}: rust-cache without its environment hash needs a `shared-key` or `key` from its inputs"]
    return []


def findings() -> tuple[list[str], set[str]]:
    """Returns (violations, allowed entries that matched a step)."""
    violations: list[str] = []
    used: set[str] = set()
    for path in _files():
        doc = _safe_load_yaml(path.read_text())
        for step in _steps(doc):
            uses = str(step.get("uses", ""))
            inputs = step.get("with") or {}
            where = f"{_label(path)}: {step.get('name') or uses}"
            if uses.startswith(SETUP_ZIG):
                if path.name in SETUP_ZIG_ON_MAIN:
                    used.add(path.name)
                    continue
                if str(inputs.get("use-cache", "")).strip().lower() != "false":
                    violations.append(
                        f"{where}: setup-zig keeps its own per-run cache; set `use-cache: false` "
                        "and add ./.github/actions/zig-global-cache after it"
                    )
                continue
            if uses.startswith(RUST_CACHE):
                violations.extend(_rust_cache_key_violations(where, inputs))
                continue
            if not uses.startswith(SAVES):
                continue
            key = str(inputs.get("key", ""))
            if not RUN_SCOPED.search(key):
                continue
            if where in ALLOWED:
                used.add(where)
                continue
            violations.append(f"{where}: cache key names the run or commit: {key}")
    return violations, used


class NoRunScopedCacheKeys(unittest.TestCase):
    def test_no_run_scoped_cache_saves(self) -> None:
        violations, _ = findings()
        self.assertEqual(violations, [], "\n" + "\n".join(violations))

    def test_allowlist_has_no_stale_entries(self) -> None:
        _, used = findings()
        stale = sorted((set(ALLOWED) | set(SETUP_ZIG_ON_MAIN)) - used)
        self.assertEqual(stale, [], f"ALLOWED entries that match no run-scoped save: {stale}")

    def test_detector_catches_both_shapes(self) -> None:
        self.assertTrue(RUN_SCOPED.search("x-${{ github.run_id }}-${{ github.run_attempt }}"))
        self.assertTrue(RUN_SCOPED.search("x-${{ github.sha }}"))
        self.assertFalse(RUN_SCOPED.search("x-${{ github.event.pull_request.base.sha_short }}"))
        self.assertFalse(RUN_SCOPED.search("x-${{ hashFiles('Cargo.lock') }}"))

    def test_rust_cache_detector(self) -> None:
        self.assertTrue(_rust_cache_key_violations("w", {"workspaces": "cmux-tui"}))
        self.assertTrue(_rust_cache_key_violations("w", {"add-rust-environment-hash-key": False}))
        self.assertFalse(_rust_cache_key_violations("w", {"save-if": False}))
        self.assertFalse(_rust_cache_key_violations(
            "w", {"add-rust-environment-hash-key": False, "shared-key": "x-${{ hashFiles('Cargo.lock') }}"}))



# --- Per-ref saves -------------------------------------------------------------------------
# A cache entry belongs to the ref that saved it. A lane branch can read only its own entries and
# the default branch's, and a pull request only its own and its base's. So a save from a lane
# branch or a pull request is read again only by later runs of that same ref, and the same key
# saved from 18 lane branches is 18 copies (ghostty-zig-packages, 2026-11-18: 13 x 110 MB on
# macOS alone). A save must be limited to a base-branch push (its step, its job, or the
# workflow's triggers), or be a rust-cache with a `save-if` that is. PER_REF_BASELINE lists the
# saves that predate this rule. Shrink it; a new save never joins it.

# nightly-next is a base ref here too: BASE_BRANCHES below says why (one long-lived ref, read by its own next push).
BASE_REF = re.compile(
    r"refs/heads/(feat-cmux-next|main|nightly-next)\b|ref_name\s*==\s*'(feat-cmux-next|main|nightly-next)'|default_branch"
)
PR_REF = re.compile(r"github\.(base_ref|head_ref)\s*==")
PER_REF_SAVERS = SAVES + ("Swatinem/rust-cache@",)
PER_REF_BASELINE_FILE = ROOT / "tests" / "ci_per_ref_cache_saves_baseline.txt"
PR_RED_CHECKS_SOURCE_KEY = "pr-red-checks-src-${{ github.event.pull_request.base.sha }}"
UNRESTRICTED_EVENTS = {
    "pull_request", "pull_request_target", "workflow_call", "workflow_dispatch", "merge_group",
    "workflow_run", "repository_dispatch",
}


def _triggers(doc: dict) -> dict:
    on = doc.get(True, doc.get("on"))
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {k: None for k in on}
    return on if isinstance(on, dict) else {}


# The branches a push-only save may run on: one long-lived ref each, so a key saved there is one copy, read by that
# ref's next push. nightly-next is the nightly train's own branch (cmux-next-degenerate-lab.yml's day marker).
BASE_BRANCHES = ("main", "feat-cmux-next", "nightly-next")


def _workflow_base_only(doc: dict) -> bool:
    """True when every trigger runs only on a base branch (a push to main or feat-cmux-next, or a schedule)."""
    triggers = _triggers(doc)
    if UNRESTRICTED_EVENTS & set(triggers):
        return False
    if "push" in triggers:
        push = triggers["push"]
        branches = push.get("branches") if isinstance(push, dict) else None
        if not branches or any(b not in BASE_BRANCHES for b in branches):
            return False
    return True


PUSH_EVENT = re.compile(r"^\s*(\$\{\{\s*)?github\.event_name\s*==\s*'push'\s*&&")


def _push_base_only(doc: dict) -> bool:
    """True when the workflow's push trigger, if any, runs only on main or feat-cmux-next."""
    push = _triggers(doc).get("push")
    branches = push.get("branches") if isinstance(push, dict) else None
    return bool(branches) and all(b in BASE_BRANCHES for b in branches)


def per_ref_saves() -> list[str]:
    """Every cache save that a lane branch or pull request can run, as `path: job: step`."""
    found: list[str] = []
    for path in _files():
        doc = _safe_load_yaml(path.read_text())
        if not isinstance(doc, dict):
            continue
        composite = path.parent != WORKFLOWS
        if composite:
            groups = [("", (doc.get("runs") or {}).get("steps") or [], "")]
            base_only = False
        else:
            groups = [
                (job_id, job.get("steps") or [], str(job.get("if", "")))
                for job_id, job in (doc.get("jobs") or {}).items()
                if isinstance(job, dict)
            ]
            base_only = _workflow_base_only(doc)
        for job_id, steps, job_if in groups:
            for step in steps:
                if not isinstance(step, dict):
                    continue
                uses = str(step.get("uses", ""))
                if not uses.startswith(PER_REF_SAVERS):
                    continue
                inputs = step.get("with") or {}
                # The comment workflow has three callers on one pull request. Its base-SHA source cache is reused by
                # those callers in that pull request, so it avoids repeating the 30 MB checkout while never
                # pretending that one PR's cache is a shared branch cache.
                if (path.name == "pr-red-checks-comment.yml" and step.get("name") == "Save the base comment source"
                        and str(inputs.get("key", "")) == PR_RED_CHECKS_SOURCE_KEY):
                    continue
                condition = f"{step.get('if', '')} {job_if}"
                if uses.startswith("Swatinem/rust-cache@"):
                    save_if = str(inputs.get("save-if", ""))
                    if save_if.strip().lower() == "false":
                        continue
                    condition += f" {save_if}"
                # A same-tree receipt (scripts/ci/same_tree_reuse.py) is one JSON file of a few hundred bytes,
                # keyed by the tree it vouches for: it cannot crowd the 10 GB store, and the same pull request's
                # re-runs and re-pushes of that tree are what read it. A react shard's receipt
                # (scripts/ci/react_shard_receipt.py, a green shard's result map and summaries, a few kB) is the same,
                # and so are head_tier.py's settled previous-head facts (ci.yml#changes, 9 kB median per head).
                if str(inputs.get("path", "")).startswith(".same-tree/"):
                    continue
                # The iOS verify park marker (cmux-next-ios-verify-auto.yml, #65950/#67026) is an empty file whose key
                # names the parked pull request head; cmux-next-ios-verify-auto.yml#requeue lists the keys and never restores
                # the contents, so a per-pull-request copy holds no bytes in the 10 GB store.
                if str(inputs.get("path", "")) == "${{ runner.temp }}/ios-verify-parked":
                    continue
                # A composite that takes its condition from an input leaves the ref to its callers.
                # `github.base_ref == 'feat-cmux-next'` is true on every pull request into it, so a condition that ORs it
                # with a base push still saves per pull request (ci-web.yml's agent-pane rust-cache, 53 GB in 6 h, 2026-11-24).
                # Only the step's own gate: a job's `if:` routes pull requests in with `base_ref` and is no save gate.
                if PR_REF.search(f"{step.get('if', '')} {inputs.get('save-if', '')}"):
                    found.append(f"{_label(path)}: {job_id}: {step.get('name') or uses.split('@')[0]}")
                    continue
                # The R2 bucket (.github/actions/cache-save backend: r2) has no per-ref scoping: every ref reads it.
                if uses.startswith("./.github/actions/cache-save") and str(inputs.get("backend", "")) == "r2":
                    continue
                # `github.event_name == 'push'` in a workflow whose push runs only on a base branch is a base push.
                push_base_only = not composite and _push_base_only(doc) and PUSH_EVENT.search(str(step.get("if", "")))
                if base_only or push_base_only or BASE_REF.search(condition) or (composite and "inputs." in condition):
                    continue
                name = step.get("name") or uses.split("@")[0]
                found.append(f"{_label(path)}: {job_id}: {name}")
    return found


def per_ref_baseline() -> list[str]:
    return [
        line.strip() for line in PER_REF_BASELINE_FILE.read_text().splitlines()
        if line.strip() and not line.startswith("#")
    ]


class NoPerRefCacheSaves(unittest.TestCase):
    def test_no_new_per_ref_save(self) -> None:
        new = sorted(set(per_ref_saves()) - set(per_ref_baseline()))
        self.assertEqual(new, [], (
            "\nthese cache saves run on lane branches or pull requests, where nothing but that ref reads "
            "them again; limit the save to a feat-cmux-next push (`if: github.event_name == 'push' && "
            "github.ref == 'refs/heads/feat-cmux-next'`, or rust-cache `save-if:`) and restore everywhere:\n"
            + "\n".join(new)
        ))

    def test_baseline_has_no_stale_entries(self) -> None:
        stale = sorted(set(per_ref_baseline()) - set(per_ref_saves()))
        self.assertEqual(stale, [], f"remove from {PER_REF_BASELINE_FILE.name}: {stale}")

    def test_detector_sees_both_shapes(self) -> None:
        self.assertTrue(BASE_REF.search("github.ref == 'refs/heads/feat-cmux-next'"))
        self.assertTrue(BASE_REF.search("github.ref == 'refs/heads/nightly-next'"))
        self.assertFalse(BASE_REF.search("github.ref == 'refs/heads/lane/x'"))
        self.assertFalse(BASE_REF.search("github.event_name == 'push'"))
        self.assertTrue(_workflow_base_only({"on": {"push": {"branches": ["feat-cmux-next"]}, "schedule": []}}))
        self.assertFalse(_workflow_base_only({"on": {"push": {"branches": ["**"]}}}))
        self.assertFalse(_workflow_base_only({"on": ["pull_request"]}))
        self.assertTrue(PUSH_EVENT.search("github.event_name == 'push' && steps.seen.outputs.cache-hit != 'true'"))
        self.assertFalse(PUSH_EVENT.search("github.event_name == 'push' || always()"))


# --- rust-cache keys that move with the lockfile --------------------------------------------
# With `add-rust-environment-hash-key: false` (note-210) and a key that never changes, the first
# entry saved is restored forever: rust-cache skips the save when the restore was an exact match,
# so third-party crates added or bumped since rebuild on every run (run 45512288219: 70 crates
# built in the debug and release `cargo test`). The key carries a `hashFiles` of the lockfile,
# so a lockfile change makes a new entry that a base push saves.
# A UTC day bucket (`steps.rust-day.outputs.day`, from `date -u +%Y%m%d`) moves the key too, at most once a day:
# cmux-tui/Cargo.lock changed 24 times in the 24 h to 2026-11-28 02:30Z, and each change saved another 1.75 GB
# headless-debug entry into the 10 GB GitHub cache, evicting pull requests' web-bundle entries within ~25 min.
# The two iOS ones get theirs in #55162. Drop the entries once they land.
LOCK_KEY_PENDING = {"first-user-journey-ios.yml", "ios-reliability-matrix.yml"}


def rust_cache_keys_without_lockfile() -> list[str]:
    bad: list[str] = []
    for path in _files():
        if path.name in LOCK_KEY_PENDING:
            continue
        doc = _safe_load_yaml(path.read_text())
        for step in _steps(doc):
            if not str(step.get("uses", "")).startswith("Swatinem/rust-cache@"):
                continue
            inputs = step.get("with") or {}
            if str(inputs.get("add-rust-environment-hash-key", "")).lower() != "false":
                continue
            keys = f"{inputs.get('key', '')} {inputs.get('shared-key', '')}"
            moves = "Cargo.lock" in keys or "steps.rust-day.outputs.day" in keys
            if "hashFiles(" not in keys or not moves:
                bad.append(f"{_label(path)}: {step.get('name') or step.get('uses')}")
    return bad


class RustCacheKeyFollowsLockfile(unittest.TestCase):
    def test_tui_test_caches_share_keys_across_runners(self) -> None:
        for filename in ("cmux-tui-spec.yml", "acpmux-sim-sweep.yml"):
            with self.subTest(workflow=filename):
                workflow = yaml.safe_load((WORKFLOWS / filename).read_text())
                steps = [
                    step for step in _steps(workflow)
                    if str(step.get("uses", "")).startswith("Swatinem/rust-cache@")
                ]
                self.assertTrue(steps, f"{filename} has no Rust cache steps")
                for step in steps:
                    inputs = step.get("with") or {}
                    self.assertEqual(
                        str(inputs.get("add-rust-environment-hash-key", "")).lower(),
                        "false",
                        f"{filename}: {inputs.get('shared-key', step.get('name'))} "
                        "must ignore the runner's Rust toolchain inventory",
                    )

    def test_every_rust_cache_key_hashes_a_lockfile(self) -> None:
        bad = rust_cache_keys_without_lockfile()
        self.assertEqual(bad, [], (
            "\nrust-cache with add-rust-environment-hash-key: false needs a key (or shared-key) that includes "
            "hashFiles('<toolchain file>', '<workspace>/Cargo.lock', '.cargo/config.toml'), or a stale entry is "
            "restored forever:\n" + "\n".join(bad)
        ))


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1] + sys.argv[1:], verbosity=1)
