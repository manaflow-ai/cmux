"""gh_pages.py reads a GitHub list one bounded page per `gh api` call, and nothing under scripts/
asks gh to paginate on its own: the gh quota wrapper refuses an unbounded paginating call, which
left the merge gate unable to read freezes (cmux#26647)."""
import importlib.util
import io
import json
import re
import subprocess
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("gh_pages", ROOT / "scripts/ci/gh_pages.py")
gh_pages = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gh_pages)

# Files that still pass the flag, each with the reason. The list only shrinks: an entry whose file
# no longer has the flag fails too, so it is removed when the file is converted.
ALLOWED = {
}


# The App Store Connect CLI has its own flag of that name (`asc profiles list --paginate`); it
# spends no GitHub quota, so a line that calls asc is not gh's flag (scripts/ci/ios_ci_profiles.py).
ASC_CALL = re.compile(r"""(?<![\w./-])asc(?:\(|\s|["'],)""")


def flag_lines(text: str) -> list[int]:
    """Lines that pass gh's flag: not a comment, not inside a `code span` (prose about it), and
    not an asc call (asc's own flag)."""
    hits = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith(("#", "//")):
            continue
        code = re.sub(r"`[^`]*`", "", line)
        if "--paginate" in code and not ASC_CALL.search(code):
            hits.append(number)
    return hits


def fake(total, wrapped=None):
    calls = []

    def fetch(url):
        calls.append(url)
        query = dict(part.split("=", 1) for part in url.split("?", 1)[1].split("&"))
        start = (int(query["page"]) - 1) * int(query["per_page"])
        page = [{"n": i} for i in range(start, min(total, start + int(query["per_page"])))]
        return {"total_count": total, wrapped: page} if wrapped else page
    return fetch, calls


