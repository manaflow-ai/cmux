#!/usr/bin/env python3
"""bench_memory.acpmux_cli_env: the bundled acpmux CLI gets the app daemon's ACPMUX_SOCKET together with the
ACPMUX_HOME that daemon runs in (its own environment), never the socket alone, which acpmux refuses beside HOME's own
home (cmux19 step 1e1bb17a129d, 2026-11-28; tab_switch_frames got the same pairing in #64426).
Run: python3 -I scripts/cmux-next/tests/test_bench_memory_acpmux_home.py"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import bench_memory as bm  # noqa: E402

HOME = "/Users/cmux/Library/Application Support/cmux-build-worker/work/steps/1e1bb17a/h/.acpmux/builds/com.x"
SOCK = "/tmp/acpmux-501/97fbc03cbe6d9760.sock"
DAEMON = ("/tmp/A.app/Contents/Resources/bin/acpmux daemon run --x HOME=/Users/cmux/h "
          f"ACPMUX_HOME={HOME} ACPMUX_SOCKET={SOCK} PATH=/usr/bin:/bin")


class EnvWords(unittest.TestCase):
    def test_reads_a_home_with_a_space(self):
        self.assertEqual(bm.acpmux_env_words(DAEMON), {"ACPMUX_HOME": HOME, "ACPMUX_SOCKET": SOCK})

    def test_last_value_is_the_environment_one(self):
        out = "x --note ACPMUX_HOME=/argv HOME=/h ACPMUX_HOME=/env"
        self.assertEqual(bm.acpmux_env_words(out), {"ACPMUX_HOME": "/env"})

    def test_absent(self):
        self.assertEqual(bm.acpmux_env_words("/bin/zsh HOME=/h"), {})


class DaemonHome(unittest.TestCase):
    ROWS = [(10, 1, "/bin/zsh"), (11, 1, "/tmp/Other.app/Contents/Resources/bin/acpmux daemon run"),
            (12, 1, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run")]
    ENVS = {11: "acpmux daemon run HOME=/o ACPMUX_HOME=/o/.acpmux ACPMUX_SOCKET=/o/.acpmux/acpmux.sock",
            12: DAEMON}

    def home(self, socket_path):
        return bm.acpmux_daemon_home(socket_path, rows=self.ROWS, read_env=self.ENVS.get)

    def test_the_daemon_serving_the_socket(self):
        self.assertEqual(self.home(SOCK), HOME)
        self.assertEqual(self.home("/o/.acpmux/acpmux.sock"), "/o/.acpmux")

    def test_none_when_no_daemon_serves_it(self):
        self.assertIsNone(self.home("/tmp/acpmux-501/0000000000000000.sock"))
        self.assertIsNone(self.home(None))

    def test_cli_env_pairs_socket_and_home(self):
        env = bm.acpmux_cli_env(SOCK, {"HOME": "/step/home"}, home=HOME)
        self.assertEqual(env, {"HOME": "/step/home", "ACPMUX_SOCKET": SOCK, "ACPMUX_HOME": HOME})


class DaemonSocketForHome(unittest.TestCase):
    ROWS = [(10, 1, "/tmp/A.app/Contents/Resources/bin/optchat-chief host"),
            (11, 10, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run"),
            (12, 1, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run --ready-fd 3")]
    ENVS = {11: "acpmux daemon run HOME=/h ACPMUX_HOME=/chief/acpmux ACPMUX_SOCKET=/chief/acpmux/acpmux.sock",
            12: DAEMON}

    def test_the_socket_of_the_daemon_in_that_home(self):
        self.assertEqual(bm.daemon_socket_for_home(HOME, rows=self.ROWS, read_env=self.ENVS.get), SOCK)

    def test_another_daemon_in_the_bundle_is_not_it(self):
        self.assertEqual(bm.daemon_socket_for_home("/chief/acpmux", rows=self.ROWS, read_env=self.ENVS.get),
                         "/chief/acpmux/acpmux.sock")

    def test_none_without_a_home_or_a_daemon_in_it(self):
        self.assertIsNone(bm.daemon_socket_for_home(None, rows=self.ROWS, read_env=self.ENVS.get))
        self.assertIsNone(bm.daemon_socket_for_home("/elsewhere", rows=self.ROWS, read_env=self.ENVS.get))


class BundleDaemonSockets(unittest.TestCase):
    # Step 842906877aee (graceful-swap-fleet, 2026-11-30): the app's daemon (ppid the app) and an orphan of an earlier
    # run (ppid 1), both in the bundle; the app ran with a scratch HOME, so ~/.acpmux/builds/<id> held only a stale log.
    ROWS = [(67431, 1, "/tmp/A.app/Contents/MacOS/cmux"),
            (67540, 1, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run"),
            (67447, 67431, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run --ready-fd 3 --listen 127.0.0.1:0"),
            (70000, 1, "/tmp/Other.app/Contents/Resources/bin/acpmux daemon run")]
    ENVS = {67540: "acpmux daemon run HOME=/old ACPMUX_HOME=/old/.acpmux ACPMUX_SOCKET=/old/.acpmux/acpmux.sock",
            67447: DAEMON,
            70000: "acpmux daemon run HOME=/o ACPMUX_HOME=/o/.acpmux ACPMUX_SOCKET=/o/.acpmux/acpmux.sock"}

    def test_the_apps_daemon_first_then_the_orphan_never_another_bundle(self):
        self.assertEqual(bm.bundle_daemon_sockets("/tmp/A.app", rows=self.ROWS, read_env=self.ENVS.get),
                         [SOCK, "/old/.acpmux/acpmux.sock"])

    def test_the_apps_daemon_before_chiefs_live_one(self):
        # Step 5da3bd7b1d70 (memory-agents, 2026-12-03): Chief's daemon of the same bundle, a bare `daemon run` with a
        # live parent, came first in the process table; the CLI asked it for `acp new` and it had no bench-memory-fake
        # harness (agent.harness.add reaches the app's daemon only), so 1 of 10 chats opened.
        rows = [(22927, 1, "/tmp/A.app/Contents/MacOS/cmux"),
                (23146, 23005, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run"),
                (22948, 22927, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run --ready-fd 3 --person-key-fd 4 "
                               "--listen 127.0.0.1:0"),
                (67540, 1, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run")]
        envs = {23146: "acpmux daemon run ACPMUX_HOME=/c/chief/isolated/b/acpmux ACPMUX_SOCKET=/c/chief/acpmux.sock",
                22948: DAEMON, 67540: self.ENVS[67540]}
        self.assertEqual(bm.bundle_daemon_sockets("/tmp/A.app", rows=rows, read_env=envs.get),
                         [SOCK, "/c/chief/acpmux.sock", "/old/.acpmux/acpmux.sock"])

    def test_a_daemon_without_the_variable_or_with_the_mcp_socket_names_nothing(self):
        envs = {67540: "acpmux daemon run HOME=/h", 67447: "x ACPMUX_SOCKET=/h/acpmux.mcp.sock"}
        self.assertEqual(bm.bundle_daemon_sockets("/tmp/A.app", rows=self.ROWS, read_env=envs.get), [])

    def test_unreadable_env_is_skipped(self):
        def read_env(pid):
            raise OSError("gone")
        self.assertEqual(bm.bundle_daemon_sockets("/tmp/A.app", rows=self.ROWS, read_env=read_env), [])


class DaemonSocketPaths(unittest.TestCase):
    def test_the_mcp_socket_is_never_the_daemon_socket(self):
        # lsof listed the MCP endpoint first on a fleet Mac (step 3943dfe72a9f): the CLI got daemon_unreachable there.
        listed = "p123\nn/tmp/r/acpmux/acpmux.mcp.sock\nn/tmp/r/acpmux/acpmux.sock\nn/tmp/other.sock\nn->0x1\n"
        self.assertEqual(bm.daemon_socket_paths(listed), ["/tmp/r/acpmux/acpmux.sock"])
        self.assertEqual(bm.daemon_socket_paths("n/tmp/acpmux-501/2ff48f95b45c8872.sock\n"),
                         ["/tmp/acpmux-501/2ff48f95b45c8872.sock"])
        self.assertEqual(bm.daemon_socket_paths("n/tmp/r/acpmux/acpmux.mcp.sock\n"), [])

    def test_a_staged_bind_name_stands_for_the_socket_beside_it(self):
        # macOS lsof names the socket by its bind path `<dir>/.b<pid><n>/s`, renamed to acpmux.sock after (steps
        # 2502a61a, 79903677): the bench saw only that and gave up after 90 s.
        home = "/tmp/cbw-1/t/h/.acpmux"
        listed = f"p5563\nn{home}/.b15bb0/s\nn{home}/acpmux.mcp.sock\nn{home}/.b15bb0/s\nn->0x1\n"
        files = {home: ["acpmux.mcp.sock", "daemon.log", "acpmux.sock"]}
        self.assertEqual(bm.daemon_socket_paths(listed, listdir=lambda d: files.get(d, [])), [f"{home}/acpmux.sock"])
        short = "/tmp/acpmux-501"
        self.assertEqual(bm.daemon_socket_paths(f"n{short}/.b1a0/s\n", listdir=lambda d: ["2ff48f95b45c8872.sock"]),
                         [f"{short}/2ff48f95b45c8872.sock"])
        self.assertEqual(bm.daemon_socket_paths(f"n{home}/.b15bb0/s\n", listdir=lambda d: []), [])
        self.assertEqual(bm.daemon_socket_paths("n/tmp/x/.b15bb0/s\n", listdir=lambda d: ["a.sock"]), [])


class HarnessFallback(unittest.TestCase):
    # Step 398a06921f80 (memory-agents, 2026-12-04, after #73877): every `acp new` was still refused
    # `unknown harness "bench-memory-fake"`. The app's `--ready-fd` daemon named no ACPMUX_SOCKET in its environment, so
    # bundle_daemon_sockets returned Chief's alone; the app's socket is found by lsof and tried on that refusal.
    ROWS = [(28507, 1, "/tmp/A.app/Contents/MacOS/cmux"),
            (28912, 28800, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run"),
            (28613, 28507, "/tmp/A.app/Contents/Resources/bin/acpmux daemon run --ready-fd 3 --listen 127.0.0.1:0")]
    ENVS = {28912: "acpmux daemon run ACPMUX_HOME=/c/chief/acpmux ACPMUX_SOCKET=/c/chief/acpmux.sock",
            28613: "acpmux daemon run HOME=/h"}
    LSOF = {28912: "p28912\nn/c/chief/acpmux.sock\n", 28613: "p28613\nn/h/.acpmux/builds/b/acpmux.sock\nn/h/.acpmux/builds/b/acpmux.mcp.sock\n"}

    def test_candidates_add_the_sockets_lsof_shows(self):
        self.assertEqual(bm.bundle_daemon_socket_candidates("/tmp/A.app", rows=self.ROWS, read_env=self.ENVS.get,
                                                            lsof=self.LSOF.get),
                         ["/c/chief/acpmux.sock", "/h/.acpmux/builds/b/acpmux.sock"])

    def test_the_first_other_daemon_that_knows_the_harness_wins(self):
        tried = []

        def try_new(sock):
            tried.append(sock)
            return "s1" if sock == "/h/.acpmux/builds/b/acpmux.sock" else None
        session, env = bm.first_daemon_with_harness(["/c/chief/acpmux.sock", "/x.sock", "/h/.acpmux/builds/b/acpmux.sock"],
                                                    "/c/chief/acpmux.sock", try_new, lambda s: {"ACPMUX_SOCKET": s})
        self.assertEqual((session, env), ("s1", {"ACPMUX_SOCKET": "/h/.acpmux/builds/b/acpmux.sock"}))
        self.assertEqual(tried, ["/x.sock", "/h/.acpmux/builds/b/acpmux.sock"])

    def test_none_when_no_daemon_knows_it(self):
        self.assertEqual(bm.first_daemon_with_harness(["/a.sock"], "/a.sock", lambda s: "x", dict), (None, None))
        self.assertEqual(bm.first_daemon_with_harness(["/b.sock"], "/a.sock", lambda s: None, dict), (None, None))


if __name__ == "__main__":
    unittest.main()
