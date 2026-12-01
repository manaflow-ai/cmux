#!/usr/bin/env python3
"""Build tasks_deep2 from tasks_deep: each task joins two tasks_deep modules, and is solved only when both are.

The pairs are tasks_deep tasks codex/gpt-5.6-luna (-e low) did not always solve but did solve at least once in both
results/ runs, matched so the product of their mean single rates is near 0.45 (best-of-4's perfect-judge gain
1-(1-p)^4-p peaks at p=0.37). `python3 make_deep2.py` rewrites tasks_deep2/; `run.py check --set tasks_deep2` checks it.
"""
from pathlib import Path
import shutil

HERE = Path(__file__).resolve().parent
SRC = HERE / "tasks_deep"
PAIRS = (
    ("oscparse", "backoff"), ("oscparse", "mdlinks"), ("keyring", "argvquote"), ("keyring", "splittree"),
    ("intervalset", "ansiwrap"), ("intervalset", "wcdiff"), ("cursorpage", "globmatch"), ("cursorpage", "ttlcache"),
    ("sortkeys", "focusorder"), ("sortkeys", "envexpand"), ("tablefmt", "sessiontree"), ("tablefmt", "rangemerge"),
    ("tokenbucket", "focusorder"), ("tokenbucket", "backoff"), ("splittree", "rangemerge"), ("ansiwrap", "globmatch"),
)
# tasks_deep2h: the same build for claude/haiku, the only attempt model while Codex is capped: haiku solves 22 of
# tasks_deep's 27 modules every time, so these join the five it misses (keyring 0, hunkapply 0.5, envexpand,
# globmatch and tokenize2 0.75; results/tasks_deep-haiku4-sonnet-identical.json), products 0.28-0.56.
# 2026-11-30 run (haiku x4 plans-diverse, sonnet judge: single 0.6875, pick 1.0): every miss was tokenize2,
# hunkapply or keyring, and envexpand_globmatch and envexpand_globmatch_tokenize2 were solved by all 4 attempts, so
# those two give the judge nothing to pick. They are replaced by groups of the three modules haiku still misses.
HAIKU = (
    ("hunkapply", "envexpand"), ("hunkapply", "globmatch"), ("hunkapply", "tokenize2"), ("envexpand", "tokenize2"),
    ("globmatch", "tokenize2"), ("keyring", "envexpand"), ("keyring", "tokenize2"), ("keyring", "hunkapply"),
    ("hunkapply", "keyring", "tokenize2"), ("globmatch", "keyring"),
)
SETS = {"tasks_deep2": PAIRS, "tasks_deep2h": HAIKU}
HIDDEN = '''import importlib.util, pathlib

_here = pathlib.Path(__file__).resolve().parent
for _m in {mods!r}:
    _spec = importlib.util.spec_from_file_location("hidden_" + _m, _here / ("hidden_" + _m + ".py"))
    _mod = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(_mod)
    for _k in dir(_mod):
        if _k.startswith("test_"):
            globals()["test_" + _m + "__" + _k[5:]] = getattr(_mod, _k)
'''


def build(out: Path, groups: tuple) -> None:
    if out.exists():
        shutil.rmtree(out)
    for mods in groups:
        task = out / "_".join(mods)
        for v in ("starter", "reference", "partial"):
            (task / v).mkdir(parents=True)
        for m in mods:
            for v in ("starter", "reference"):
                shutil.copy(SRC / m / f"{v}.py", task / v / f"{m}.py")
            shutil.copy(SRC / m / "hidden_test.py", task / f"hidden_{m}.py")
        # partial: every module fixed but the last, so any one bug left in fails.
        for m in mods[:-1]:
            shutil.copy(SRC / m / "reference.py", task / "partial" / f"{m}.py")
        shutil.copy(SRC / mods[-1] / "starter.py", task / "partial" / f"{mods[-1]}.py")
        (task / "modules").write_text("".join(f"{m}\n" for m in mods))
        (task / "hidden_test.py").write_text(HIDDEN.format(mods=tuple(mods)))
        (task / "prompt.md").write_text("\n\n".join(f"## `{m}.py`\n\n" + (SRC / m / "prompt.md").read_text().strip()
                                                   for m in mods) + "\n")
    print(f"{out.name}: {len(groups)} tasks")


def main() -> None:
    for name, groups in SETS.items():
        build(HERE / name, groups)

if __name__ == "__main__":
    main()
