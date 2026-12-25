#!/usr/bin/env python3
"""Compiler-accurate panic ratchet for the cmux-tui Rust workspace.

Plan: plans/cmux-next/rust-panic-free.md. The production code of every
cmux-tui crate (the `--lib` and `--bins` targets; never `#[cfg(test)]`
code, `tests/`, `benches/`, `examples/` or build scripts) is checked with
the clippy lints in LINTS. A crate may never gain a hit of a lint; fixing
hits is free (lower the baseline with --update-baseline in the same commit).
A crate that is not in the baseline must have zero hits: new crates start
panic-free. A crate whose DENY_LINTS counts are all zero is "deny": any new
hit fails, the same as `#![deny(...)]`. TRACKED_LINTS (arithmetic, casts)
use the same baseline but only warn when they grow.

Why not `[workspace.lints.clippy] unwrap_used = "deny"`: Cargo applies the
workspace table to every target of every member with no per-crate or
per-target override, so a workspace deny would fail 56 crates at once, and
also fail test helpers in `tests/` and build scripts unless hundreds of
test roots carried an allow. Checking only the production targets keeps
tests free by construction and needs no Cargo.toml change.

A reviewed exception is `#[allow(clippy::<lint>, reason = "...")]` on the
smallest item (clippy honours it, so the hit is not counted). Every such
allow in production sources must carry `reason =`; one without fails.

Usage:
  # 1. lint (on rbx, a Testbox or CI; never the laptop):
  cargo clippy --workspace --lib --bins --locked --message-format=json -- $(rust_panic_ratchet.py --flags) > clippy.jsonl
  # 2. compare (laptop OK, read-only):
  rust_panic_ratchet.py --clippy-json clippy.jsonl [--update-baseline] [--report md|json]
                        [--base-clippy-json base.jsonl]
Exit 1 when a crate gained a DENY_LINTS hit (a new crate: any), or an allow lacks a reason.
TRACKED_LINTS increases print a warning annotation and pass.

--base-clippy-json is the same lint run on the base a change merges into
(cmux-next fast gates rerun the ratchet on a pull request merged with a tip
whose baseline went down since its own check: cmux_next_fast_gates.py). A
count over the baseline then fails only when it is also over the base run's
count: a base already over its row is the base's red, and the change is red
only for hits it adds. A base run that did not finish excuses nothing.

--untouched-is-base --diff-base SHA (cmux-tui-clippy-changed.py --compare-base, before it lints the base):
a deny count over the baseline with no hit on a line `git diff -U0 SHA HEAD` adds or edits is the
base's red, the same rule a base run that did not finish already uses. The base's standing drift (crates
that merged over their row, or with no row, including old hits in files the change edits) then costs no
second lint of the base; only a count with a hit on a changed line still needs the base run to judge.

--record-base writes each checked crate's row as this run's counts, every lint, up or down: the run must
be the same command on the tip of feat-cmux-next (cmux-tui.yml's whole-workspace step), so the baseline
says what the base has. Rows for crates the run did not check stay. A PR judged against a baseline the
base is over lints the base a second time; recording the base is what keeps that from happening.

--name-merges SINCE (or PANIC_RATCHET_NAME_MERGES; ci/steps.toml's next-rust-panic-ratchet-base on the
feat-cmux-next tip): when a crate is over its row, `git blame --first-parent SINCE..HEAD` names the merge that
added each hit line, so a base red says whose landing it was. The PR side never sets it, so what a pull request's
check refuses does not change. Why: the PR check charges a change only the hits on its own lines (#60657), so a
count that merged over its row on the base was every later PR's base red and nobody's: acpmux indexing_slicing
reached 881 against 869 with no run naming the 5 merges that added hits after the row was written.

--cargo-log is the same run's cargo stderr. When a run did not finish because
cargo refused to update a stale Cargo.lock under --locked, the ratchet names the
lockfile and `scripts/cmux-next/cargo-locks.py fix` instead of a partial build:
no lint ran, and a rerun cannot help (#42133).
"""
import argparse
import collections
import functools
import json
import os
import posixpath
import re
import sys
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
BASELINE = os.path.join(HERE, "rust-panic-baseline.json")
# Cargo's own words for a Cargo.lock that no longer matches its manifests under --locked: each spelling
# scripts/cmux-next/cargo-locks.py knows (cargo changed the sentence, and a missing lock is "create").
STALE_LOCK = re.compile(r"(?:cannot (?:update|create) the lock file|the lock file) (?P<path>.+?) "
                        r"(?:because|needs to be updated but) --locked was passed")


