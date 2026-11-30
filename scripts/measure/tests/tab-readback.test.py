#!/usr/bin/env python3
"""tab-readback.py's accessibility read on stand-in CuaDriver answers.

cmuxs-Mac-mini-3 and cmux9s (steps 893be863, c0f77ceb, 11-29) stopped "rig: cua-driver read no accessibility
elements from the copy's windows" with the window on screen: CuaDriver answered tree_format markdown (a
tree_markdown string, elements_complete False after its 1000 ms default walk) and no element list, so a read of
structured elements found none. The checks: every get_window_state asks timeout_ms 8000 and the tree; tree_markdown
rows are read with their [N] as element_index and their quoted and parenthesised text as label; a structured
element is not read twice; a frameless Mango row is still found for the menu path.
Run: python3 -I scripts/measure/tests/tab-readback.test.py
"""
import importlib.util
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("tab_readback", HERE.parent / "tab-readback.py")
rb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rb)

# The shape steps 893be863 and c0f77ceb got (keys as raw_if_empty recorded them).
MARKDOWN = """- [0] AXWindow "cmux — Home" [actions=[raise]]
    - AXList (Messages)
      - AXStaticText "Chief" = "Welcome to cmux!" (Chief, Welcome to cmux!, 10:48 PM)
    - AXGroup (Sidebar)
      - [7] AXRadioButton (Mango, Leads) [id=cmux.sidebar.row help="Mango" actions=[press]]
      - [8] AXButton "New Tab"
"""
STATE = {"app_name": "cmux tab readback", "element_count": 30, "elements_complete": False, "pid": 1,
         "returned_element_count": 30, "snapshot_id": "s0000077f", "timeout_ms": 1000, "total_element_count": 30,
         "tree_format": "markdown", "tree_markdown": MARKDOWN, "truncated": False, "window_id": 7,
         "window_title": "cmux — Home"}


class FakeCua:
    def __init__(self, state):
        self.state, self.calls = state, []

    def __call__(self, tool, args, timeout=90):
        self.calls.append((tool, args))
        if tool == "list_windows":
            return {"windows": [{"window_id": 7}]}
        return self.state


