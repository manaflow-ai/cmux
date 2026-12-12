#!/usr/bin/env bash
# Usage: bash .sage-proof/run.sh main|head TEST_NAME
# Runs one tests/test_ci_change_areas.py test against the overlaid detector as is (main)
# or with cmux-infra#6239's three edits applied (head).
set -euo pipefail
mode="$1"; name="$2"
# The scratch files name helpers and tests; out of the index, the walk under test does not see them.
proof="$(mktemp -d)"; cp -R .sage-proof/. "$proof/"; git rm -r -q --cached .sage-proof
if [[ "$mode" == pr2 ]]; then
  # cmux-infra lane/sage-detector-data-suffix-names head, whole file.
  cp "$proof/pr2_detect.py" scripts/ci/detect_ci_change_areas.py; echo "pr2 detector in place"; mode=head
fi
if [[ "$mode" == pr ]]; then
  # cmux-infra#6371 head as published, whole file.
  cp "$proof/pr_detect.py" scripts/ci/detect_ci_change_areas.py; echo "pr detector in place"; mode=head
fi
if [[ "$mode" == fix ]]; then
  python3 - <<'PY'
p = "scripts/ci/detect_ci_change_areas.py"
s = open(p).read()
edits = [
    ('def _registry_lane_is_inert(root: Path, test: str) -> bool:',
     'def _registry_lane_is_inert(root: Path, test: str, no_entry: bool = False) -> bool:'),
    ('    return bool(lanes) and all(lane in _TEST_REGISTRY_INERT_LANES for lane in lanes)',
     '    if not lanes:\n        return no_entry\n    return all(lane in _TEST_REGISTRY_INERT_LANES for lane in lanes)'),
    ('    if not _registry_lane_is_inert(root, test):\n        return False\n    stem = Path(test).stem',
     '    if not _registry_lane_is_inert(root, test, no_entry=True):\n        return False\n    stem = Path(test).stem'),
    ('        elif namer.endswith((".sh", ".bash", ".zsh")) and _shell_runner_names(root, namer, test) is False:\n            continue\n        return False',
     '        elif namer.endswith((".sh", ".bash", ".zsh")) and _shell_runner_names(root, namer, test) is False:\n            continue\n        elif namer.startswith("scripts/") and namer.endswith((".sh", ".bash", ".zsh")):\n            hand = _files_naming(root, Path(namer).stem)\n            if hand is not None and not [n for n in hand if n != namer and _may_run(root, n, namer)]:\n                continue\n        return False'),
    ('def _nothing_imports_test(root: Path, test: str) -> bool:',
     'def _nothing_imports_test(root: Path, test: str, references=None) -> bool:'),
    ('        if namer.endswith(".py"):\n            try:\n                text = (root / namer).read_text(encoding="utf-8", errors="replace")\n            except OSError:\n                return False\n            if _python_names(text, stem, imports_only=True) is False:',
     '        if namer.startswith("tests/") and is_guard_only_test(namer, references):\n            continue\n        if namer.endswith(".py"):\n            try:\n                text = (root / namer).read_text(encoding="utf-8", errors="replace")\n            except OSError:\n                return False\n            if _python_names(text, stem, imports_only=True) is False:'),
    ('        elif namer.endswith((".sh", ".bash", ".zsh")) and _shell_runner_names(root, namer, test) is False:\n            continue\n        elif',
     '        elif namer.endswith(_HASH_COMMENT_SUFFIXES) and _shell_runner_names(root, namer, test) is False:\n            continue\n        elif'),
    ('                        and not (runner.startswith(("tests/", "scripts/"))\n                                 and runner.endswith((".sh", ".bash", ".zsh"))\n                                 and _shell_runner_names(root, runner, referrer) is False)',
     '                        and not (runner.endswith(_HASH_COMMENT_SUFFIXES)\n                                 and _shell_runner_names(root, runner, referrer) is False)'),
    ('and _nothing_imports_test(root, runner))))', 'and _nothing_imports_test(root, runner, test_references))))'),
    ('if not runners and _nothing_imports_test(root, referrer):', 'if not runners and _nothing_imports_test(root, referrer, test_references):'),
    ('def _shell_runner_names(root: Path, runner: str, test: str) -> Optional[bool]:',
     'def _cites_only_in_comments(root: Path, runner: str, test: str) -> bool:\n    if runner.endswith(_HASH_COMMENT_SUFFIXES):\n        return _shell_runner_names(root, runner, test) is False\n    if not runner.endswith(_SLASH_COMMENT_SUFFIXES):\n        return False\n    try:\n        text = (root / runner).read_text(encoding="utf-8", errors="replace")\n    except OSError:\n        return False\n    return not _names(_without_slash_comments(text), test)\n\n\ndef _shell_runner_names(root: Path, runner: str, test: str) -> Optional[bool]:'),
    ('        elif namer.endswith(_HASH_COMMENT_SUFFIXES) and _shell_runner_names(root, namer, test) is False:',
     '        elif _cites_only_in_comments(root, namer, test):'),
    ('                        and not (runner.endswith(_HASH_COMMENT_SUFFIXES)\n                                 and _shell_runner_names(root, runner, referrer) is False)',
     '                        and not _cites_only_in_comments(root, runner, referrer)'),
    ('                            if not [namer for namer in namers if namer != runner]:',
     '                            if not [namer for namer in namers if namer != runner and _may_run(root, namer, runner)]:'),
    ('def _cites_only_in_comments(root: Path, runner: str, test: str) -> bool:',
     'def _may_run(root: Path, namer: str, target: str) -> bool:\n    if referrer_role(namer) in ("documentation", "data") or _cites_only_in_comments(root, namer, target):\n        return False\n    return not (namer.endswith(".py") and _python_runner_names(root, namer, target) is False)\n\n\ndef _cites_only_in_comments(root: Path, runner: str, test: str) -> bool:'),
    ('def _load_macos_job_test_references(root: Path)', '# Jobs of the step table (ci/steps.toml `[jobs]`) that run on Linux: pr-pipeline.yml\'s one Linux VM, the sharded\n# browser suites, the idle-class advisory job and the machine-less verdict. A step in any other job (mac, ios, or one\n# this list does not know yet) counts as a Mac job\'s, so a new job kind fails open.\n_STEP_TABLE_LINUX_JOBS = frozenset({"linux", "web-browser", "advisory", "verdict"})\n\n\ndef _step_table_test_references(root: Path) -> Optional[tuple[frozenset[str], frozenset[str]]]:\n    """The tests/ paths the step table\'s steps run (ci/steps.toml and each ci/steps.d/NAME.toml, as\n    scripts/ci/ci_steps.py merges them), as (in a Mac job\'s steps, in any step), or None when a step file does not\n    read (the caller fails open). The PR pipeline runs these steps rather than workflow jobs: ci/steps.toml\'s\n    skill-contracts step runs tests/test_cmux_bug_triage.py on the Linux VM, and before the table was read that\n    test counted as run nowhere a workflow names, so every helper it names became every area."""\n    table = root / "ci" / "steps.toml"\n    if not table.is_file():\n        return frozenset(), frozenset()\n    try:\n        import tomllib\n    except ImportError:\n        return None\n    step_dir = root / "ci" / "steps.d"\n    macos: set[str] = set()\n    everywhere: set[str] = set()\n    for step_file in [table, *(sorted(step_dir.glob("*.toml")) if step_dir.is_dir() else [])]:\n        try:\n            steps = tomllib.loads(step_file.read_text(encoding="utf-8")).get("step", {})\n        except (OSError, UnicodeDecodeError, ValueError):\n            return None\n        if not isinstance(steps, dict) or not all(isinstance(step, dict) for step in steps.values()):\n            return None\n        for step in steps.values():\n            references = set(_TEST_REFERENCE_RE.findall(json.dumps(step.get("run", ""))))\n            everywhere |= references\n            if step.get("job") not in _STEP_TABLE_LINUX_JOBS:\n                macos |= references\n    return frozenset(macos), frozenset(everywhere)\n\n\n' + 'def _load_macos_job_test_references(root: Path)'),
    ('    except OSError:\n        return None\n    return frozenset(macos), frozenset(everywhere)', '    except OSError:\n        return None\n    steps = _step_table_test_references(root)\n    if steps is None:\n        return None\n    return frozenset(macos | steps[0]), frozenset(everywhere | steps[1])'),
    ('    if not _registry_lane_is_inert(root, test, no_entry=True):\n        return False\n    stem = Path(test).stem',
     '    if is_test_registry_path(test) or not _registry_lane_is_inert(root, test, no_entry=True):\n        return False\n    stem = Path(test).stem'),
    ('    if _is_run_request_file(path) or _is_github_table(path):\n        return "data"\n',
     '    if _is_run_request_file(path) or _is_github_table(path):\n        return "data"\n    if path.startswith("ci/") and path.endswith((".json", ".toml")):\n        return "data"\n'),
    ('            if role == "script":\n                tokens.append(Path(referrer).stem)\n                continue',
     '            if role == "script":\n                tokens.append(Path(referrer).stem if Path(referrer).suffix else referrer)\n                continue'),
    ('    return frozenset(macos | steps[0]), frozenset(everywhere | steps[1])',
     '    return frozenset(macos), frozenset(everywhere | steps[0] | steps[1])'),
]
for old, new in edits:
    assert s.count(old) == 1, old
    s = s.replace(old, new)
