"""post-update-hitches' timeout diagnostics (hq#11994): which replies take them and how the main-thread stack is read."""
import ast
import json
import os
from pathlib import Path
import pwd
import re
import socket
import stat
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

SAMPLE = """\
Call graph:
    2345 Thread_123456   DispatchQueue_1: com.apple.main-thread  (serial)
    + 2345 start  (in dyld) + 2840  [0x18a0]
    +   2345 main  (in cmux) + 12  [0x10]
    +     2000 -[NSApplication runModalForWindow:]  (in AppKit) + 1  [0x20]
    +     ! 2000 SPUInstallerDriver.wait  (in Sparkle) + 4  [0x30]
    +     ! : 2000 semaphore_wait_trap  (in libsystem_kernel.dylib) + 8  [0x40]
    +     345 baz  (in cmux) + 3  [0x50]
    2345 Thread_123457
    + 2345 other  (in x) + 1  [0x60]
"""


def helpers(names, assign_names=(), extra_ns=None):
    path = ROOT / "scripts/measure/post-update-hitches.py"
    tree = ast.parse(path.read_text())
    nodes = []
    found = set()
    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and node.name in names:
            nodes.append(node)
            found.add(node.name)
        elif isinstance(node, ast.ClassDef) and node.name in names:
            nodes.append(node)
            found.add(node.name)
        elif isinstance(node, ast.Assign):
            targets = [t.id for t in node.targets if isinstance(t, ast.Name)]
            if any(t in assign_names for t in targets):
                nodes.append(node)
                found.update(t for t in targets if t in assign_names)
    want = set(names) | set(assign_names)
    if found != want:
        raise AssertionError(f"missing helpers in {path}: {sorted(want - found)}")
    namespace = {"json": json, "os": os, "pwd": pwd, "re": re, "stat": stat, "subprocess": subprocess, "Path": Path}
    if extra_ns:
        namespace.update(extra_ns)
    exec(compile(ast.Module(body=nodes, type_ignores=[]), str(path), "exec"), namespace)
    return namespace


class DiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.api = helpers(["unanswered", "main_thread_stack"])

    def test_unanswered_replies(self):
        unanswered = self.api["unanswered"]
        self.assertTrue(unanswered({"error": "timed out"}))
        self.assertTrue(unanswered({"error": {"code": "not_run", "message": "deadline"}}))
        self.assertFalse(unanswered({"error": "[Errno 61] Connection refused"}))
        self.assertFalse(unanswered({"build": "1"}))
        self.assertFalse(unanswered(None))

    def test_main_thread_heaviest_path(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "sample.txt"
            path.write_text(SAMPLE)
            stack = self.api["main_thread_stack"](path)
        self.assertEqual(stack, ["start", "main", "-[NSApplication runModalForWindow:]", "SPUInstallerDriver.wait",
                                 "semaphore_wait_trap"])

    def test_round_line_with_skipped_scroll(self):
        # The run before this fix (cmux9s, 2026-11-16) died in round_line: KeyError 'reply_ms' on a scroll row.
        api = helpers(["pct", "round_line", "interaction_summary"])
        row = {"label": "round0", "at_s": 5.0, "switch": [{"shown_ms": 12.0, "reply_ms": 3.0}],
               "scroll": [{"skipped": "no scroller, window or workspace"}], "newtab": [{"reply_ms": 4.0}],
               "type": [{"ran_ms": 9.0}]}
        self.assertIn("scroll post None/None", api["round_line"](row))
        row["scroll"] = [{"verb": "wheel-up", "post_ms": 130.0, "error": None}]
        self.assertIn("scroll post 130.0/130.0", api["round_line"](row))
        self.assertEqual(api["interaction_summary"]([row])["scroll"][0]["max"], 130.0)

    def test_missing_sample(self):
        self.assertEqual(self.api["main_thread_stack"](Path("/nonexistent/sample.txt")), [])



class IsolationExclusionTests(unittest.TestCase):
    NIGHTLY = "/Applications/cmux NIGHTLY.app"
    EPHEMERAL = "/var/tmp/cmux-puh-old/cmux NIGHTLY.app"

    def setUp(self):
        self.api = helpers(
            [
                "CannotRun",
                "bundle_of",
                "under",
                "is_socket",
                "_has_cmd_prefix",
                "_flag_value",
                "_normalize_socket_path",
                "is_non_gui_bundled_cli",
                "is_fleet_nightly_cu_daemon",
                "is_fleet_nightly_cloud_plugin",
                "account_home_dir",
                "is_fleet_acpmux_launch_agent",
                "is_fleet_acpmux_pipe_host",
                "is_non_interfering_bundled_daemon",
                "_fleet_cu_daemon_sockets",
                "_is_fleet_cu_daemon_socket",
                "other_copies",
                "preflight",
            ],
            assign_names=(
                "_BUNDLE_RE",
                "BUNDLE_ID",
                "NIGHTLY_BUNDLE_ID",
                "CANONICAL_NIGHTLY_APP",
                "NON_GUI_BUNDLED_CLI_PREFIXES",
                "CANONICAL_ACPMUX_PIPE_HOST_SOCKETS",
            ),
        )
        self.api["account_home_dir"] = lambda: "/Users/example"

    def test_non_gui_cli_and_fleet_daemons_excluded_from_other_copies(self):
        uid = os.getuid()
        rows = [
            (101, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/cmux host git-cache serve --listen 127.0.0.1:47380 --tenant mac"),
            (102, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/cmux inference gateway --api https://example.com"),
            (103, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/cmux machine broker-forward peer-a"),
            (104, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/acpmux machine broker-forward peer-b"),
            (105, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/cmux --headless --session cmux-app-nightly --socket /var/folders/x/T/cmux-tui-{uid}/cmux-app-nightly.sock"),
            (106, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/cmux-tui --headless --session=cmux-app-nightly"),
            (111, 105, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/cmux-cloud-plugin"),
            (107, 1, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/acpmux daemon run"),
            (108, 107, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe-host-dial.sock"),
            (109, 107, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe-host.sock"),
            (110, 107, uid, 0.1, 1000, f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe-host-broker.sock"),
        ]
        self.api["bundle_id_of"] = lambda b: self.api["NIGHTLY_BUNDLE_ID"] if b.endswith("cmux NIGHTLY.app") else None
        copies = self.api["other_copies"](self.api["NIGHTLY_BUNDLE_ID"], Path("/var/tmp/puh-current"), rows=rows)
        self.assertEqual(copies, [])

    def test_interfering_gui_and_stray_daemons_still_flagged(self):
        uid = os.getuid()
        self.api["bundle_id_of"] = lambda b: self.api["NIGHTLY_BUNDLE_ID"] if b.endswith("cmux NIGHTLY.app") else None
        interfering = [
            f"{self.NIGHTLY}/Contents/MacOS/cmux",
            f"{self.NIGHTLY}/Contents/Frameworks/cmux Helper.app/Contents/MacOS/cmux Helper",
            f"{self.NIGHTLY}/Contents/Resources/bin/cmux --session cmux-app-nightly",
            f"{self.NIGHTLY}/Contents/Resources/bin/cmux --headless --session cmux-app-cmux-next",
            f"{self.NIGHTLY}/Contents/Resources/bin/cmux-tui --headless --session cmux-chief-abc",
            f"{self.EPHEMERAL}/Contents/Resources/bin/cmux --headless --session cmux-app-nightly",
            f"{self.EPHEMERAL}/Contents/Resources/bin/cmux-cloud-plugin",
            f"{self.NIGHTLY}/Contents/Resources/bin/cmux-cloud-plugin --extra",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux daemon run --ready-fd 12",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux daemon run --take-over",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __agent-host",
            f"{self.EPHEMERAL}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe-host-dial.sock",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /tmp/cmux-puh-123/h/.acpmux/pipe-host-dial.sock",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /var/folders/aa/bb/T/h/.acpmux/pipe-host-dial.sock",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/other/.acpmux/pipe-host-dial.sock",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/builds/dev/pipe-host-dial.sock",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe.sock",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe-host-dial.sock --extra",
            f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host",
            f"{self.EPHEMERAL}/Contents/Resources/bin/acpmux daemon run",
        ]
        for idx, cmd in enumerate(interfering, start=200):
            with self.subTest(cmd=cmd):
                rows = [(idx, 1, uid, 0.1, 1000, cmd)]
                copies = self.api["other_copies"](self.api["NIGHTLY_BUNDLE_ID"], Path("/var/tmp/puh-current"), rows=rows)
                self.assertEqual(len(copies), 1, f"expected {cmd} to be flagged")

    def test_preflight_allows_live_fleet_cu_remembered_socket_and_rejects_stale_or_scoped(self):
        uid = os.getuid()
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="puh-iso-") as tmpdir:
            tui = Path(tmpdir) / f"cmux-tui-{uid}"
            tui.mkdir(parents=True)
            cu_sock = tui / "cmux-app-nightly.sock"
            scoped_dir = Path(tmpdir) / f"cmux-tui-{uid}-deadbeef"
            scoped_dir.mkdir(parents=True)
            scoped_sock = scoped_dir / "cmux-app-nightly.sock"
            srv1 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                srv1.bind(str(cu_sock))
                srv2.bind(str(scoped_sock))

                class FakeSubprocess:
                    def __init__(self, stdout):
                        self.stdout = stdout

                    def run(self, *_a, **_kw):
                        return type("R", (), {"stdout": self.stdout})()

                self.api["bundle_id_of"] = lambda b: self.api["NIGHTLY_BUNDLE_ID"] if b.endswith("cmux NIGHTLY.app") else None
                self.api["account_temp_dir"] = lambda: tmpdir

                cu_row = (
                    301, 1, uid, 0.1, 1000,
                    f"{self.NIGHTLY}/Contents/Resources/bin/cmux --headless --session cmux-app-nightly --socket /private{cu_sock}",
                )
                pipe_host_row = (
                    302, 1, uid, 0.1, 1000,
                    f"{self.NIGHTLY}/Contents/Resources/bin/acpmux __pipe-host /Users/example/.acpmux/pipe-host-dial.sock",
                )
                cloud_plugin_row = (
                    303, 301, uid, 0.1, 1000,
                    f"{self.NIGHTLY}/Contents/Resources/bin/cmux-cloud-plugin",
                )
                self.api["ps_rows"] = lambda: [cu_row, pipe_host_row, cloud_plugin_row]
                self.api["subprocess"] = FakeSubprocess(f'"cmuxNext.daemonSocket.default" = "{cu_sock}";')
                # Live fleet CU daemon + canonical acpmux __pipe-host + remembered unscoped socket -> preflight passes.
                self.api["preflight"](self.api["NIGHTLY_BUNDLE_ID"], Path(tmpdir) / "run")

                # No fleet CU daemon running -> remembered socket fails preflight.
                self.api["ps_rows"] = lambda: []
                with self.assertRaises(self.api["CannotRun"]):
                    self.api["preflight"](self.api["NIGHTLY_BUNDLE_ID"], Path(tmpdir) / "run")

                # Scoped remembered socket still fails preflight even when fleet CU daemon runs.
                self.api["ps_rows"] = lambda: [cu_row]
                self.api["subprocess"] = FakeSubprocess(f'"cmuxNext.daemonSocket.scoped" = "{scoped_sock}";')
                with self.assertRaises(self.api["CannotRun"]):
                    self.api["preflight"](self.api["NIGHTLY_BUNDLE_ID"], Path(tmpdir) / "run")
            finally:
                srv1.close()
                srv2.close()

if __name__ == "__main__":
    unittest.main()
