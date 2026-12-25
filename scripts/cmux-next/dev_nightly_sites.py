#!/usr/bin/env python3
"""Build-mode-gated code sites (Swift `#if DEBUG`, Rust `cfg(debug_assertions)`): code one channel never runs.

DEV vs NIGHTLY parity (tests/test_dev_nightly_parity.py) records each such site in one of two ways:
- at the site: a `dev-nightly: <reason>` comment on the gate line names why the channels differ there, the
  way an allowlist row does. A new site is recorded this way, so no shared number moves;
- in the legacy count: debug_sites.LANG.baseline in tests/dev_nightly_parity_allowlist.json, the unmarked sites
  from before the marker. It only goes down: a removed unmarked site lowers it in the same change.
Test sources (a Swift folder named `*Tests`, a Rust `tests/` or `benches/` folder) ship in neither channel and
are not counted.

Why the marker: ci-guards.yml runs on feat-cmux-next pushes, not on its pull requests, so a hand-kept total broke
the base whenever a pull request added a site (2026-12-16: Swift 1023 against 1021 from #85527 and #85163, Rust
325 against 324 from #85157). `--base REV` is the per-change check agent-preflight runs on the pull request.

    dev_nightly_sites.py --root DIR --base REV FILE...   exit 1, one `path:line: message` a line, on a
                                                          change that moves the unmarked count without the
                                                          baseline, or a marker without a reason
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ALLOWLIST = "tests/dev_nightly_parity_allowlist.json"
SUFFIX = {"swift": ".swift", "rust": ".rs"}
SKIP_DIRS = {".build", "target", "node_modules", ".git", "DerivedData", "build"}
MARKER_RE = re.compile(r"\bdev-nightly:(.*)$")


def is_test_path(lang: str, rel: str) -> bool:
    parts = Path(rel).parts[:-1]
    if lang == "swift":
        return any(p.endswith("Tests") for p in parts)
    return any(p in ("tests", "benches") for p in parts)


def lang_of(cfg: dict, rel: str) -> str | None:
    for lang, suffix in SUFFIX.items():
        if rel.endswith(suffix) and any(rel.startswith(r.rstrip("/") + "/") for r in cfg[lang]["roots"]):
            return None if is_test_path(lang, rel) else lang
    return None


def scan(text: str, pattern: str) -> tuple[list[int], list[int], list[int]]:
    """(unmarked, marked, marked-without-reason) 1-based line numbers of the gate lines in `text`."""
    rx = re.compile(pattern)
    unmarked: list[int] = []
    marked: list[int] = []
    empty: list[int] = []
    for n, line in enumerate(text.splitlines(), 1):
        if not rx.search(line):
            continue
        m = MARKER_RE.search(line)
        if not m:
            unmarked.append(n)
        elif m.group(1).strip():
            marked.append(n)
        else:
            empty.append(n)
    return unmarked, marked, empty


def tree_files(root: Path, cfg: dict, lang: str):
    for r in cfg[lang]["roots"]:
        for dirpath, dirnames, filenames in os.walk(root / r):
            dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
            for name in filenames:
                if name.endswith(SUFFIX[lang]):
                    rel = os.path.relpath(os.path.join(dirpath, name), root)
                    if not is_test_path(lang, rel):
                        yield rel


def tree_scan(root: Path, cfg: dict, lang: str) -> tuple[int, list[str]]:
    """(unmarked sites in the tree, `path:line` of each marker without a reason)."""
    total = 0
    empty: list[str] = []
    for rel in tree_files(root, cfg, lang):
        text = (root / rel).read_text(encoding="utf-8", errors="ignore")
        u, _, e = scan(text, cfg[lang]["pattern"])
        total += len(u)
        empty.extend(f"{rel}:{n}" for n in e)
    return total, empty


def _show(root: Path, rev: str, rel: str) -> str:
    proc = subprocess.run(["git", "-C", str(root), "show", f"{rev}:{rel}"], capture_output=True, text=True,
                          errors="ignore", check=False)
    return proc.stdout if proc.returncode == 0 else ""


def check_change(root: Path, base: str, changed: list[str]) -> list[str]:
    """`path:line: message` for each problem a change from `base` to the tree at `root` brings."""
    head_cfg = json.loads((root / ALLOWLIST).read_text(encoding="utf-8"))["debug_sites"]
    base_text = _show(root, base, ALLOWLIST)
    base_cfg = json.loads(base_text)["debug_sites"] if base_text else head_cfg
    problems: list[str] = []
    for lang in SUFFIX:
        if "baseline" not in base_cfg.get(lang, {}):
            continue
        delta = 0
        rose: list[tuple[str, list[int]]] = []
        for rel in sorted(set(changed)):
            if lang_of(head_cfg, rel) != lang:
                continue
            pattern = head_cfg[lang]["pattern"]
            head_path = root / rel
            head_text = head_path.read_text(encoding="utf-8", errors="ignore") if head_path.is_file() else ""
            hu, _, he = scan(head_text, pattern)
            bu, _, _ = scan(_show(root, base, rel), pattern)
            delta += len(hu) - len(bu)
            if len(hu) > len(bu):
                rose.append((rel, hu))
            problems.extend(f"{rel}:{n}: `dev-nightly:` with no reason; name why DEV and NIGHTLY differ here"
                            for n in he)
        moved = head_cfg[lang]["baseline"] - base_cfg[lang]["baseline"]
        if moved > 0:
            problems.append(f"{ALLOWLIST}:1: debug_sites.{lang}.baseline went up by {moved}; it only goes down. "
                            f"Record a new site with a `dev-nightly: <reason>` comment on its gate line")
        elif delta > 0:
            for rel, lines in rose:
                problems.extend(f"{rel}:{n}: a {lang} build-mode gate runs in one channel only; gate on a flag or "
                                f"the build identity, or add `// dev-nightly: <why DEV and NIGHTLY differ>` to "
                                f"this line" for n in lines)
        elif delta < moved:
            problems.append(f"{ALLOWLIST}:1: this change removes {moved - delta} unmarked {lang} site(s); lower "
                            f"debug_sites.{lang}.baseline by {moved - delta} to {base_cfg[lang]['baseline'] + delta}")
        elif delta > moved:
            problems.append(f"{ALLOWLIST}:1: debug_sites.{lang}.baseline moved by {moved} but the unmarked {lang} "
                            f"sites moved by {delta}; set it to {base_cfg[lang]['baseline'] + delta}")
    return problems


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", required=True, type=Path)
    ap.add_argument("--base", required=True)
    ap.add_argument("files", nargs="*")
    args = ap.parse_args(argv)
    problems = check_change(args.root.resolve(), args.base, args.files)
    for p in problems:
        print(p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
