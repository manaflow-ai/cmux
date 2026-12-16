#!/usr/bin/env python3
"""Unit, end-to-end, and security-contract tests for scripts/cmux-next/pr_format_autofix.py."""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SCRIPT_DIR = ROOT / "scripts" / "cmux-next"
WORKFLOW = ROOT / ".github" / "workflows" / "pr-format-autofix.yml"
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import pr_format_autofix as pfa  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test Bot",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test Bot",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "GIT_CONFIG_NOSYSTEM": "1",
    }
    proc = subprocess.run(
        ["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", *args],
        capture_output=True,
        text=True,
        env=env,
        check=True,
    )
    return proc.stdout.strip()


class PathAllowlistAndVerifyPatchTests(unittest.TestCase):
    def test_allowlist_rules(self) -> None:
        self.assertTrue(pfa.is_allowed_path("cmux-tui/crates/acpmux/src/lib.rs"))
        self.assertTrue(pfa.is_allowed_path("Native/OptChat/src/main.rs"))
        self.assertTrue(pfa.is_allowed_path("webviews/src/App.tsx"))
        self.assertTrue(pfa.is_allowed_path("webviews/src/styles.css"))

        # Forbidden paths must never be formatted or patched.
        for bad in (
            ".github/workflows/ci.yml",
            "cmux-tui/Cargo.toml",
            "cmux-tui/Cargo.lock",
            "cmux-tui/rust-toolchain.toml",
            "cmux-tui/vendor/foo/src/lib.rs",
            "webviews/package.json",
            "webviews/bun.lock",
            "webviews/node_modules/pkg/index.js",
            "webviews/src/api.generated.ts",
            "scripts/cmux-next/foo.py",
            "../escape.rs",
        ):
            with self.subTest(path=bad):
                self.assertFalse(pfa.is_allowed_path(bad))

    def test_verify_patch_accepts_changed_allowed_file_and_refuses_violations(self) -> None:
        good_patch = (
            "diff --git a/cmux-tui/src/main.rs b/cmux-tui/src/main.rs\n"
            "index 1111111..2222222 100644\n"
            "--- a/cmux-tui/src/main.rs\n"
            "+++ b/cmux-tui/src/main.rs\n"
            "@@ -1 +1,3 @@\n"
            "-fn main(){}\n"
            "+fn main() {\n"
            "+}\n"
        )
        ok, errs, touched = pfa.verify_patch(good_patch, {"cmux-tui/src/main.rs"})
        self.assertTrue(ok, errs)
        self.assertEqual(touched, ["cmux-tui/src/main.rs"])

        # Unchanged file must be refused.
        ok2, errs2, _ = pfa.verify_patch(good_patch, {"cmux-tui/src/other.rs"})
        self.assertFalse(ok2)
        self.assertTrue(any("not changed by this PR" in e for e in errs2))

        # Mode change / symlink / forbidden workflow path must be refused.
        mode_patch = (
            "diff --git a/cmux-tui/src/main.rs b/cmux-tui/src/main.rs\n"
            "old mode 100644\nnew mode 100755\n"
        )
        ok3, errs3, _ = pfa.verify_patch(mode_patch, {"cmux-tui/src/main.rs"})
        self.assertFalse(ok3)
        self.assertTrue(any("forbidden git header" in e for e in errs3))

        wf_patch = (
            "diff --git a/.github/workflows/x.yml b/.github/workflows/x.yml\n"
            "index 111..222 100644\n--- a/.github/workflows/x.yml\n+++ b/.github/workflows/x.yml\n"
        )
        ok4, errs4, _ = pfa.verify_patch(wf_patch, {".github/workflows/x.yml"})
        self.assertFalse(ok4)
        self.assertTrue(any("allowlist" in e for e in errs4))

    def test_loop_prevention_trailer_detection(self) -> None:
        self.assertTrue(pfa.is_autofix_commit("style(autofix): format\n\nAutofix-Format-Run: https://example/run/1\n"))
        self.assertFalse(pfa.is_autofix_commit("feat: normal commit"))


