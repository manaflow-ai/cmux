"""Every `gh run list --json` field a workflow or script asks for is one gh's run list offers.

2026-11-29 run 46276165369: screen-share-remote-commands-timing.yml asked `gh run list --json databaseId,actor`;
gh answers `Unknown JSON field: "actor"` and the step failed (base red `viewer`). The REST runs list has `actor`.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
# `gh run list --json` with no value lists these (gh 2.8x).
RUN_LIST_FIELDS = {
    "attempt", "conclusion", "createdAt", "databaseId", "displayTitle", "event", "headBranch", "headSha",
    "name", "number", "startedAt", "status", "updatedAt", "url", "workflowDatabaseId", "workflowName",
}
CALL = re.compile(r"gh run list\b((?:\\\n|[^\n])*)")
JSON = re.compile(r"--json[ =]([A-Za-z,]+)")


def sources():
    for base, pattern in ((".github", "*.yml"), (".github", "*.yaml"), ("scripts", "*.sh"), ("scripts", "*.py")):
        yield from (ROOT / base).rglob(pattern)


class GhRunListJsonFields(unittest.TestCase):
    def test_fields_exist(self):
        bad = []
        for path in sources():
            try:
                text = path.read_text(errors="replace")
            except OSError:
                continue
            for call in CALL.finditer(text):
                for fields in JSON.findall(call.group(1)):
                    for field in fields.split(","):
                        if field and field not in RUN_LIST_FIELDS:
                            line = text.count("\n", 0, call.start()) + 1
                            bad.append(f"{path.relative_to(ROOT)}:{line}: gh run list --json {field}")
        self.assertEqual(bad, [], "gh run list has no such --json field (the REST runs list does: gh api)")


if __name__ == "__main__":
    unittest.main()
