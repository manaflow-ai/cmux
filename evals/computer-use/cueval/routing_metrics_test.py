import unittest

if __package__:
    from .routing_metrics import route_summary
else:  # Changed test files CI invokes this file directly.
    from routing_metrics import route_summary


def call(name, *, window=None, machine=None, unchanged=False, error=False, result="{}"):
    args = {} if window is None else {"window_id": window}
    if machine is not None:
        args["machine"] = machine
    return {"name": name, "args": args, "unchanged": unchanged,
            "is_error": error, "result_text": result}


class RoutingMetricsTests(unittest.TestCase):
    def test_switches_and_opaque_boundary(self):
        r = route_summary([
            call("mcp__cmux__browser_repl_eval"), call("cmux.cu_get_ui_tree", window="1"),
            call("cmux.browser_repl_eval"), call("cmux.cmux_exec"),
            call("cmux.cu_click", window="1"), call("other.browser_repl_eval"),
            call("cmux.browser_repl_open"), call("cmux-computer-use.click", window="1"),
        ])
        self.assertEqual(r["route_calls"], dict(browser=3, native=3, opaque=1, other=1))
        self.assertEqual(r["route_switches"], dict(browser_to_native=2, native_to_browser=1))

    def test_unchanged_pairs_require_same_explicit_window_and_machine(self):
        def shot(**kw):
            return call("cmux.cu_screenshot", **kw)
        r = route_summary([
            shot(window="1"), shot(window="1", unchanged=True),
            shot(window="2", unchanged=True), shot(window="2", machine="remote", unchanged=True),
            shot(window="2", machine="remote", unchanged=True),
            call("cmux.cu_click", window="2"), shot(window="2", machine="remote", unchanged=True),
            shot(window="2", machine="remote", error=True, unchanged=True),
            shot(window="2", machine="remote", unchanged=True),
            shot(window="2", machine="remote", result="", unchanged=True),
            shot(window="2", machine="remote", unchanged=True), shot(unchanged=True), shot(unchanged=True),
        ])
        self.assertEqual(r["adjacent_unchanged_native_reads"], 2)

    def test_distinct_qualified_servers_do_not_share_reads(self):
        r = route_summary([
            call("mcp__cmux__cu_screenshot", window="1"),
            call("cmux-computer-use.screenshot", window="1", unchanged=True),
            call("cua-driver.screenshot", window="1", unchanged=True),
            call("cua-driver.screenshot", window="1", unchanged=True),
        ])
        self.assertEqual(r["adjacent_unchanged_native_reads"], 1)

    def test_codex_normalized_server_names(self):
        r = route_summary([
            call("cmux.browser_repl_eval"), call("cmux_computer_use.screenshot", window="1"),
            call("cmux_computer_use.screenshot", window="1", unchanged=True),
            call("cmux.browser_repl_eval"), call("cua_driver.screenshot", window="1"),
            call("cua_driver.screenshot", window="1", unchanged=True),
            call("unrelated_driver.screenshot", window="1", unchanged=True),
        ])
        self.assertEqual(r["route_calls"], dict(browser=2, native=4, opaque=0, other=1))
        self.assertEqual(r["route_switches"], dict(browser_to_native=2, native_to_browser=1))
        self.assertEqual(r["adjacent_unchanged_native_reads"], 2)

    def test_empty(self):
        self.assertEqual(route_summary([]), {"route_calls": dict(browser=0, native=0, opaque=0, other=0),
                         "route_switches": dict(browser_to_native=0, native_to_browser=0),
                         "adjacent_unchanged_native_reads": 0})


if __name__ == "__main__":
    unittest.main()