def stale_lock(cargo_log, root):
    """The lockfile (relative to ROOT when inside it) cargo's stderr in CARGO_LOG refuses to update under
    --locked, or None (no log, or no such refusal)."""
    if not cargo_log:
        return None
    try:
        with open(cargo_log, encoding="utf-8", errors="replace") as handle:
            found = next(filter(None, map(STALE_LOCK.search, handle)), None)
    except OSError:
        return None
    if found is None:
        return None
    path = os.path.realpath(found["path"])
    root = os.path.realpath(root)
    return os.path.relpath(path, root) if path.startswith(root + os.sep) else found["path"]


@functools.lru_cache(maxsize=None)
def refresh_base(root, ref: str) -> str:
    """Fetch REF (origin/feat-cmux-next) before this branch's own change is measured from where HEAD meets it: a clone's
    copy older than a base the branch merged counts that base's files as the branch's own. One shared fetch
    (scripts/cmux-next/push_range.py refresh_base, the pre-push gate's, once per process); a failed fetch is said on
    stderr, once: _changed_first asks for every failing crate/lint group."""
    import importlib.util
    push_range = os.path.join(HERE, "push_range.py")
    spec = importlib.util.spec_from_file_location("cmux_next_push_range_fresh", push_range)
    module = sys.modules.get(spec.name)
    if module is None:
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
    note = module.refresh_base(Path(root), ref)
    if note:
        print(f"rust-panic-ratchet: {note.lstrip('; ')}", file=sys.stderr)
    return note


# Lints whose zero makes a crate "deny" (a panic in production code).
DENY_LINTS = [
    "unwrap_used",
    "expect_used",
    "panic",
    "unreachable",
    "todo",
    "unimplemented",
    "indexing_slicing",
    "string_slice",
    "panic_in_result_fn",
]
# Tracked by the same ratchet (never grow), but not required for "deny":
# integer overflow panics only in debug builds (release wraps), and a
# truncating cast never panics; both matter on parsers, which the fuzz
# targets cover (plans/cmux-next/rust-panic-free.md, "Arithmetic and casts").
TRACKED_LINTS = [
    "arithmetic_side_effects",
    "cast_possible_truncation",
]
LINTS = DENY_LINTS + TRACKED_LINTS
# Frozen test fixtures (a binary as it once shipped, never edited): the
# ratchet neither counts their hits nor scans their allows, so no lint or
# toolchain change can ask for an edit.
FROZEN_FIXTURES = {"cmux-holder-v3"}

ALLOW_ATTR = re.compile(r"#!?\[(?:cfg_attr\([^\]]*?,\s*)?(allow|expect)\(([^\]]*)\)\]", re.S)
REASON = re.compile(r"\breason\s*=")
LINT_NAME = re.compile(r"clippy::(\w+)")


def lint_flags():
    return " ".join(f"-W clippy::{lint}" for lint in LINTS)


def crate_of(path):
    """crates/<name>/... -> <name>; bindings/<x>/... -> bindings-<x>; else None."""
    parts = path.replace("\\", "/").split("/")
    # clippy prints paths relative to the workspace root (cmux-tui/).
    if "cmux-tui" in parts:
        parts = parts[parts.index("cmux-tui") + 1:]
    if len(parts) >= 3 and parts[0] == "crates":
        return parts[1]
    if len(parts) >= 3 and parts[0] == "bindings":
        return "bindings-" + parts[1]
    return None