open(p, "w").write(s)
print("fix-patched", p)
PY
  mode=head
fi
if [[ "$mode" == head ]] && ! grep -q '"\.cjs"' scripts/ci/detect_ci_change_areas.py; then
  python3 - <<'PY'
p = "scripts/ci/detect_ci_change_areas.py"
s = open(p).read()
edits = [
    ('_WALKABLE_SCRIPT_SUFFIXES = (".py", ".sh", ".bash", ".zsh", ".js", ".mjs", ".ts", ".ps1")',
     '_WALKABLE_SCRIPT_SUFFIXES = (".py", ".sh", ".bash", ".zsh", ".js", ".mjs", ".cjs", ".ts", ".ps1")'),
    ('return every_area(f"{runner} runs {referrer} and nothing names it")', 'continue'),
]
for old, new in edits:
    assert s.count(old) == 1, old
    s = s.replace(old, new)
lines = s.split("\n")
i = next(n for n, l in enumerate(lines) if l.strip().startswith("def is_plainly_linux_runner"))
j = next(n for n in range(i, len(lines)) if "macos" in lines[n] and "re." in lines[n])
indent = lines[j][: len(lines[j]) - len(lines[j].lstrip())]
lines.insert(j, indent + "value = re.sub(r\"\\['ci/[\\w-]+'\\]\", \"\", value)")
open(p, "w").write("\n".join(lines))
print("patched", p)
PY
fi
if [[ "$name" == peel:* ]]; then
  # Register as manual each unregistered test the walk stops on, until it stops on none; list them.
  for i in $(seq 1 80); do
    t="$(python3 - "${name#peel:}" <<'PY'
import re, sys, tomllib, glob
from pathlib import Path
sys.path.insert(0, "scripts/ci")
import detect_ci_change_areas as d
reg = set()
for f in glob.glob("tests/test-execution.d/*.toml"):
    reg |= {e.get("path") for e in tomllib.load(open(f, "rb")).get("test", [])}
root = Path(".")
refs = d._load_macos_job_test_references(root)
for p in sys.argv[1].split(","):
    why = []
    r = d.ci_helper_areas(p, root, refs, base_root=root, why=why)
    m = re.match(r"(tests/\S+\.py) names \S+ and runs outside the Linux guards$", why[0]) if why else None
    if m and m.group(1) not in reg:
        print(m.group(1)); break
    print("ROUTE", p, r, why, file=sys.stderr)
PY
)"
    [[ -z "$t" ]] && break
    echo "PEELED $t"
    printf '\n[[test]]\npath = "%s"\nlane = "manual"\n' "$t" >> tests/test-execution.d/ci.toml
  done
  exit 0