class FormatChangedFilesEndToEndTests(unittest.TestCase):
    def test_formats_only_pr_changed_files_and_never_touches_untouched_files(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="pr-format-autofix-e2e-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        _git(tmp, "init", "-q")

        # Base has an untouched, badly formatted file + a clean file.
        files = {
            "cmux-tui/Cargo.toml": '[package]\nname = "demo"\nedition = "2021"\n',
            "cmux-tui/src/untouched.rs": "fn untouched(){let x=1;}\n",
            "cmux-tui/src/touched.rs": "fn main() {\n    let a = 1;\n}\n",
            "webviews/src/untouched.ts": "export const x=1\n",
            "webviews/src/touched.ts": "export const y = 1;\n",
        }
        for rel, content in files.items():
            p = tmp / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
        _git(tmp, "add", "-A")
        _git(tmp, "commit", "-q", "-m", "base")
        base_sha = _git(tmp, "rev-parse", "HEAD")

        # PR modifies only touched.rs and touched.ts (badly formatted).
        (tmp / "cmux-tui/src/touched.rs").write_text("fn main(){let a=2;}\n", encoding="utf-8")
        (tmp / "webviews/src/touched.ts").write_text("export const y=2\n", encoding="utf-8")
        _git(tmp, "add", "-A")
        _git(tmp, "commit", "-q", "-m", "pr head")
        head_sha = _git(tmp, "rev-parse", "HEAD")

        # Use a deterministic mock formatter for webviews + real rustfmt if present (or mock).
        mock_web = tmp / "mock_web_fmt.py"
        mock_web.write_text(
            "import sys\nfrom pathlib import Path\n"
            "for p in sys.argv[1:]:\n"
            "    s = Path(p).read_text()\n"
            "    Path(p).write_text(s.replace('y=2', 'y = 2;'))\n",
            encoding="utf-8",
        )
        res = pfa.format_changed_files(
            repo=tmp,
            base=base_sha,
            head=head_sha,
            pr_number=77,
            webviews_fmt_cmd=[sys.executable, str(mock_web)],
        )
        self.assertTrue(res["has_patch"])
        self.assertIn("webviews/src/touched.ts", res["formatted_files"])
        self.assertNotIn("webviews/src/untouched.ts", res["formatted_files"])
        self.assertNotIn("cmux-tui/src/untouched.rs", res["formatted_files"])
        if shutil.which("rustfmt"):
            self.assertIn("cmux-tui/src/touched.rs", res["formatted_files"])

        # Verify untouched files remain byte-for-byte identical.
        self.assertEqual((tmp / "cmux-tui/src/untouched.rs").read_text(), "fn untouched(){let x=1;}\n")
        self.assertEqual((tmp / "webviews/src/untouched.ts").read_text(), "export const x=1\n")

        # Verify verify_patch passes on the emitted patch.
        changed = set(pfa.git_changed_files(tmp, base_sha, head_sha))
        ok, errs, touched = pfa.verify_patch(res["patch"], changed)
        self.assertTrue(ok, errs)
        self.assertEqual(set(touched), set(res["formatted_files"]))

        # Verify Check Run payload contains fenced JSON and inline diff.
        payload = pfa.render_check_run(res)
        self.assertEqual(payload["name"], "pr-format-autofix")
        self.assertTrue(payload["output"]["title"].startswith("PATCH_READY —"))
        self.assertIn("```diff", payload["output"]["text"])
        m = re.search(r"```json\n(.*?)\n```", payload["output"]["summary"], re.S)
        self.assertIsNotNone(m)
        parsed = json.loads(m.group(1))
        self.assertEqual(parsed["schema_version"], "pr-format-autofix/v1")


class WorkflowSecurityContractTests(unittest.TestCase):
    def test_push_never_runs_on_pull_request_and_permissions_scoped(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        doc = yaml.safe_load(text)
        self.assertEqual(doc.get("permissions"), {})
        fmt_job = doc["jobs"]["format"]
        push_job = doc["jobs"]["push"]
        self.assertIn("timeout-minutes", fmt_job)
        self.assertIn("timeout-minutes", push_job)
        self.assertIn("github.event_name == 'workflow_dispatch'", push_job["if"])
        environment = workflow_jobs.environment_spec(push_job)
        self.assertEqual(environment["name"], "cmux-pr-autofix")
        self.assertFalse(environment["deployment"])
        self.assertNotIn("issues/${{", text)
        self.assertNotIn("pr comment", text)


if __name__ == "__main__":
    unittest.main()