def package_name(package_id):
    # "path+file:///w/src/cmux-tui/crates/acpmux#0.1.0" or "acpmux 0.1.0 (path+file://...)"
    match = re.search(r"/crates/([^/#)\s]+)", package_id)
    if match:
        return match.group(1)
    match = re.search(r"/bindings/([^/#)\s]+)", package_id)
    if match:
        return "bindings-" + match.group(1)
    return None


def read_clippy(path):
    """Return (checked crate set, {crate: {lint: count}}, {crate: {file: count}})."""
    checked = set()
    finished = None
    seen = set()
    hits = collections.defaultdict(list)
    counts = collections.defaultdict(collections.Counter)
    files = collections.defaultdict(collections.Counter)
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                item = json.loads(line)
            except json.JSONDecodeError:
                continue
            reason = item.get("reason")
            if reason == "build-finished":
                finished = bool(item.get("success"))
                continue
            if reason == "compiler-artifact":
                name = package_name(item.get("package_id", ""))
                if name and name not in FROZEN_FIXTURES and any(k in ("lib", "rlib", "bin", "cdylib", "staticlib", "proc-macro", "dylib")
                                for k in item.get("target", {}).get("kind", [])):
                    checked.add(name)
                continue
            if reason != "compiler-message":
                continue
            if "custom-build" in (item.get("target") or {}).get("kind", []):
                continue  # build scripts run at build time, never in a daemon
            if "example" in (item.get("target") or {}).get("kind", []):
                continue  # examples ship nowhere; the run selects them only to unify features as --all-targets does
            message = item.get("message") or {}
            code = (message.get("code") or {}).get("code") or ""
            if not code.startswith("clippy::"):
                continue
            lint = code[len("clippy::"):]
            if lint not in LINTS:
                continue
            span = next((s for s in message.get("spans", []) if s.get("is_primary")), None)
            if span is None:
                continue
            file_name = span.get("file_name", "")
            crate = crate_of(file_name) or package_name(item.get("package_id", ""))
            if crate is None:
                continue  # vendor/ or registry code: third-party
            if crate in FROZEN_FIXTURES:
                continue
            key = (file_name, span.get("line_start"), span.get("column_start"), lint)
            if key in seen:
                continue  # the same source line seen through a lib and a bin target
            seen.add(key)
            counts[crate][lint] += 1
            hits[(crate, lint)].append(f"{file_name}:{span.get('line_start')}:{span.get('column_start')}")
            files[crate][file_name.split("cmux-tui/", 1)[-1]] += 1
    return checked, counts, files, finished, hits


def allow_without_reason(root):
    """Production-source allow/expect attributes on our lints that carry no reason."""
    bad = []
    for top in ("crates", "bindings"):
        bad.extend(_allow_scan(root, os.path.join(root, "cmux-tui", top)))
    return bad


def _allow_scan(root, crates_dir):
    bad = []
    if not os.path.isdir(crates_dir):
        return bad
    skip_dirs = frozenset({"target", "tests", "benches", "examples", "fuzz"})
    rel_top = os.path.relpath(crates_dir, root)
    init_prefix = "" if rel_top == "." else rel_top + os.sep
    stack = [(crates_dir, init_prefix, 0)]
    while stack:
        dirpath, rel_prefix, depth = stack.pop()
        try:
            with os.scandir(dirpath) as it:
                entries = list(it)
        except OSError:
            continue
        subdirs = []
        for entry in entries:
            name = entry.name
            try:
                if entry.is_dir(follow_symlinks=False):
                    if depth == 0 and name in FROZEN_FIXTURES:
                        continue
                    if name in skip_dirs:
                        continue
                    subdirs.append((entry.path, f"{rel_prefix}{name}{os.sep}", depth + 1))
                    continue
            except OSError:
                continue
            if not name.endswith(".rs") or name in ("build.rs", "tests.rs") or name.endswith("_tests.rs"):
                continue
            try:
                with open(entry.path, "rb") as fh:
                    raw = fh.read()
            except OSError:
                continue
            if b"allow" not in raw and b"expect" not in raw:
                continue
            text = raw.decode("utf-8", errors="replace")
            for match in ALLOW_ATTR.finditer(text):
                kind, body = match.group(1), match.group(2)
                lints = [l for l in LINT_NAME.findall(body) if l in LINTS]
                if lints and kind == "expect":
                    line = text.count("\n", 0, match.start()) + 1
                    bad.append(f"{rel_prefix}{name}:{line}: use allow, not expect, for {', '.join(lints)} "
                               "(the plain clippy run does not enable these lints, so expect is unfulfilled)")
                elif lints and not REASON.search(body):
                    line = text.count("\n", 0, match.start()) + 1
                    bad.append(f"{rel_prefix}{name}:{line}: allow({', '.join(lints)}) needs reason = \"...\"")
        stack.extend(reversed(subdirs))
    return bad


