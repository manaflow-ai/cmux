#!/usr/bin/env python3
"""Build tasks_deep2 from tasks_deep: each task joins two tasks_deep modules, and is solved only when both are.

The pairs are tasks_deep tasks codex/gpt-5.6-luna (-e low) did not always solve but did solve at least once in both
results/ runs, matched so the product of their mean single rates is near 0.45 (best-of-4's perfect-judge gain
1-(1-p)^4-p peaks at p=0.37). `python3 make_deep2.py` rewrites tasks_deep2/; `run.py check --set tasks_deep2` checks it.
"""
from pathlib import Path
import shutil

HERE = Path(__file__).resolve().parent
SRC, OUT = HERE / "tasks_deep", HERE / "tasks_deep2"
PAIRS = (
    ("oscparse", "backoff"), ("oscparse", "mdlinks"), ("keyring", "argvquote"), ("keyring", "splittree"),
    ("intervalset", "ansiwrap"), ("intervalset", "wcdiff"), ("cursorpage", "globmatch"), ("cursorpage", "ttlcache"),
    ("sortkeys", "focusorder"), ("sortkeys", "envexpand"), ("tablefmt", "sessiontree"), ("tablefmt", "rangemerge"),
    ("tokenbucket", "focusorder"), ("tokenbucket", "backoff"), ("splittree", "rangemerge"), ("ansiwrap", "globmatch"),
)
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


def main() -> None:
    if OUT.exists():
        shutil.rmtree(OUT)
    for a, b in PAIRS:
        task = OUT / f"{a}_{b}"
        for v in ("starter", "reference", "partial"):
            (task / v).mkdir(parents=True)
        for m in (a, b):
            for v in ("starter", "reference"):
                shutil.copy(SRC / m / f"{v}.py", task / v / f"{m}.py")
            shutil.copy(SRC / m / "hidden_test.py", task / f"hidden_{m}.py")
        # partial: the first module fixed, the second left as shipped, so one bug fixed alone fails.
        shutil.copy(SRC / a / "reference.py", task / "partial" / f"{a}.py")
        shutil.copy(SRC / b / "starter.py", task / "partial" / f"{b}.py")
        (task / "modules").write_text(f"{a}\n{b}\n")
        (task / "hidden_test.py").write_text(HIDDEN.format(mods=(a, b)))
        (task / "prompt.md").write_text("\n\n".join(f"## `{m}.py`\n\n" + (SRC / m / "prompt.md").read_text().strip()
                                                   for m in (a, b)) + "\n")
    print(f"tasks_deep2: {len(PAIRS)} tasks")


if __name__ == "__main__":
    main()