class PageTests(unittest.TestCase):
    def test_pages_are_bounded_calls_and_a_short_page_ends_the_list(self):
        fetch, calls = fake(250)
        self.assertEqual(len(gh_pages.items(fetch, "repos/o/r/pulls/1/files?per_page=30")), 250)
        self.assertEqual(calls, [f"repos/o/r/pulls/1/files?per_page=100&page={n}" for n in (1, 2, 3)])

    def test_the_query_is_kept_and_its_own_page_size_replaced(self):
        fetch, calls = fake(0)
        gh_pages.items(fetch, "repos/o/r/actions/runs/1/jobs?filter=latest&per_page=100&page=4")
        self.assertEqual(calls, ["repos/o/r/actions/runs/1/jobs?filter=latest&per_page=100&page=1"])

    def test_a_wrapped_list_is_read_from_its_one_list_field(self):
        fetch, _ = fake(130, wrapped="check_runs")
        pages = gh_pages.pages(fetch, "repos/o/r/commits/x/check-runs")
        self.assertEqual([len(p["check_runs"]) for p in pages], [100, 30])
        self.assertEqual(len(gh_pages.items(fetch, "repos/o/r/commits/x/check-runs")), 130)

    def test_an_exact_multiple_reads_one_empty_page_more(self):
        fetch, calls = fake(200)
        self.assertEqual(len(gh_pages.items(fetch, "x")), 200)
        self.assertEqual(len(calls), 3)

    def test_a_list_past_the_cap_fails_closed(self):
        fetch, calls = fake(10**6)
        with self.assertRaisesRegex(gh_pages.PageCapError, "more than 30 pages"):
            gh_pages.items(fetch, "x")
        self.assertEqual(len(calls), gh_pages.MAX_PAGES)

    def test_workers_read_the_counted_pages_side_by_side_with_the_same_answer(self):
        import threading
        import time
        fetch, calls = fake(25 * 30 + 7, wrapped="jobs")
        live, peak, lock = [0], [0], threading.Lock()

        def slow(url):
            with lock:
                live[0] += 1
                peak[0] = max(peak[0], live[0])
            time.sleep(0.05)
            with lock:
                live[0] -= 1
            return fetch(url)
        started = time.monotonic()
        got = gh_pages.pages(slow, "repos/o/r/actions/runs/1/jobs?filter=all", per_page=30, workers=8)
        took = time.monotonic() - started
        self.assertEqual([len(p["jobs"]) for p in got], [30] * 25 + [7])
        self.assertEqual([j["n"] for p in got for j in p["jobs"]], list(range(25 * 30 + 7)))
        self.assertEqual(sorted(calls), sorted(f"repos/o/r/actions/runs/1/jobs?filter=all&per_page=30&page={n}"
                                               for n in range(1, 27)))
        self.assertGreater(peak[0], 1)
        self.assertLess(took, 26 * 0.05 / 2)  # one after another took 26 x 50 ms

    def test_workers_read_on_past_a_count_the_list_outgrew(self):
        fetch, calls = fake(100, wrapped="jobs")

        def stale_count(url):
            page = fetch(url)
            return {**page, "total_count": 60} if url.endswith("page=1") else page
        got = gh_pages.pages(stale_count, "x", per_page=30, workers=4)
        self.assertEqual(sum(len(p["jobs"]) for p in got), 100)

    def test_workers_fail_closed_on_a_count_past_the_cap(self):
        fetch, calls = fake(10**6, wrapped="jobs")
        with self.assertRaisesRegex(gh_pages.PageCapError, "more than 30 pages"):
            gh_pages.pages(fetch, "x", workers=8)
        self.assertEqual(len(calls), 1)

    def test_an_unexpected_page_shape_raises(self):
        with self.assertRaises(TypeError):
            gh_pages.items(lambda url: {"a": [], "b": []}, "x")

    def test_the_command_line_exits_2_at_the_cap_and_prints_fields(self):
        original = gh_pages.gh_json
        self.addCleanup(setattr, gh_pages, "gh_json", original)
        gh_pages.gh_json, _ = fake(10**6)
        with redirect_stderr(io.StringIO()) as err:
            self.assertEqual(gh_pages.main(["x"]), 2)
        self.assertIn("cut short", err.getvalue())
        gh_pages.gh_json = lambda url: [{"filename": "a"}, {"filename": ""}, {"filename": "b"}]
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(gh_pages.main(["x", "--field", "filename"]), 0)
        self.assertEqual(out.getvalue(), "a\nb\n")
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(gh_pages.main(["x", "--slurp"]), 0)
        self.assertEqual(json.loads(out.getvalue()), [[{"filename": "a"}, {"filename": ""}, {"filename": "b"}]])


class NoPaginateFlagTests(unittest.TestCase):
    def test_nothing_under_scripts_passes_the_paginate_flag(self):
        listed = subprocess.run(["git", "ls-files", "scripts"], cwd=ROOT, check=True,
                                capture_output=True, text=True).stdout.splitlines()
        offenders = []
        for name in listed:
            path = ROOT / name
            if not path.is_file():
                continue
            try:
                text = path.read_text()
            except (UnicodeDecodeError, OSError):
                continue
            hits = flag_lines(text)
            if hits and name not in ALLOWED:
                offenders.append(f"{name}:{','.join(map(str, hits))}")
            if not hits and name in ALLOWED:
                offenders.append(f"{name} no longer passes the flag: remove it from ALLOWED")
        self.assertEqual(offenders, [], "gh api's paginate flag is one unbounded call the gh quota wrapper "
                                        "refuses; read pages with scripts/ci/gh_pages.py instead")

    def test_the_lint_sees_the_flag_and_ignores_prose(self):
        self.assertEqual(flag_lines('gh api --paginate "x"\n# gh api --paginate\nNot `gh api --paginate`.\n'
                                    'args = ["api", "--paginate"]\n'), [1, 4])

    def test_the_lint_ignores_asc_s_own_paginate_flag(self):
        self.assertEqual(flag_lines('certs = asc("certificates", "list", "--paginate")\n'
                                    'asc profiles list --paginate\n'
                                    'subprocess.run(["asc", "apps", "list", "--paginate"])\n'
                                    'gh api --paginate repos/x/basc\n'), [4])


if __name__ == "__main__":
    unittest.main()
