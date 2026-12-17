#!/usr/bin/env python3
"""Every published cmux-tui manifest carries acpmux for the Linux musl targets.

cmux Cloud machines install acpmux beside the daemon from the cmux-tui manifest
(web/services/vms/drivers/cmuxTuiDaemon.ts, cloud-subagents-DESIGN.md B9), and
the devbox bake refuses a manifest without it (requireCmuxTuiAcpmux). The
commit-addressed manifest and the rolling latest/ manifest are therefore
verified to list acpmux, so a publish that drops it fails in CI instead of in
the next image bake.

The same checks require the agent screen detector for every macOS and Linux
musl target: the app, npm and the deferred install put it beside the daemon
(cmux-tui spec/plugins.md, "Bundled default"), so a publish without it fails.
They also require the slim terminal host for both Linux musl targets: a Linux
daemon runs every terminal host from cmux-tui-host beside its own executable
(cmux-tui-platform host_exe/linux.rs, CMUX-571), and npm and PyPI ship it.
"""
from __future__ import annotations

import importlib.util
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
VERIFY_SCRIPT = ROOT / "cmux-tui/scripts/verify_published_manifest.py"
ACPMUX = ("cmux-tui-acpmux-x86_64-unknown-linux-musl", "cmux-tui-acpmux-aarch64-unknown-linux-musl")
SCREEN_DETECTOR = tuple(
    f"cmux-tui-agent-screen-detection-{target}"
    for target in ("aarch64-apple-darwin", "x86_64-apple-darwin", "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
)
LINUX_TERMINAL_HOST = ("cmux-tui-host-x86_64-unknown-linux-musl", "cmux-tui-host-aarch64-unknown-linux-musl")
# The RC publish (#80541) names its manifests through manifest_file, which is
# manifest.json unless the step's MANIFEST_FILENAME says otherwise; a check of
# "$manifest_file" is the same check of manifest.json (MANIFEST_DEFAULT pins it).
MANIFEST_NAME = r'(?:manifest\.json|\$manifest_file)'
MANIFEST_DEFAULT = 'manifest_file="${MANIFEST_FILENAME:-manifest.json}"'
UNIX_TUI_MANIFEST = re.compile(
    rf'--manifest-file "?assets/cmux-tui/{MANIFEST_NAME}|--manifest-url "https://files\.cmux\.com/cmux-tui/(?:\$GITHUB_SHA|latest)/{MANIFEST_NAME}'
)
MANIFEST_URL = re.compile(rf'--manifest-url "https://files\.cmux\.com/cmux-tui/(\$GITHUB_SHA|latest)/{MANIFEST_NAME}[^"]*"')


def manifest_json(text: str) -> str:
    """A run that names its manifest "$manifest_file" must default it to manifest.json; read it as that."""
    if "$manifest_file" not in text:
        return text
    assert MANIFEST_DEFAULT in text, "a run names $manifest_file without defaulting it to manifest.json"
    return text.replace("$manifest_file", "manifest.json")


def verify_calls() -> dict[str, str]:
    step = WORKFLOW.read_text(encoding="utf-8")
    step = step[step.index("- name: Verify published Unix manifests"):]
    step = step[: step.index("\n      - name:", 1) if "\n      - name:" in step[1:] else len(step)]
    calls: dict[str, str] = {}
    lines = step.splitlines()
    for i, line in enumerate(lines):
        match = MANIFEST_URL.search(line)
        if not match:
            continue
        body = [line]
        while body[-1].rstrip().endswith("\\") and i + len(body) < len(lines):
            body.append(lines[i + len(body)])
        calls[match.group(1)] = "\n".join(body)
    return calls


class LatestAcpmux(unittest.TestCase):
    def test_commit_and_latest_manifests_require_linux_acpmux(self) -> None:
        calls = verify_calls()
        self.assertEqual(set(calls), {"$GITHUB_SHA", "latest"}, "verify step lost a cmux-tui manifest check")
        for prefix, body in calls.items():
            for artifact in ACPMUX:
                with self.subTest(manifest=prefix, artifact=artifact):
                    self.assertIn(f"--require-artifact {artifact}", body)

    def test_every_unix_manifest_check_requires_the_screen_detector(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8").replace("\\\n", " ")
        checks = [c for c in text.split("verify_published_manifest.py")[1:] if UNIX_TUI_MANIFEST.search(c.split("\n", 1)[0])]
        self.assertGreaterEqual(len(checks), 5, "a cmux-tui Unix manifest check went missing")
        for check in checks:
            line = check.split("\n", 1)[0]
            for artifact in SCREEN_DETECTOR:
                with self.subTest(check=UNIX_TUI_MANIFEST.search(line).group(0), artifact=artifact):
                    self.assertIn(f"--require-artifact {artifact}", line)

    def test_every_unix_manifest_check_requires_the_linux_terminal_host(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8").replace("\\\n", " ")
        checks = [c for c in text.split("verify_published_manifest.py")[1:] if UNIX_TUI_MANIFEST.search(c.split("\n", 1)[0])]
        self.assertGreaterEqual(len(checks), 5, "a cmux-tui Unix manifest check went missing")
        for check in checks:
            line = check.split("\n", 1)[0]
            for artifact in LINUX_TERMINAL_HOST:
                with self.subTest(check=UNIX_TUI_MANIFEST.search(line).group(0), artifact=artifact):
                    self.assertIn(f"--require-artifact {artifact}", line)

    def test_a_manifest_without_acpmux_fails_the_check(self) -> None:
        spec = importlib.util.spec_from_file_location("verify_published_manifest", VERIFY_SCRIPT)
        assert spec is not None and spec.loader is not None
        verify = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(verify)
        commit = "2d6f4b2c598b85f15b493925f2273088c1b1a1d4"
        # The live latest/manifest.json shape on 2026-10-20: daemon and hook, no acpmux.
        latest = {"commit": commit, "binaries": {
            "cmux-tui-x86_64-unknown-linux-musl": "e" * 64,
            "cmux-tui-hook-x86_64-unknown-linux-musl": "4" * 64,
        }}
        with self.assertRaises(verify.ManifestError):
            verify._validate_manifest(latest, source="latest", expected_commit=commit, required_artifacts=ACPMUX)
        latest["binaries"].update({name: "a" * 64 for name in ACPMUX})
        verify._validate_manifest(latest, source="latest", expected_commit=commit, required_artifacts=ACPMUX)

    def test_the_pre_latest_check_runs_only_where_latest_is_published(self) -> None:
        # Off main the post-publish check covers the same immutable manifests,
        # so the pre-latest one only added 75 s to every feat-cmux-next publish.
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        steps = {s.get("name"): s for s in jobs["publish"]["steps"]}
        before = steps["Verify immutable Unix manifests before latest publish"]
        self.assertEqual(before.get("if"), steps["Publish rolling latest artifacts"].get("if"))
        after = steps["Verify published Unix manifests"]
        # The first pass's read-back runs in verify-publish, beside the tree;
        # the Windows pass (publish-windows, the same steps) keeps it.
        self.assertEqual(after.get("if"), "env.CMUX_TUI_PUBLISH_PASS != 'unix'")
        beside = {s.get("name"): s for s in jobs["verify-publish"]["steps"]}["Verify published Unix manifests"]
        self.assertEqual(beside["run"], after["run"])
        self.assertNotIn("if", beside)
        # DARWIN_ONLY_VARIANT (RFD 0275): verify-publish reads the variant from tree-preflight too.
        self.assertEqual(jobs["verify-publish"]["needs"], ["publish", "tree-preflight"])

        def calls(run: str) -> dict[str, set[str]]:
            found: dict[str, set[str]] = {}
            for call in manifest_json(run).replace("\\\n", " ").split("verify_published_manifest.py")[1:]:
                url = re.search(r'--manifest-url "([^"?]+)', call).group(1)
                found[url] = set(re.findall(r"--(?:require|forbid)-artifact \S+|--require-provenance|--machine-manifest", call))
            return found

        before_calls, after_calls = calls(before["run"]), calls(after["run"])
        self.assertTrue(before_calls)
        for url, checks in before_calls.items():
            with self.subTest(manifest=url):
                self.assertIn(url, after_calls)
                self.assertLessEqual(checks, after_calls[url])

    def test_the_first_pass_checks_its_kept_copy_as_the_read_back_does(self) -> None:
        # publish-tree no longer waits for the read-back through files.cmux.com,
        # so publish itself checks each commit manifest it published or kept,
        # with every check the read-back makes, against the bytes it holds.
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        steps = jobs["publish"]["steps"]
        names = [s.get("name") for s in steps]
        kept = steps[names.index("Verify the kept Unix manifests")]
        self.assertEqual(kept.get("if"), "env.CMUX_TUI_PUBLISH_PASS == 'unix'")
        self.assertGreater(names.index("Verify the kept Unix manifests"), names.index("Upload to R2"))
        self.assertNotIn("continue-on-error", kept)

        def calls(run: str, source: str) -> dict[str, set[str]]:
            found: dict[str, set[str]] = {}
            for call in run.replace("\\\n", " ").split("verify_published_manifest.py")[1:]:
                match = re.search(rf'--{source} "?([^"\s?]+)', call)
                if not match:
                    continue
                prefix = match.group(1).split("/")[-2] if source == "manifest-url" else match.group(1).split("/")[-2]
                found[prefix] = set(re.findall(r"--(?:require|forbid)-artifact \S+|--require-provenance|--machine-manifest", call))
            return found

        read_back = {k: v for k, v in calls(steps[names.index("Verify published Unix manifests")]["run"], "manifest-url").items()
                     if k == "$GITHUB_SHA"}
        self.assertTrue(read_back)
        local = calls(kept["run"], "manifest-file")
        self.assertEqual(set(local), {"cmux-tui", "cmux-relay", "chatmux-relay"})
        sha_calls = [c for c in steps[names.index("Verify published Unix manifests")]["run"].replace("\\\n", " ").split("verify_published_manifest.py")[1:]
                     if '/$GITHUB_SHA/manifest.json' in c]
        for call in sha_calls:
            prefix = re.search(r'files\.cmux\.com/([a-z-]+)/\$GITHUB_SHA/manifest\.json', call).group(1)
            if prefix == "cmux-tui-windows":
                continue
            checks = set(re.findall(r"--(?:require|forbid)-artifact \S+|--require-provenance|--machine-manifest", call))
            with self.subTest(prefix=prefix):
                self.assertLessEqual(checks, local[prefix])
                self.assertIn(f"--artifact-directory assets/{prefix}", kept["run"].replace("\\\n", " "))


if __name__ == "__main__":
    unittest.main()
