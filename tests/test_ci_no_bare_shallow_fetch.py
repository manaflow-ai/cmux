"""A depth-limited `git fetch` that names a remote and nothing to fetch is banned in CI scripts.

`git fetch --deepen=200 origin` on a depth-1 checkout takes the remote's default refspec, every
branch and tag (~50k refs), and deepens all of them: a golden compile spent 40-52 minutes in it.
Name the commit: `git fetch --no-tags --deepen=200 origin "$sha"`.
"""

import re
import shlex
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEPTH_FLAGS = ("--depth", "--deepen", "--shallow-since", "--shallow-exclude")
# Options of `git fetch` that consume the next word when given without `=`.
VALUE_FLAGS = {"--depth", "--deepen", "--shallow-since", "--shallow-exclude", "--upload-pack",
               "--jobs", "-j", "--filter", "--server-option", "-o", "--refmap", "--negotiation-tip"}


def candidate_files():
    for pattern in ("scripts/**/*.sh", "scripts/**/*.bash", ".github/workflows/*.yml",
                    ".github/workflows/*.yaml", ".github/actions/**/*.yml", "tests/**/*.sh"):
        yield from ROOT.glob(pattern)


def logical_lines(text):
    out, buf, start = [], "", 0
    for number, line in enumerate(text.splitlines(), 1):
        if not buf:
            start = number
        if line.rstrip().endswith("\\"):
            buf += line.rstrip()[:-1] + " "
            continue
        out.append((start, buf + line))
        buf = ""
    if buf:
        out.append((start, buf))
    return out


def bare_shallow_fetches(text):
    found = []
    for number, line in logical_lines(text):
        if line.lstrip().startswith("#"):
            continue
        for segment in re.split(r"&&|\|\||;|\|", line):
            if not re.search(r"\bgit\b.*\bfetch\b", segment) or not any(f in segment for f in DEPTH_FLAGS):
                continue
            try:
                words = shlex.split(segment, comments=True)
            except ValueError:
                words = segment.split()
            if "fetch" not in words:
                continue
            args, skip = [], False
            for word in words[words.index("fetch") + 1:]:
                if skip:
                    skip = False
                elif word in VALUE_FLAGS:
                    skip = True
                elif not word.startswith("-") and not re.match(r"^\d*[<>]", word):
                    args.append(word)
            if len(args) < 2:
                found.append((number, segment.strip()))
    return found


class NoShallowDevFetchTests(unittest.TestCase):
    def test_detector_catches_the_bare_form(self):
        self.assertTrue(bare_shallow_fetches('git fetch --deepen=200 origin\n'))
        self.assertTrue(bare_shallow_fetches('git fetch --no-tags --depth 50 "$REMOTE" 2>/dev/null\n'))
        self.assertTrue(bare_shallow_fetches('git fetch --deepen=200 \\\n  origin\n'))

    def test_detector_allows_a_named_commit(self):
        self.assertFalse(bare_shallow_fetches('git fetch --no-tags --deepen=200 origin "$sha"\n'))
        self.assertFalse(bare_shallow_fetches('git fetch --depth=1 origin main\n'))
        self.assertFalse(bare_shallow_fetches('git fetch origin\n'))
        self.assertFalse(bare_shallow_fetches('# git fetch --deepen=200 origin\n'))

    def test_no_script_or_workflow_deepens_every_ref(self):
        offenders = []
        for path in sorted(set(candidate_files())):
            if not path.is_file():
                continue
            for number, segment in bare_shallow_fetches(path.read_text(errors="replace")):
                offenders.append(f"{path.relative_to(ROOT)}:{number}: {segment}")
        self.assertEqual(offenders, [], "name the commit to deepen: git fetch --no-tags --deepen=N REMOTE SHA")


if __name__ == "__main__":
    unittest.main()
