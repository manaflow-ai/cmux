import csv
import importlib.util
import io
import pathlib
import tempfile
import unittest
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/gh_call_rank.py"
FIXTURE = ROOT / "tests/fixtures/gh_call_rank"
WORKFLOW = ROOT / ".github/workflows/ci-token-budget-sampler.yml"
SPEC = importlib.util.spec_from_file_location("gh_call_rank", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MODULE)

GITHUB_TOKEN_RESET = 1796032555


def table(tables, dim):
    out = {}
    for d, key, calls, gt, refused in MODULE.rows_of(tables):
        if d == dim:
            out[key] = (calls, gt, refused)
    return out


class ParseTest(unittest.TestCase):
    def test_every_logger_format(self):
        lines = (FIXTURE / "run-1/build/3_Route the PR.txt").read_text().splitlines()
        rows = [MODULE.parse_line(l) for l in lines]
        tags = [r["tag"] if r else None for r in rows]
        self.assertEqual(tags, ["py:route.py", "py:route.py", "gh", "gh-bucket", "js", "curl", "gh", None, None])
        self.assertEqual(rows[2]["path"], "/repos/manaflow-ai/cmux/actions/runs/N/jobs")
        self.assertIsNone(rows[2]["reset"])
        self.assertEqual(rows[6]["kind"], "gh-refused")
        self.assertEqual(rows[6]["status"], "403")

    def test_fold_drops_query_and_numbers(self):
        self.assertEqual(MODULE.fold("/repos/o/r/pulls/12/files?page=2"), "/repos/o/r/pulls/N/files")


class RankTest(unittest.TestCase):
    def test_ranks_and_names_github_token(self):
        tables = MODULE.rank(FIXTURE, GITHUB_TOKEN_RESET)
        self.assertEqual(table(tables, "workflow_job")["CI / build"], (5, 4, 1))
        self.assertEqual(table(tables, "step")["CI / build / Route the PR"], (5, 4, 1))
        self.assertEqual(table(tables, "token"), {"GITHUB_TOKEN": (4, 4, 1), "other": (1, 0, 0)})
        paths = table(tables, "path")
        self.assertEqual(paths["GET /repos/manaflow-ai/cmux/pulls/{n}"], (2, 2, 1))
        # The gh line has no headers; its fingerprint's pool comes from the same log.
        self.assertEqual(paths["GET /repos/manaflow-ai/cmux/actions/runs/N/jobs"], (1, 1, 0))
        self.assertEqual(paths["POST /repos/manaflow-ai/cmux/issues/{n}/comments"], (1, 0, 0))
        self.assertNotIn("GET /rate_limit", paths)  # free, not a call
        self.assertEqual(next(iter(table(tables, "path"))), "GET /repos/manaflow-ai/cmux/pulls/{n}")

    def test_without_reset_token_is_unknown(self):
        tables = MODULE.rank(FIXTURE, None)
        self.assertEqual(set(table(tables, "token")), {"unknown"})

    def test_csv_and_markdown(self):
        tables = MODULE.rank(FIXTURE, GITHUB_TOKEN_RESET)
        buf = io.StringIO()
        MODULE.write_csv(tables, buf)
        rows = list(csv.DictReader(io.StringIO(buf.getvalue())))
        self.assertEqual(rows[0]["dimension"], "workflow_job")
        md = MODULE.markdown(tables, 5, "note")
        self.assertIn("| `CI / build` | 5 | 4 | 1 |", md)
        self.assertIn("### By endpoint", md)


class ExtractTest(unittest.TestCase):
    def test_zip_entries_never_leave_their_dir(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("build/1_a.txt", "x")
            z.writestr("../escape.txt", "x")
        with tempfile.TemporaryDirectory() as d:
            dest = pathlib.Path(d) / "run-1"
            self.assertEqual(MODULE.safe_extract(buf.getvalue(), dest), 1)
            self.assertFalse((pathlib.Path(d) / "escape.txt").exists())
            with self.assertRaises(FileExistsError):
                MODULE.safe_extract(buf.getvalue(), dest)


class WorkflowTest(unittest.TestCase):
    def test_rank_job_reads_on_the_app_token_on_the_secret_label(self):
        text = WORKFLOW.read_text()
        job = text[text.index("\n  rank:"):]
        self.assertIn("'cmux-gcp-secret-jit-x64'", job)
        self.assertIn("permission-actions: read", job)
        self.assertIn("scripts/ci/gh_call_rank.py fetch", job)
        self.assertIn("--max-calls 30", job)
        self.assertIn("persist-credentials: false", job)


if __name__ == "__main__":
    unittest.main()
