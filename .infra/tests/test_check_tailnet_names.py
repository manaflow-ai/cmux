#!/usr/bin/env python3
"""scripts/ci/check_tailnet_names.py: a new real tailnet name or address in a tracked file fails, placeholders and
the known ones (the baseline) pass, and the log never carries the match."""
import contextlib
import importlib.util
import io
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("check_tailnet_names", ROOT / "scripts/ci/check_tailnet_names.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


def repo(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


class TailnetNames(unittest.TestCase):
    def test_real_names_and_addresses_count_and_placeholders_pass(self):
        root = repo({
            "a/real.ts": 'const H = "box.tail9f8e7d.ts.net"; const IP = "100.101.7.9";\n',
            "a/custom.md": "reach it at studio.some-team.ts.net\n",
            "a/placeholders.rs": ('let a = "vm.tail.ts.net"; let b = "h.tail1234.ts.net"; let c = "x.example.ts.net";\n'
                                  'let d = "100.64.0.7"; let e = "100.100.100.100"; let f = "100.64.0.0/10";\n'
                                  'let g = "10.0.0.1"; let h = "100.200.1.1"; let i = "n.example-tailnet.ts.net";\n'),
        })
        self.assertEqual(check.counts(root), {"a/real.ts": 2, "a/custom.md": 1})
        self.assertEqual(check.counts(root, ["a/custom.md", "a/placeholders.rs"]), {"a/custom.md": 1})
        self.assertEqual(check.counts(root, []), {})

    def test_reserved_spec_addresses_are_not_tailnet_addresses(self):
        # Addresses Tailscale never gives a node (its service ranges 100.100.0.0/24 and 100.100.100.0/24, the
        # ChromeOS range 100.115.92.0/23), the top edge of 100.64.0.0/10, and non-canonical (leading-zero) forms
        # name no machine: tests of range checks need them verbatim.
        root = repo({
            "a/spec.ts": ('const A = ["100.127.255.255", "100.127.255.254", "100.100.100.200", "100.100.0.1",\n'
                          '  "100.115.92.1", "100.115.93.7", "100.64.01.2", "100.100.100.53"];\n'),
            "a/real.ts": ('const B = ["100.101.7.9", "100.100.5.7", "100.115.94.1", "100.127.255.253",\n'
                          '  "100.127.254.255", "box.tail9f8e7d.ts.net"];\n'),
        })
        self.assertEqual(check.counts(root), {"a/real.ts": 6})

    def test_changed_reads_the_commit_against_its_parent(self):
        root = repo({"a/old.ts": "x\n"})
        git = ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.com"]
        subprocess.run([*git, "commit", "-qm", "one"], check=True)
        self.assertIsNone(check.changed(root))
        (root / "a/new.ts").write_text('const H = "box.tail9f8e7d.ts.net";\n')
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-qm", "two"], check=True)
        self.assertEqual(check.changed(root), ["a/new.ts"])
        self.assertEqual(check.counts(root, check.changed(root)), {"a/new.ts": 1})

    def test_baseline_only_goes_down(self):
        found = {"a/real.ts": 2, "a/new.ts": 1}
        self.assertEqual(len(check.problems(found, {})), 2)
        self.assertEqual(check.problems(found, {"a/real.ts": 2, "a/new.ts": 1}), [])
        self.assertEqual(len(check.problems(found, {"a/real.ts": 1, "a/new.ts": 1})), 1)

    def test_the_message_never_carries_the_match(self):
        line = check.problems({"a/real.ts": 1}, {})[0]
        self.assertNotIn("ts.net", line)
        self.assertIn("a/real.ts", line)

    def test_this_tree_is_within_its_baseline(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check.main([])
        self.assertEqual(code, 0, out.getvalue())


if __name__ == "__main__":
    unittest.main()