class ReadTest(unittest.TestCase):
    def read(self, state, fn=None):
        fake = FakeCua(state)
        old, rb.lkr.cua = rb.lkr.cua, fake
        try:
            return (fn or rb.ax_elements)(1), fake.calls
        finally:
            rb.lkr.cua = old

    def test_a_markdown_only_answer_is_read(self):
        found, calls = self.read(STATE)
        self.assertTrue(found)
        args = [a for tool, a in calls if tool == "get_window_state"][0]
        self.assertEqual(args["timeout_ms"], 8000)
        self.assertTrue(args["include_accessibility_tree"])
        mango = [e for e in found if "mango" in rb.labels(e)]
        self.assertEqual(mango[0]["element_index"], 7)
        self.assertEqual(mango[0]["_window"], 7)
        text = next(e for e in found if e["role"] == "AXStaticText")
        self.assertTrue(text["label"].startswith("Chief Welcome to cmux!"))

    def test_structured_content_is_unwrapped_and_not_read_twice(self):
        state = {"structuredContent": dict(STATE, elements=[
            {"role": "AXRadioButton", "label": "Mango", "element_index": 7,
             "frame": {"x": 10, "y": 20, "w": 200, "h": 28}}])}
        found, _ = self.read(state)
        self.assertEqual(len([e for e in found if e.get("element_index") == 7]), 1)
        self.assertIsNotNone(rb.frame_of(next(e for e in found if e.get("element_index") == 7)))

    def test_a_frameless_mango_row_is_found_for_the_menu_path(self):
        row, _ = self.read(STATE, rb.mango_row)
        self.assertEqual(row["role"], "AXRadioButton")
        self.assertIsNone(rb.frame_of(row))

    def test_a_row_with_nothing_to_click_by_is_not_clicked(self):
        self.assertIn("error", rb.press(1, {"role": "AXStaticText", "_window": 7}))

    def test_a_markdown_row_is_clicked_by_snapshot_token_when_index_is_refused(self):
        # Step 0ad27be5 (11-29): the right-click on Mango was refused "click: unknown argument
        # element_index; accepted: ... element_token ...", so Mango stayed pinned and the pin part failed.
        row, _ = self.read(STATE, rb.mango_row)
        self.assertEqual(row["element_token"], "s0000077f:7")
        clicks = []

        def cua(tool, args, timeout=90):
            if tool == "get_window_state":
                return STATE
            clicks.append(args)
            if "element_index" in args:
                return {"status": "refused", "refusal": {"code": "invalid_arguments", "message":
                        "click: unknown argument element_index; accepted: action, button, element_token, pid, "
                        "scope, target, window_id, x, y"}}
            return {"ok": True}
        old, rb.lkr.cua = rb.lkr.cua, cua
        try:
            reply = rb.press(1, row, "right")
        finally:
            rb.lkr.cua = old
        self.assertEqual(reply, {"ok": True})
        self.assertEqual(clicks[0]["element_token"], "s0000077f:7")
        self.assertEqual(clicks[0]["button"], "right")

    def test_a_stale_token_is_replaced_by_the_windows_newest_snapshot(self):
        # Step 7772838f (11-29): the row's token came from a walk of every window, and the click was refused
        # "call get_window_state again to refresh; pid ... has no current snapshot". The window is read again
        # just before the click, the snapshot id taken from a nested answer, and the row matched by label.
        row, _ = self.read(STATE, rb.mango_row)
        fresh = {"content": [{"type": "text", "text": "ok"}],
                 "structuredContent": dict(STATE, snapshot_id=None, tree_markdown=MARKDOWN.replace("[7]", "[9]"),
                                           meta={"snapshot_id": "s00000a01"})}
        calls = []

        def cua(tool, args, timeout=90):
            calls.append((tool, args))
            if tool == "get_window_state":
                return fresh
            if args.get("element_token") == "s00000a01:9":
                return {"ok": True}
            return {"status": "refused", "refusal": {"message": "stale snapshot; call get_window_state again"}}
        old, rb.lkr.cua = rb.lkr.cua, cua
        try:
            reply = rb.press(1, row, "right")
        finally:
            rb.lkr.cua = old
        self.assertEqual(reply, {"ok": True})
        self.assertEqual(calls[0][0], "get_window_state")
        self.assertEqual(calls[0][1]["window_id"], 7)
        self.assertEqual(calls[1], ("click", {"pid": 1, "window_id": 7, "element_token": "s00000a01:9",
                                              "button": "right"}))

    def test_the_reread_and_the_click_share_one_mcp_process(self):
        # Step 7a5e152c (11-29): a fresh read did not help, since every `cua-driver call` was a new process and the
        # driver keeps a snapshot only in the process that read it. This stand-in driver refuses any token that
        # its own process did not hand out, as the real one did.
        import os, sys, tempfile, textwrap
        tmp = tempfile.mkdtemp()
        fake = os.path.join(tmp, "cua-driver")
        with open(fake, "w") as out:
            out.write("#!" + sys.executable + " -I\n" + textwrap.dedent('''
                import json, os, sys
                snap = None
                for line in sys.stdin:
                    msg = json.loads(line)
                    if "id" not in msg:
                        continue
                    res = {}
                    if msg["method"] == "tools/call":
                        name, args = msg["params"]["name"], msg["params"]["arguments"]
                        if name == "get_window_state":
                            snap = "s%d" % os.getpid()
                            res = {"structuredContent": {"snapshot_id": snap, "tree_markdown":
                                   \'- [15] AXRow (Mango, Pinned)\\n\'}}
                        elif args.get("element_token") == "%s:15" % snap:
                            res = {"structuredContent": {"clicked": True, "button": args.get("button")}}
                        else:
                            res = {"isError": True, "content": [{"type": "text", "text": "element_token is stale; "
                                   "pid 1 has no current snapshot"}]}
                    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": res}), flush=True)
            '''))
        os.chmod(fake, 0o755)
        old_bin, rb.lkr.cua_binary = rb.lkr.cua_binary, lambda: fake
        rb.SESSION[:] = []
        try:
            reply = rb.press(1, {"role": "AXRow", "label": "Mango, Pinned", "element_index": 15,
                                 "element_token": "sOLD:15", "_window": 7, "_markdown": True}, "right")
        finally:
            rb.lkr.cua_binary = old_bin
            if rb.SESSION and rb.SESSION[0]:
                rb.SESSION[0].close()
            rb.SESSION[:] = []
        self.assertEqual(reply, {"clicked": True, "button": "right"})

    def test_a_snapshot_id_in_text_is_read(self):
        self.assertEqual(rb.snapshot_of({"content": [{"text": "snapshot_id: s0000beef\n- [1] AXRow"}]}),
                         "s0000beef")

    def test_a_refused_index_falls_back_to_the_index_as_token(self):
        clicks = []

        def cua(tool, args, timeout=90):
            clicks.append(args)
            if "element_index" in args:
                return {"status": "refused", "refusal": {"message": "click: unknown argument element_index; "
                                                                    "accepted: element_token, pid, window_id"}}
            return {"ok": True}
        old, rb.lkr.cua = rb.lkr.cua, cua
        try:
            reply = rb.press(1, {"role": "AXRow", "element_index": 15, "_window": 7})
        finally:
            rb.lkr.cua = old
        self.assertEqual(reply, {"ok": True})
        self.assertEqual([sorted(c) for c in clicks], [["element_index", "pid", "window_id"],
                                                       ["element_token", "pid", "window_id"]])
        self.assertEqual(clicks[1]["element_token"], "15")

    def test_every_refusal_is_an_error_not_a_click(self):
        def cua(tool, args, timeout=90):
            return {"status": "refused", "refusal": {"message": "nope"}}
        old, rb.lkr.cua = rb.lkr.cua, cua
        try:
            reply = rb.press(1, {"role": "AXRow", "element_index": 15, "_window": 7})
        finally:
            rb.lkr.cua = old
        self.assertIn("refused", reply["error"])

    def test_an_empty_answer_keeps_the_raw_replies(self):
        found, _ = self.read({"tree_format": "markdown", "tree_markdown": ""})
        self.assertEqual(found, [])
        self.assertTrue(rb.AX_EMPTY_RAW)


if __name__ == "__main__":
    unittest.main()