def _changed_first(root, locations, base_locations=None):
    """Hit locations in the files whose hit count the base run does not reach first (where a new
    hit is), then files changed against origin/feat-cmux-next. A CI merge checkout often has no
    origin/feat-cmux-next, so without a base run the list fell back to path order and named only
    old hits (#37778's one new cmux-tui-core indexing_slicing hit hid behind 20 of them)."""
    def per_file(locs):
        return collections.Counter(loc.split(":", 1)[0] for loc in locs)

    grown = set()
    if base_locations is not None:
        on_base = per_file(base_locations)
        grown = {name for name, count in per_file(locations).items() if count > on_base[name]}
    changed = changed_files(root)
    return sorted(locations, key=lambda loc: (loc.split(":", 1)[0] not in grown,
                                              loc.split(":", 1)[0] not in changed, loc))


# --diff-base: the commit the change is diffed against (the PR's base), instead of origin/feat-cmux-next.
DIFF_BASE = None


@functools.cache
def changed_files(root):
    """The files this change touched against origin/feat-cmux-next (or DIFF_BASE), as cmux-tui-relative paths
    (the form a hit location takes); empty when git cannot say."""
    try:
        import subprocess
        if DIFF_BASE:
            done = subprocess.run(["git", "-C", root, "diff", "--name-only", DIFF_BASE, "HEAD"],
                                  capture_output=True, text=True, timeout=30)
            out = done.stdout if done.returncode == 0 else ""
            return frozenset(line.split("cmux-tui/", 1)[-1] for line in out.splitlines())
        # The full name: a local branch `origin/feat-cmux-next` would win over the short one (push_range.UPSTREAM).
        refresh_base(root, "refs/remotes/origin/feat-cmux-next")
        out = subprocess.run(["git", "-C", root, "diff", "--name-only", "refs/remotes/origin/feat-cmux-next...HEAD"],
                             capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        out = ""
    return frozenset(line.split("cmux-tui/", 1)[-1] for line in out.splitlines())


@functools.cache
def changed_lines(root):
    """{cmux-tui-relative file: frozenset of the lines this change added or edited, numbered as in HEAD}, from
    `git diff -U0` against the same base changed_files uses; None when git cannot say."""
    import re
    import subprocess
    against = [DIFF_BASE, "HEAD"] if DIFF_BASE else ["refs/remotes/origin/feat-cmux-next...HEAD"]
    try:
        done = subprocess.run(["git", "-C", root, "diff", "-U0", "--no-color", "--no-ext-diff", *against],
                              capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    if done.returncode != 0:
        return None
    lines = collections.defaultdict(set)
    current = None
    for line in done.stdout.splitlines():
        if line.startswith("+++ "):
            path = line[4:]
            current = None if path == "/dev/null" else path.split("/", 1)[-1].split("cmux-tui/", 1)[-1]
        elif current is not None and line.startswith("@@ "):
            match = re.match(r"@@ -\S+ \+(\d+)(?:,(\d+))? @@", line)
            if match:
                start, count = int(match.group(1)), int(match.group(2) or 1)
                lines[current].update(range(start, start + count))
    return {name: frozenset(numbers) for name, numbers in lines.items()}


def _diff_path(name):
    """A hit's file as git diff names it, cmux-tui-relative. The cmux-tui-lib package (#60340) builds sources it
    reaches through `../cmux-tui/src`, so clippy prints `crates/cmux-tui-lib/../cmux-tui/src/x.rs`; git says
    `crates/cmux-tui/src/x.rs`. Unnormalized, a lib hit never matched a changed file or line and every new lib
    hit read as the base's."""
    return posixpath.normpath(name.replace("\\", "/")).split("cmux-tui/", 1)[-1]


def _on_changed_line(loc, lines):
    name, _, rest = loc.partition(":")
    line = rest.split(":", 1)[0]
    return line.isdigit() and int(line) in lines.get(_diff_path(name), ())


def untouched_by_change(root, locations):
    """True when the change touched files and none of these hits is on a line it added or edited: with no base
    run to compare, a count over the baseline the change added nothing to is the base's, not the change's (a
    base that does not compile charged every PR, its own fix too, with the whole workspace's drift). Judged per
    changed line, not per file: a PR that edits a file pays only for its own lines, not for the hits the file
    already had (#63818 touched acpmux protocol/mod.rs and was charged its existing :840 unwrap). Without
    git's line ranges it falls back to the file rule."""
    changed = changed_files(root)
    if not changed:
        return False
    lines = changed_lines(root)
    if lines is None:
        return not any(_diff_path(loc.split(":", 1)[0]) in changed for loc in locations)
    return not any(_on_changed_line(loc, lines) for loc in locations)


def merges_adding(root, since, locations):
    """({merge sha: (subject, [locations])}, [locations from before SINCE], [locations git cannot place]) for the
    hit LOCATIONS, by `git blame --first-parent SINCE..HEAD` on each hit's line. A line blamed on a shallow root
    the checkout did not fetch past is unplaced, not charged to that commit."""
    import subprocess
    shallow = set()
    try:
        path = subprocess.run(["git", "-C", root, "rev-parse", "--git-path", "shallow"], capture_output=True,
                              text=True, timeout=30).stdout.strip()
        if path:
            path = path if os.path.isabs(path) else os.path.join(root, path)
            if os.path.exists(path):
                with open(path, encoding="utf-8") as handle:
                    shallow = {line.strip() for line in handle if line.strip()}
    except (OSError, subprocess.SubprocessError):
        pass
    merges, before, unplaced = {}, [], []
    for loc in locations:
        name, _, rest = loc.partition(":")
        line = rest.split(":", 1)[0]
        # The span's file is relative to the cmux-tui workspace (or a runner's absolute path): normalise it, so a
        # crate whose sources sit in a sibling folder (cmux-tui-lib's `crates/cmux-tui-lib/../cmux-tui/src/...`)
        # is blamed on the file it names. Splitting at the first "cmux-tui/" left every cmux-tui-lib hit unplaced,
        # so that crate's base red named no merge.
        rel = os.path.normpath("cmux-tui/" + (name.split("/cmux-tui/", 1)[-1] if os.path.isabs(name) else name))
        if not line.isdigit():
            unplaced.append(loc)
            continue
        try:
            done = subprocess.run(["git", "-C", root, "blame", "--porcelain", "--first-parent", "-L", f"{line},{line}",
                                   f"{since}..HEAD", "--", rel], capture_output=True, text=True, timeout=120)
        except (OSError, subprocess.SubprocessError):
            unplaced.append(loc)
            continue
        out = done.stdout.splitlines() if done.returncode == 0 else []
        if not out:
            unplaced.append(loc)
            continue
        sha = out[0].split(" ", 1)[0]
        fields = dict(l.split(" ", 1) if " " in l else (l, "") for l in out[1:] if not l.startswith("\t"))
        if "boundary" in fields:
            before.append(loc)
        elif sha in shallow:
            unplaced.append(loc)
        else:
            merges.setdefault(sha, (fields.get("summary", ""), []))[1].append(loc)
    return merges, before, unplaced


def name_merges(root, since, over):
    """Print one ::error per (crate, lint, count, allowed, locations) in OVER naming the merges since SINCE that
    added its hits, and the same lines to the step summary."""
    lines = []
    for crate, lint, got, allowed, locations in over:
        merges, before, unplaced = merges_adding(root, since, locations)
        named = "; ".join(f"{sha[:12]} {subject} ({len(locs)} hit(s): {', '.join(locs[:3])})"
                          for sha, (subject, locs) in sorted(merges.items(), key=lambda kv: -len(kv[1][1])))
        text = (f"{crate}: clippy::{lint} {got} > baseline {allowed} on the base. Hits added since {since[:12]} by: "
                f"{named or 'no merge in the range'}; {len(before)} hit(s) from before {since[:12]}"
                + (f"; {len(unplaced)} git could not place" if unplaced else "")
                + ". The merge named fixes forward (a typed error, or a reviewed allow); never raise the baseline.")
        lines.append(text)
        print(f"::error title=rust panic ratchet (base over its row)::{text}", file=sys.stderr)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and lines:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write("### Rust panic ratchet: the base is over its baseline\n\n")
            handle.writelines(f"- {line}\n" for line in lines)


def load_baseline():
    if not os.path.exists(BASELINE):
        return {}
    with open(BASELINE, encoding="utf-8") as handle:
        return json.load(handle).get("crates", {})


def write_baseline(crates):
    data = {
        "_doc": "Per-crate clippy hit counts of production code (scripts/cmux-next/rust_panic_ratchet.py). "
                "Counts normally only go down; reviewed rollout rebaselines require authoritative Linux provenance. A crate with every deny lint at 0 is at deny.",
        "lints": LINTS,
        "deny_lints": DENY_LINTS,
        "crates": {crate: {lint: crates[crate].get(lint, 0) for lint in LINTS} for crate in sorted(crates)},
    }
    with open(BASELINE, "w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=1, sort_keys=False)
        handle.write("\n")


def is_deny(lints):
    return all(lints.get(lint, 0) == 0 for lint in DENY_LINTS)


def report(checked, counts, files, fmt):
    rows = []
    for crate in sorted(checked | set(counts)):
        c = counts.get(crate, {})
        top = ", ".join(f"{f} {n}" for f, n in files.get(crate, collections.Counter()).most_common(3))
        rows.append((crate, c, is_deny(c), top))
    if fmt == "json":
        print(json.dumps({crate: {"counts": dict(c), "deny": deny, "top": top} for crate, c, deny, top in rows}, indent=1))
        return
    short = {"unwrap_used": "unwrap", "expect_used": "expect", "panic": "panic", "unreachable": "unreach",
             "todo": "todo", "unimplemented": "unimpl", "indexing_slicing": "index", "string_slice": "strslice",
             "panic_in_result_fn": "panic_in_result", "arithmetic_side_effects": "arith",
             "cast_possible_truncation": "cast_trunc"}
    print("| crate | " + " | ".join(short[l] for l in LINTS) + " | deny | top files |")
    print("|" + " --- |" * (len(LINTS) + 3))
    rows.sort(key=lambda r: -sum(r[1].get(l, 0) for l in DENY_LINTS))
    for crate, c, deny, top in rows:
        print(f"| {crate} | " + " | ".join(str(c.get(l, 0)) for l in LINTS) + f" | {'yes' if deny else 'no'} | {top} |")


def over_crates(baseline, checked, counts, lints=None):
    """The checked crates with a count over their baseline row (no row: over at any hit), in LINTS (or `lints`)."""
    lints = lints or LINTS
    return sorted(crate for crate in checked
                  if any(counts.get(crate, {}).get(lint, 0) > (baseline.get(crate) or {}).get(lint, 0) for lint in lints))


def record_base(repo, baseline, checked, counts):
    """--record-base: this run is the base, so its counts become the rows of every crate it checked."""
    deny_before = over_crates(baseline, checked, counts, DENY_LINTS)
    any_before = over_crates(baseline, checked, counts)
    merged = dict(baseline)
    for crate in checked:
        merged[crate] = dict(counts.get(crate, collections.Counter()))
    write_baseline(merged)
    after = {crate: {lint: merged[crate].get(lint, 0) for lint in LINTS} for crate in merged}
    print(f"rust-panic-ratchet: recorded {len(checked)} crates from this run in {os.path.relpath(BASELINE, repo)}; "
          f"over the baseline before: {len(deny_before)} crates in a deny lint ({', '.join(deny_before) or 'none'}), "
          f"{len(any_before)} in any lint; after: {len(over_crates(after, checked, counts))}", file=sys.stderr)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--flags", action="store_true", help="print the clippy lint flags and exit")
    parser.add_argument("--clippy-json", help="cargo clippy --message-format=json output")
    parser.add_argument("--repo", default=REPO)
    parser.add_argument("--update-baseline", action="store_true", help="lower the baseline to the counts seen")
    parser.add_argument("--init-baseline", action="store_true", help="write the baseline from scratch (first run only)")
    parser.add_argument("--report", choices=["md", "json"])
    parser.add_argument("--base-clippy-json", help="the same run on the base: a count it already reaches is the base's red")
    parser.add_argument("--untouched-is-base", action="store_true",
                        help="a deny count over the baseline with no hit in a file the change touched is the base's red")
    parser.add_argument("--diff-base", help="the commit the change's touched files are diffed against")
    parser.add_argument("--record-base", action="store_true",
                        help="this run is the base: write each checked crate's row as its counts")
    parser.add_argument("--name-merges", metavar="SINCE", default=os.environ.get("PANIC_RATCHET_NAME_MERGES") or None,
                        help="the base tip a green run last saw: name the merges since it that added the hits of a red")
    parser.add_argument("--cargo-log",
                        help="the same run's cargo stderr: a stale Cargo.lock there is named as the cause")
    args = parser.parse_args()
    global DIFF_BASE
    DIFF_BASE = args.diff_base
    if args.flags:
        print(lint_flags())
        return 0
    if not args.clippy_json:
        parser.error("--clippy-json is required")
    checked, counts, files, finished, hits = read_clippy(args.clippy_json)
    if not checked or finished is not True:
        if lock := stale_lock(args.cargo_log, args.repo):
            print(f"::error title=rust panic ratchet (stale Cargo.lock)::{lock} does not match its manifests on this"
                  " merge ref (often: the base changed a dependency after the branch was cut), so cargo --locked"
                  " stopped before any lint ran. Merge the base branch into the branch, run"
                  " `scripts/cmux-next/cargo-locks.py fix` from the repository root and commit the Cargo.lock files"
                  " it changed; rerunning the job does not help", file=sys.stderr)
            return 2
        print("rust-panic-ratchet: the clippy run did not finish successfully (no build-finished success line);"
              " counts from a partial build prove nothing", file=sys.stderr)
        return 2
    if args.report:
        report(checked, counts, files, args.report)
    baseline = load_baseline()
    base_counts = None
    base_hits = None
    base_broken = False
    if args.base_clippy_json:
        base_checked, base_counts, _, base_finished, base_hits = read_clippy(args.base_clippy_json)
        if not base_checked or base_finished is not True:
            print("::warning title=rust panic ratchet::the base clippy run did not finish successfully; "
                  "every count over the baseline is charged to this change", file=sys.stderr)
            base_counts = None
            base_hits = None
            base_broken = True
    if args.init_baseline:
        write_baseline({crate: counts.get(crate, collections.Counter()) for crate in checked})
        print(f"rust-panic-ratchet: wrote {os.path.relpath(BASELINE, args.repo)} for {len(checked)} crates")
        return 0
    if args.record_base:
        return record_base(args.repo, baseline, checked, counts)

    failures = []
    over = []
    warnings = []
    base_reds = []
    lowered = {}
    for crate in sorted(checked):
        now = counts.get(crate, collections.Counter())
        base = baseline.get(crate)
        for lint in LINTS:
            got = now.get(lint, 0)
            allowed = 0 if base is None else base.get(lint, 0)
            if got > allowed:
                where = "new crate (must be 0)" if base is None else f"baseline {allowed}"
                on_base = None if base_counts is None else base_counts.get(crate, {}).get(lint, 0)
                if lint in DENY_LINTS and on_base is not None and got <= on_base:
                    base_reds.append(f"{crate}: clippy::{lint} {got} > {where}, and the base has {on_base}: "
                                     "the base's red, not this change's")
                    continue
                if (lint in DENY_LINTS and (base_broken or args.untouched_is_base)
                        and untouched_by_change(args.repo, hits.get((crate, lint), []))):
                    why = "the base clippy run did not finish" if base_broken else "the base was not linted"
                    base_reds.append(f"{crate}: clippy::{lint} {got} > {where}, {why}, "
                                     "and no hit is on a line this change added or edited: the base's red, not this change's")
                    continue
                # Tracked lints warn only: an added `x + 1` must not block a landing.
                (failures if lint in DENY_LINTS else warnings).append(f"{crate}: clippy::{lint} {got} > {where}")
                if lint in DENY_LINTS:
                    over.append((crate, lint, got, allowed, hits.get((crate, lint), [])))
                    for loc in _changed_first(args.repo, hits.get((crate, lint), []),
                                              None if base_hits is None else base_hits.get((crate, lint), []))[:20]:
                        failures.append(f"    {loc}")
        if base is not None and any(now.get(l, 0) < base.get(l, 0) for l in LINTS):
            lowered[crate] = {l: min(now.get(l, 0), base.get(l, 0)) for l in LINTS}

    missing = sorted(set(baseline) - checked)
    if missing and not args.init_baseline:
        print("::warning title=rust panic ratchet::baseline crates not checked by this run (a -p run, a removed "
              "member, or a bin with required-features): " + ", ".join(missing), file=sys.stderr)
    # A reasonless allow in a file this change never touched is the base's, not the change's: the scan walks the
    # whole tree, so one base commit's slip (cmux-layout-reducer-ffi in #55909) turned every PR's check red.
    # With no changed-file list (git cannot say) every hit still fails, as before.
    changed = changed_files(args.repo)
    for line in allow_without_reason(args.repo):
        where = line.split(":", 1)[0].split("cmux-tui/", 1)[-1]
        if changed and where not in changed:
            base_reds.append(f"{line} (a file this change did not touch: the base's red, not this change's)")
        else:
            failures.append(line)

    if args.update_baseline:
        if failures:
            print("rust-panic-ratchet: refusing to update the baseline while it is red", file=sys.stderr)
        else:
            merged = dict(baseline)
            merged.update(lowered)
            for crate in checked:
                now = counts.get(crate, collections.Counter())
                merged.setdefault(crate, {l: (0 if l in DENY_LINTS else now.get(l, 0)) for l in LINTS})
            write_baseline(merged)
            print(f"rust-panic-ratchet: lowered {len(lowered)} crate(s)", file=sys.stderr)

    deny = sorted(c for c in checked if is_deny(counts.get(c, {})))
    print(f"rust-panic-ratchet: {len(checked)} crates checked, {len(deny)} at deny", file=sys.stderr)
    if lowered and not args.update_baseline:
        print("::warning title=rust panic ratchet::counts went down in " + ", ".join(sorted(lowered))
              + "; lower scripts/cmux-next/rust-panic-baseline.json with --update-baseline in this commit,"
              " or a later change can add hits up to the old count", file=sys.stderr)
    for line in warnings:
        print(f"::warning title=rust panic ratchet (tracked lint)::{line}", file=sys.stderr)
    for line in base_reds:
        print(f"::warning title=rust panic ratchet (base red)::{line}", file=sys.stderr)
    if over and args.name_merges:
        name_merges(args.repo, args.name_merges, over)
    if failures:
        print("rust-panic-ratchet: RED", file=sys.stderr)
        for line in failures:
            print("  " + line, file=sys.stderr)
        print("Fix the hit (a typed error handled at a boundary), or put a reviewed\n"
              "#[allow(clippy::<lint>, reason = \"...\")] on the smallest item. Never raise the baseline.",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