fi
if [[ "$name" == probe:* ]]; then
  python3 - "${name#probe:}" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, "scripts/ci")
import detect_ci_change_areas as d
root = Path(".")
refs = d._load_macos_job_test_references(root)
for t in sys.argv[1].split(","):
    print("TEST", t, "guard_only", d.is_guard_only_test(t, refs), "unrouted", d.is_unrouted_test(t, refs),
          "inert", d._registry_lane_is_inert(root, t), "nothing_imports", d._nothing_imports_test(root, t))
    for stem in (t, Path(t).stem):
        for n in d._files_naming(root, stem) or []:
            info = {"role": d.referrer_role(n)}
            if n.endswith(".py"):
                info["py_runner"] = d._python_runner_names(root, n, t)
                txt = (root / n).read_text(errors="replace")
                info["py_imports"] = d._python_names(txt, Path(t).stem, imports_only=True)
                if n.startswith("tests/"):
                    info["n_guard_only"] = d.is_guard_only_test(n, refs)
                    info["n_unrouted"] = d.is_unrouted_test(n, refs)
            if n.endswith(".sh"):
                info["sh_runner"] = d._shell_runner_names(root, n, t)
            print("  NAMER", stem, n, info)
PY
  exit 0
fi
if [[ "$name" == cls:* ]]; then
  python3 - "${name#cls:}" <<'PY'
import sys
sys.path.insert(0, "scripts/ci")
import detect_ci_change_areas as d
for p in sys.argv[1].split(","):
    fb = []
    print("CLS", p, d.classify_files([p], fallbacks=fb), fb)
PY
  exit 0
fi
if [[ "$name" == why:* ]]; then
  python3 - "${name#why:}" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, "scripts/ci")
import detect_ci_change_areas as d
root = Path(".")
refs = d._load_macos_job_test_references(root)
for p in sys.argv[1].split(","):
    why = []
    print(p, d.ci_helper_areas(p, root, refs, base_root=root, why=why), why)
PY
  exit 0
fi
if [[ "$name" == guard:* ]]; then
  cp "$proof/${name#guard:}" scripts/ci/tests/ && exec python3 "scripts/ci/tests/${name#guard:}" -v
fi
if [[ "$name" == file:* ]]; then
  f="${name#file:}"; [[ "$f" == .sage-proof/* ]] && f="$proof/${f#.sage-proof/}"
  exec python3 "$f"
fi
# From the repository root, as python3 tests/test_ci_change_areas.py runs: classify_files reads the tree at ".".
python3 -c "import sys; sys.path.insert(0, 'tests'); import test_ci_change_areas as t; t.${name}(); print('PASS ${name}')"
