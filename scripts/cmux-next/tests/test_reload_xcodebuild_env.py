#!/usr/bin/env python3
"""Regression tests for scripts/lib/xcodebuild_env.py and scripts/reload.sh's xcodebuild env scrub."""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
MODULE_PATH = ROOT / "scripts" / "lib" / "xcodebuild_env.py"
RELOAD_SH = ROOT / "scripts" / "reload.sh"

_spec = importlib.util.spec_from_file_location("xcodebuild_env", MODULE_PATH)
xcodebuild_env = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(xcodebuild_env)


class XcodebuildEnvScrubTests(unittest.TestCase):
    def test_strips_volatile_agent_terminal_ssh_branch_and_reload_vars(self):
        env = {
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            "HOME": "/Users/dev",
            "USER": "dev",
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            "ANTIGRAVITY_SOURCE_METADATA": '{"stepIndex":104,"toolCall":{"id":"call_1"}}',
            "ANTIGRAVITY_AGENT": "1",
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
            "ACPMUX_SESSION_ID": "01a296a5-c878-74c0-b462-a1a6b12d2c7b",
            "ACPMUX_SESSION_TOKEN": "secret-token",
            "ACPMUX_HOST_NONCE": "nonce-123",
            "CLAUDE_CODE_DISABLE_AGENT_PROGRESS_SUMMARIES": "1",
            "CLAUDECODE": "1",
            "CC_AGENT_SUMMARY_MODE": "off",
            "CODEX_THREAD_ID": "t-1",
            "CURSOR_TRACE_ID": "c-1",
            "ANTHROPIC_API_KEY": "sk-ant-test",
            "OPENAI_API_KEY": "sk-openai-test",
            "GEMINI_API_KEY": "gk-test",
            "LC_CMUX_AGENT": "gemini:session-1@host",
            "CMUX_AGENT_SESSION": "sess-1",
            "CMUX_AGENT_SESSION_ID": "sess-1",
            "CMUX_AGENT_HARNESS": "gemini",
            "CMUX_SURFACE_ID": "surface-1",
            "CMUX_TAB_ID": "tab-1",
            "CMUX_WORKSPACE_ID": "ws-1",
            "CMUX_PANEL_ID": "panel-1",
            "CMUX_SOCKET": "/tmp/cmux.sock",
            "CMUX_SOCKET_PATH": "/tmp/cmux-debug-a.sock",
            "CMUX_SOCKET_PASSWORD": "pw",
            "CMUXD_UNIX_PATH": "/tmp/cmuxd.sock",
            "CMUX_BROWSER_HOST_SOCKET": "/tmp/bh.sock",
            "CMUX_BUNDLED_CLI_PATH": "/Applications/cmux.app/Contents/Resources/bin/cmux",
            "CMUX_BUNDLE_ID": "com.cmuxterm.app.debug.a",
            "CMUX_DEBUG_LOG": "/tmp/debug.log",
            "CMUX_TAG": "tag-a",
            "CMUX_EGRESS": "enforce",
            "CMUX_NEXT_SETTINGS_BUILD_DEFAULTS": '{"updates.automatic":"idle"}',
            "CMUX_LOCAL_BUILD_GUARD_ACTIVE": "1",
            "SSH_CONNECTION": "10.0.0.1 54321 10.0.0.2 22",
            "SSH_CLIENT": "10.0.0.1 54321 22",
            "SSH_TTY": "/dev/ttys004",
            "TERM_SESSION_ID": "w0t0p0:ABC",
            "ITERM_SESSION_ID": "w0t1p0:XYZ",
            "TMUX": "/tmp/tmux-501/default,123,0",
            "TMUX_PANE": "%4",
            "SHLVL": "4",
            "OLDPWD": "/tmp/other",
            "_": "/usr/bin/python3",
            "CMUX_BUILD_BRANCH": "lane/feature-one",
            "CMUX_RELOAD_STARTED_AT": "1700000000",
            "CMUX_RELOAD_TAG_LOCK_OWNER": "12345",
            "CMUX_RELOAD_TAG_LOCK_WATCHER": "12346",
            "CMUX_RELOAD_NO_GLOBAL_CLI_LINKS": "1",
            "CMUX_XCODEBUILD_LOCK_CONCURRENCY": "8",
            "CMUX_LIVE_CODE_DERIVED_DATA": "/tmp/dd",
            "CMUX_LIVE_CODE_DEV_RELINK": "1",
            "CMUX_DERIVED_DATA": "/tmp/dd",
            "CMUX_DEV_BACKEND_MODE": "local",
            "CMUX_DEV_BACKEND_URL": "http://127.0.0.1:4000",
            "CMUX_CI_STEP_ID": "step-1",
            "CMUX_CI_STEP_KEY": "key-1",
        }
        cleaned = xcodebuild_env.scrub_xcodebuild_env(env)
        self.assertEqual(
            cleaned,
            {
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
                "HOME": "/Users/dev",
                "USER": "dev",
                "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            },
        )

    def test_preserves_all_build_critical_and_phase_variables(self):
        build_vars = {
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            "HOME": "/Users/dev",
            "USER": "dev",
            "TMPDIR": "/var/folders/x/T/",
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            "CMUX_NEXT_ACPMUX_BIN": "/tmp/acpmux",
            "CMUX_NEXT_TUI_BIN": "/tmp/cmux-tui",
            "CMUX_NEXT_TUI_MODE": "tree",
            "CMUX_NEXT_OPTCHAT_CHIEF_BIN": "/tmp/chief",
            "CMUX_NEXT_MOBILE_HOST_BIN": "/tmp/mobile",
            "CMUX_NEXT_SCREEN_HELPER_BIN": "/tmp/screen",
            "CMUX_NEXT_SKIP_CEF": "1",
            "CMUX_TUI_TREE_KEY": "abc123",
            "CMUX_TUI_TREE_STORE": "/tmp/store",
            "CMUX_LIVE_CODE_BUILD": "1",
            "CMUX_LIVE_CODE_INTERPOSABLE_LIST": "/tmp/interposable.txt",
            "CMUX_LINK_ORDER_PROBE": "1",
            "CMUX_SKIP_ZIG_BUILD": "1",
            "CMUX_GHOSTTYKIT_PREPROVISIONED": "1",
            "CMUX_SWIFTPM_TARGET_LINUX": "0",
            "CMUX_CI_PHASE_FILE": "/tmp/phase.json",
            "NX_JOB_ID": "job-42",
            "CMUX_FLEET_BUILD_TAG": "warm-slot-helper",
            "CMUX_ALLOW_LOW_SPACE_BUILD": "1",
            "CMUX_FAST_PATH_DEPTH": "1",
            "CARGO_TARGET_DIR": "/tmp/cargo-target",
            "CARGO_BUILD_JOBS": "6",
            "RUSTUP_HOME": "/Users/dev/.rustup",
            "LOOP_JOBS": "6",
            "CI": "true",
            "GITHUB_ACTIONS": "true",
            "HTTPS_PROXY": "http://proxy.internal:8080",
        }
        self.assertEqual(xcodebuild_env.scrub_xcodebuild_env(build_vars), build_vars)

    def test_two_sessions_branches_and_tool_calls_produce_identical_swiftpm_env(self):
        base = {
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/dev",
            "CMUX_NEXT_TUI_MODE": "tree",
            "LOOP_JOBS": "6",
        }
        run_a = {
            **base,
            "ANTIGRAVITY_SOURCE_METADATA": '{"stepIndex":1,"toolCall":{"id":"a"}}',
            "ACPMUX_SESSION_ID": "sess-a",
            "CMUX_SURFACE_ID": "surface-a",
            "CMUX_BUILD_BRANCH": "lane/branch-a",
            "SSH_CONNECTION": "10.0.0.1 11111 10.0.0.2 22",
            "SHLVL": "2",
        }
        run_b = {
            **base,
            "ANTIGRAVITY_SOURCE_METADATA": '{"stepIndex":99,"toolCall":{"id":"b"}}',
            "ACPMUX_SESSION_ID": "sess-b",
            "CMUX_SURFACE_ID": "surface-b",
            "CMUX_BUILD_BRANCH": "lane/branch-b",
            "SSH_CONNECTION": "10.0.0.1 22222 10.0.0.2 22",
            "SHLVL": "5",
        }
        self.assertEqual(
            xcodebuild_env.scrub_xcodebuild_env(run_a),
            xcodebuild_env.scrub_xcodebuild_env(run_b),
        )

    def test_keep_env_opt_out_preserves_named_vars_without_leaking_itself(self):
        env = {
            "PATH": "/usr/bin:/bin",
            "CMUX_BUILD_BRANCH": "lane/keep-me",
            "ACPMUX_SESSION_ID": "sess-keep",
            "CMUX_SURFACE_ID": "drop-me",
            "ANTIGRAVITY_AGENT": "drop-prefix",
            "CMUX_XCODEBUILD_KEEP_ENV": "  CMUX_BUILD_BRANCH   ACPMUX_SESSION_ID  ",
        }
        cleaned = xcodebuild_env.scrub_xcodebuild_env(env)
        self.assertEqual(cleaned.get("CMUX_BUILD_BRANCH"), "lane/keep-me")
        self.assertEqual(cleaned.get("ACPMUX_SESSION_ID"), "sess-keep")
        self.assertNotIn("CMUX_SURFACE_ID", cleaned)
        self.assertNotIn("ANTIGRAVITY_AGENT", cleaned)
        self.assertNotIn("CMUX_XCODEBUILD_KEEP_ENV", cleaned)
        # Whitespace-only or empty keep list keeps nothing extra and still strips itself
        empty = xcodebuild_env.scrub_xcodebuild_env({
            "PATH": "/usr/bin:/bin",
            "CMUX_BUILD_BRANCH": "drop",
            "CMUX_XCODEBUILD_KEEP_ENV": "   ",
        })
        self.assertEqual(empty, {"PATH": "/usr/bin:/bin"})

    def test_reload_sh_wires_xcodebuild_env_scrub_into_execvpe(self):
        text = RELOAD_SH.read_text(encoding="utf-8")
        self.assertIn("import xcodebuild_env", text)
        self.assertIn("xcodebuild_env.scrub_xcodebuild_env(os.environ)", text)
        self.assertIn("os.execvpe(command[0], command, clean_env)", text)
        marker = "set_xcodebuild_command\npython3 -c '"
        start = text.index(marker) + len(marker)
        end = text.index("\n' \"$XCODEBUILD_LOCK_DIR\"", start)
        snippet = text[start:end]
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "child_env.json"
            dump_cmd = [
                sys.executable,
                "-c",
                f"import json, os; open({str(out_file)!r}, 'w').write(json.dumps(dict(os.environ)))",
            ]
            caller_env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": tmp,
                "CMUX_NEXT_TUI_MODE": "tree",
                "CMUX_ALLOW_LOW_SPACE_BUILD": "1",
                "CMUX_FAST_PATH_DEPTH": "1",
                "CMUX_BUILD_BRANCH": "lane/branch-secret",
                "CMUX_TAG": "keep-tag",
                "CMUX_XCODEBUILD_KEEP_ENV": "CMUX_TAG",
                "ANTIGRAVITY_SOURCE_METADATA": '{"stepIndex":42}',
                "ACPMUX_SESSION_ID": "sess-xyz",
                "SSH_CONNECTION": "10.0.0.1 1234 10.0.0.2 22",
            }
            r = subprocess.run(
                [sys.executable, "-c", snippet, str(Path(tmp) / "locks"), "2", "10", str(ROOT / "scripts" / "lib"), *dump_cmd],
                env=caller_env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            child_env = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(child_env.get("CMUX_NEXT_TUI_MODE"), "tree")
            self.assertEqual(child_env.get("CMUX_ALLOW_LOW_SPACE_BUILD"), "1")
            self.assertEqual(child_env.get("CMUX_FAST_PATH_DEPTH"), "1")
            self.assertEqual(child_env.get("CMUX_TAG"), "keep-tag")
            for dropped in (
                "CMUX_BUILD_BRANCH",
                "ANTIGRAVITY_SOURCE_METADATA",
                "ACPMUX_SESSION_ID",
                "SSH_CONNECTION",
                "CMUX_XCODEBUILD_KEEP_ENV",
            ):
                self.assertNotIn(dropped, child_env)


if __name__ == "__main__":
    unittest.main()
