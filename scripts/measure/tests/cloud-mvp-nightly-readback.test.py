#!/usr/bin/env python3
"""cloud-mvp-nightly-readback.py's accessibility read on stand-in CuaDriver answers.

Run 46142896615 (NIGHTLY 4613363345501) failed "auto: no Runs On control on the New Tab page ... the control shows only
with an active Cloud plan" with 0 AX rows read at launch and at the failure: the read asked no walk budget, read no
tree_markdown, dropped CuaDriver's errors, and the copy ran without CMUX_NEXT_ACCESSIBILITY, so its CEF pages had no
tree. Run 46164486946 then got every row from tree_markdown alone and dropped each row's [N], so the composer on
screen was "not in the tree"; a markdown row keeps its index. The checks: every get_window_state asks timeout_ms 8000 and the tree; a structuredContent answer and its
tree_markdown rows are read; an error is kept for the note; an empty tree or a page without its composer is the rig's
(RigFailure), and only a read page without Runs On is a product failure; the launch passes the accessibility switch.
Run: python3 -I scripts/measure/tests/cloud-mvp-nightly-readback.test.py
"""
import importlib.util
import json
import multiprocessing
import os
import plistlib
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent.parent
spec = importlib.util.spec_from_file_location("readback", HERE.parent / "cloud-mvp-nightly-readback.py")
rb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rb)

MARKDOWN = """- [0] AXWindow "cmux"
  - AXGroup "New Tab"
    - [3] AXTextArea "Type a question"
    - AXRadioGroup "Runs On"
      - AXStaticText "Hybrid"
"""


class FakeCua:
    def __init__(self, state):
        self.state, self.calls = state, []

    def __call__(self, tool, args, timeout=90):
        self.calls.append((tool, args))
        if tool == "list_windows":
            return {"windows": [{"window_id": 7}]}
        return self.state


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class CloudFirstSendTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is CloudFirstSendTest:
            _ensure_fork_pool()

    @_fork_case("CloudFirstSendTest")
    def test_prepare_stages_credentials_under_the_copy_state_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            app = folder / "copy.app"
            config = folder / "config"
            (app / "Contents").mkdir(parents=True)
            bundle = "com.cmuxterm.app.nightly.side-chatmove-fixture"
            state = str(folder / "state")
            shell_home = str(folder / "fleet-home")
            store = str(folder / "state/Library/Application Support/cmux-next/credentials.json")
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": bundle,
                "CFBundleExecutable": "cmux",
                "LSEnvironment": {"CMUX_NEXT_STATE_ROOT": state},
            }))
            e2e = SimpleNamespace(
                signin_session=lambda: {"email": "test@example.invalid", "project": "sample", "refresh_token": "fixture"},
                mac_token_store=Mock(return_value=store),
                write_mac_session=Mock(),
            )
            with patch.dict(sys.modules, {"cmux_next_pair_e2e": e2e}), \
                    patch.dict(rb.os.environ, {"HOME": shell_home, "CMUX_NEXT_STATE_ROOT": str(folder / "other")}), \
                    patch.object(rb, "rig_keychain") as keychain:
                self.assertEqual(rb.prepare(app, config, folder), 0)
                self.assertEqual(rb.prepare(app, config, folder, proof="managed-first-send"), 0)
            settings = json.loads((config / "cmux-next.json").read_text())
            self.assertEqual(settings["agentPane"]["newChatsIn"], "cloud")
            args = e2e.mac_token_store.call_args.args
            self.assertEqual(args[3]["CMUX_NEXT_STATE_ROOT"], state)
            self.assertEqual(args[3]["HOME"], shell_home)
            self.assertEqual(args[5], state)
            self.assertEqual(keychain.return_value.start.call_count, 2)
            self.assertEqual(e2e.write_mac_session.call_count, 2)
            e2e.write_mac_session.assert_called_with(store, "fixture")
            self.assertEqual((folder / "token-store-path").read_text().strip(), store)

    @_fork_case("CloudFirstSendTest")
    def test_the_published_build_and_its_source_both_have_to_match(self):
        source = "5357e4a7e8d4c65ba9d919fd6254a32bd464ff5c"
        build = "4848082832201"
        info = {"CFBundleVersion": build, "CMUXCommit": source[:12]}
        self.assertEqual(rb.nightly_commit(info, build, source), source[:12])
        self.assertIsNone(rb.nightly_commit(info, build, "0" * 40))
        self.assertIsNone(rb.nightly_commit(info, "4848082832202", source))
        self.assertIsNone(rb.nightly_commit(info, build, source[:12]))

    @_fork_case("CloudFirstSendTest")
    def test_the_folder_picker_and_single_send_after_the_isolated_daemon_exits(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.check_first_send(Path(tmp).resolve(), "first-send-reconnect")

    @_fork_case("CloudFirstSendTest")
    def test_the_timing_proof_measures_setup_and_reply_without_disconnecting(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.check_first_send(Path(tmp).resolve(), "cloud-start-timing")

    @_fork_case("CloudFirstSendTest")
    def test_managed_first_uses_cloud_default_without_opening_a_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.check_first_send(Path(tmp).resolve(), "managed-first-send")

    @_fork_case("CloudFirstSendTest")
    def test_folder_selection_requires_a_complete_cloud_composer_before_send(self):
        for case, status, reason in [
            ("wrong parent", 1, "folder=False"),
            ("unrelated path", 1, "folder=False"),
            ("changed computer", 1, "cloud=False"),
            ("picker open", 1, "picker_open=True"),
            ("partial", 3, "incomplete"),
            ("empty", 3, "incomplete"),
        ]:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                self.check_first_send(Path(tmp).resolve(), "cloud-start-timing", case, status, reason)

    def check_first_send(self, folder, mode, case=None, status=0, reason=None):
        reconnect = mode == "first-send-reconnect"
        managed_first = mode == "managed-first-send"
        app = folder / "copy.app"
        daemon = app / "Contents/Resources/bin/acpmux"
        home = str(folder / "side-home")
        source = "a" * 40
        build = "4848082832201"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": build, "CMUXCommit": source[:12]}))
        pid_file = folder / "pid"
        pid_file.write_text("72")
        store = folder / "tokens.json"
        store.write_text('{"accessToken":"fixture"}')
        (folder / "token-store-path").write_text(str(store))
        # The fake driver advances only when it receives the exact UI action for that state.
        actions = []
        state = {"page": "initial", "cloud": managed_first, "folder": None, "prompt": None, "stopped": False}
        folder_nonce = "b" * 16
        canary = "c" * 32
        dirname = f"cloud-folder-{folder_nonce}"
        prefix = "CMUX-MANAGED-FIRST-" if managed_first else "CMUX-FOLDER-"
        expected = f"{prefix}{folder_nonce}:" + (canary if reconnect else "NAECO")

        def element(index, role, label):
            if label == "Folder":
                role = "AXPopUpButton"
            return {"element_index": index, "role": role, "label": label, "_window": 7}

        def nodes(_pid, window_id):
            self.assertEqual(window_id, 7)
            if state["page"] == "run-picker":
                self.assertFalse(managed_first)
                return [element(3, "AXRadioButton", "Cloud")]
            if state["page"] == "folder-picker":
                return [element(4, "AXComboBox", "Search folders or type a path"),
                        element(5, "AXRow", f"Use {folder / dirname}")]
            rows = [element(1, "AXButton", "Computer: " + ("Cloud" if state["cloud"] else "This Mac")),
                    element(2, "AXButton", "Folder"), element(6, "AXTextArea", "Type a question")]
            rows[0]["description"] = "private account"
            if state["folder"] and reconnect:
                rows.append(element(7, "AXStaticText", dirname))
            elif state["folder"]:
                rows[1]["help"] = str(folder / dirname)
                if case == "wrong parent":
                    rows[1]["help"] = str(folder / "other" / dirname)
                elif case == "unrelated path":
                    rows.append(element(7, "AXStaticText", rows[1].pop("help")))
                elif case == "changed computer":
                    rows[0]["label"] = "Computer: This Mac"
                    rows.append(element(7, "AXStaticText", "Computer: Cloud"))
                elif case == "picker open":
                    rows.append(element(4, "AXComboBox", "Search folders or type a path"))
                elif case == "partial":
                    rb.LAST_READ["truncated"] = [7]
                elif case == "empty":
                    rb.LAST_READ["errors"] = ["private account"]
                    return []
            if state["page"] == "reply":
                rows.append(element(8, "AXStaticText", expected))
            return rows

        def cua(tool, args):
            if tool == "hotkey":
                self.assertEqual(args["keys"], ["cmd", "n"])
                actions.append("New Tab")
                if managed_first:
                    state.update(page="composer", cloud=True)
            elif tool == "click":
                index = args["element_index"]
                if index == 1:
                    self.assertFalse(managed_first)
                    state["page"] = "run-picker"
                elif index == 3:
                    self.assertFalse(managed_first)
                    state.update(page="composer", cloud=True)
                elif index == 2:
                    self.assertFalse(managed_first)
                    self.assertTrue(state["cloud"])
                    state["page"] = "folder-picker"
                elif index == 5:
                    self.assertFalse(managed_first)
                    self.assertEqual(state["folder"], folder / dirname)
                    state["page"] = "composer"
                    actions.append("pick folder")
                else:
                    self.assertIn(index, (4, 6))
            elif tool == "type_text":
                if state["page"] == "folder-picker":
                    state["folder"] = Path(args["text"])
                else:
                    state["prompt"] = args["text"]
                    self.assertNotIn(canary, args["text"])
            elif tool == "press_key":
                self.assertEqual(args["key"], "return")
                self.assertEqual(state["stopped"], reconnect)
                if reconnect:
                    self.assertIn("readback.txt", state["prompt"])
                    self.assertEqual((state["folder"] / "readback.txt").read_text().strip(), canary)
                else:
                    self.assertIn("OCEAN spelled backwards", state["prompt"])
                    self.assertNotIn(expected, state["prompt"])
                state["page"] = "reply"
                actions.append("Send")
            else:
                self.fail(f"unexpected driver action {tool}")
            return {}

        def kill(pid, sig):
            self.assertTrue(reconnect)
            self.assertEqual((pid, sig), (81, rb.signal.SIGKILL))
            state["stopped"] = True
            actions.append("daemon exit")

        def executable(pid):
            return None if pid == 81 and state["stopped"] else daemon

        def call(program, env, words, timeout):
            if program == str(daemon):
                self.assertTrue(reconnect)
                self.assertEqual(words, ["--json", "daemon", "status"])
                return 0, {"pid": 82 if state["stopped"] else 81, "home": home}, ""
            self.assertEqual((words[0], words[-1]), ("cloud", "--json"))
            verb = words[1:-1]
            chat = {"thread_id": "th_proof", "machine_id": "m_proof"}
            if verb == ["chats"]:
                result = {"chats": [chat] if state["page"] == "reply" else []}
            elif verb == ["events", "th_proof"]:
                result = {"events": [{"t": "user", "text": state["prompt"]}]}
            elif verb == ["status", "th_proof", "--wait", "30"]:
                result = {"reply": expected, "state": "ended"}
            elif verb == ["chats", "delete", "th_proof"]:
                actions.append("delete proof chat")
                result = {"deleted": ["th_proof"], "failed": []}
            else:
                self.fail(f"unexpected Cloud command {verb}")
            return 0, result, ""

        def load_move(module):
            module.cli_of = lambda app, sock: ("app-cli", {})
            module.bridge_of = lambda cli, env: ("cloud-bridge", {"ACPMUX_HOME": home})
            module.call = call

        move_spec = SimpleNamespace(loader=SimpleNamespace(exec_module=load_move))
        driver = SimpleNamespace(call=cua, close=lambda: actions.append("close driver"))
        session_spec = SimpleNamespace(loader=SimpleNamespace(
            exec_module=lambda module: setattr(module, "McpSession", lambda _binary: driver)))
        specs = {"chat_move_readback": move_spec, "tab_readback": session_spec}
        args = SimpleNamespace(app=app, out=folder, dmg="fixture", pid_file=pid_file, build=build, source=source,
                               control_socket="/app.sock", folder=folder, proof=mode)
        with (
            patch.object(rb.importlib.util, "spec_from_file_location", side_effect=lambda name, _path: specs[name]),
            patch.object(rb.importlib.util, "module_from_spec", return_value=SimpleNamespace()),
            patch.object(rb, "nodes", side_effect=nodes),
            patch.dict(rb.LAST_READ, clear=True),
            patch.object(rb, "window_id", return_value=7),
            patch.object(rb, "process_executable", side_effect=executable),
            patch.object(rb.os, "kill", side_effect=kill),
            patch.object(rb.secrets, "token_hex", side_effect={8: folder_nonce, 16: canary}.__getitem__),
            patch.object(rb.lkr, "cua_binary", return_value="fixture-driver"),
            patch.object(rb.lkr, "rpc", return_value={"pid": 72}),
            patch.object(rb.lkr, "wait_for", side_effect=lambda fn, *_a, **_kw: fn()),
            patch.object(rb.time, "sleep"),
        ):
            self.assertEqual(rb.run(args), status)

        receipt = json.loads((folder / "result.json").read_text())
        if reason:
            self.assertEqual(actions, ["New Tab", "pick folder", "close driver"])
            self.assertIsNone(state["prompt"])
            failure = receipt["rig_error" if status == 3 else "product_failure"]
            self.assertIn(reason, failure)
            self.assertNotIn(str(folder), failure)
            self.assertNotIn("private account", failure)
            shown = receipt["steps"][-1].get("folder_shown")
            # A folder miss names what the Folder button and the composer's rows showed instead, the run's paths
            # replaced by placeholders, so the next red says whether the pick was lost or drawn differently.
            if case == "wrong parent":
                self.assertEqual(shown, [["Folder", "<seed>/other/<target-name>"]])
            elif case == "unrelated path":
                self.assertEqual(shown, [["Folder"], ["<target>"]])
            # Runs 49061035355 and 49076594830 drew no Folder button at all after the pick and folder_shown kept
            # only one unrelated path: the miss keeps every row the composer read, paths and account words out.
            outline = folder / "outline-folder-miss.txt"
            if status == 1:
                self.assertEqual(receipt["steps"][-1].get("outline"), "outline-folder-miss.txt")
                rows = outline.read_text().splitlines()
                self.assertIn("AXPopUpButton | Folder", "\n".join(rows))
                self.assertTrue(any(row.startswith("AXTextArea | Type a question") for row in rows))
                self.assertNotIn(str(folder), outline.read_text())
                self.assertNotIn("private account", outline.read_text())
            else:
                self.assertFalse(outline.exists())
            self.assertNotIn(str(folder), json.dumps(receipt))
            self.assertNotIn("private account", json.dumps(receipt))
            return
        expected_actions = (["New Tab", "Send", "delete proof chat", "close driver"] if managed_first else
                            ["New Tab", "pick folder", "Send", "delete proof chat", "close driver"])
        if reconnect:
            expected_actions.insert(2, "daemon exit")
        self.assertEqual(actions, expected_actions)
        self.assertTrue(receipt["signed_in"])
        self.assertEqual(receipt["expected_source"], source)
        proof = receipt["steps"][-1]
        self.assertEqual(proof["step"], mode)
        if reconnect:
            self.assertEqual(proof["disconnected_daemon_pid"], 81)
            self.assertEqual(proof["reconnected_daemon_pid"], 82)
            self.assertTrue(proof["folder_before_disconnect"])
            self.assertTrue(proof["folder_readback"])
        elif managed_first:
            self.assertTrue(proof["managed_default"])
            self.assertTrue(proof["cloud_default"])
            self.assertFalse(proof["run_picker_opened"])
            self.assertFalse(proof["folder_picker_opened"])
            self.assertIsNone(proof["preselected_machine"])
            self.assertIsNone(proof["preselected_folder"])
            self.assertIsNone(proof["preselected_environment"])
            for field in ("setup_s", "new_tab_s", "reply_s", "new_tab_to_reply_s", "managed_default_to_send_s"):
                self.assertGreaterEqual(proof[field], 0)
        else:
            self.assertEqual(proof["initial_run_picker"], "Computer: This Mac")
            self.assertNotIn("private account", str(receipt))
            for field in ("setup_s", "new_tab_s", "runs_on_s", "reply_s", "new_tab_to_reply_s",
                          "cloud_selection_to_send_s"):
                self.assertGreaterEqual(proof[field], 0)
            self.assertTrue(proof["folder_before_send"])
        self.assertEqual(proof["ui_send_count"], 1)
        self.assertEqual(proof["cloud_prompt_count"], 1)
        self.assertTrue(proof["cloud_reply_matches"])
        self.assertTrue(proof["server_placement_verified"])
        if not managed_first:
            self.assertTrue(proof["folder_after_reply"])
        self.assertNotIn(canary, str(receipt))


class ReadTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ReadTest:
            _ensure_fork_pool()

    @_fork_case("ReadTest")
    def test_refused_action_stops_without_exposing_the_driver_payload(self):
        def refused(tool, args):
            return {"status": "refused", "refusal": {"message": "private account"}}

        with patch.object(rb, "CUA_DRIVER", SimpleNamespace(call=refused)):
            with self.assertRaises(rb.RigFailure) as failure:
                rb.press(1, {"_window": 7, "element_index": 1})
        self.assertIn("refused click", str(failure.exception))
        self.assertNotIn("private account", str(failure.exception))

    @_fork_case("ReadTest")
    def test_unindexed_structured_row_keeps_the_markdown_click_target(self):
        fake = FakeCua({"elements": [{"role": "AXRow", "label": "Cloud"}],
                        "tree_markdown": '- [4] AXRow "Cloud"', "snapshot_id": "latest"})
        with patch.object(rb, "CUA_DRIVER", SimpleNamespace(call=fake)), \
                patch.object(rb.lkr, "wait_for", lambda fn, *args, **kwargs: fn()):
            rb.click_control(1, 7, "Cloud")
        self.assertEqual(fake.calls[-1], ("click", {"pid": 1, "window_id": 7, "element_token": "latest:4"}))

    @_fork_case("ReadTest")
    def test_markdown_value_and_description_keep_their_own_click_target(self):
        for row in ('- [4] AXRow "Location" = "Cloud"', '- [4] AXRow (Cloud)'):
            fake = FakeCua({"elements_complete": False, "truncated": False, "snapshot_id": "current",
                            "tree_markdown": '- [3] AXRow "AutoCloud"\n' + row})
            with self.subTest(row=row), patch.object(rb, "CUA_DRIVER", SimpleNamespace(call=fake)), \
                    patch.object(rb.lkr, "wait_for", lambda fn, *args, **kwargs: fn()):
                rb.click_control(1, 7, "Cloud")
                self.assertEqual(fake.calls[-1], ("click", {"pid": 1, "window_id": 7, "element_token": "current:4"}))

    @_fork_case("ReadTest")
    def test_missing_control_uses_the_walk_not_the_structured_element_subset(self):
        for metadata, error in [({"truncated": False, "nodes_pending": 0}, rb.ProductFailure),
                                ({"truncated": True}, rb.RigFailure), ({"nodes_pending": 2}, rb.RigFailure),
                                ({"tree_markdown": ""}, rb.RigFailure)]:
            fake = FakeCua({"elements_complete": False, "elements": [{"role": "AXButton", "label": "This Mac"}],
                            "tree_markdown": '- [1] AXButton "This Mac"\n- AXStaticText "private account"', **metadata})
            with self.subTest(metadata=metadata), patch.object(rb, "CUA_DRIVER", SimpleNamespace(call=fake)), \
                    patch.object(rb.lkr, "wait_for", lambda fn, *args, **kwargs: fn()):
                with self.assertRaises(error) as failure:
                    rb.click_control(1, 7, "Cloud")
                self.assertNotIn("private account", str(failure.exception))
                self.assertEqual([tool for tool, _ in fake.calls], ["get_window_state"])

    @_fork_case("ReadTest")
    def test_missing_control_requires_a_complete_read_and_no_visible_match(self):
        for label, cut, error in [("Cloud", False, rb.RigFailure), ("This Mac", True, rb.RigFailure),
                                  ("This Mac", False, rb.ProductFailure)]:
            fake = FakeCua({"elements": [{"role": "AXRow", "label": label},
                                         {"role": "AXStaticText", "label": "private account"}], "truncated": cut})
            with self.subTest(label=label, cut=cut), patch.object(rb, "CUA_DRIVER", SimpleNamespace(call=fake)), \
                    patch.object(rb.lkr, "wait_for", lambda fn, *args, **kwargs: fn()):
                with self.assertRaises(error) as failure:
                    rb.click_control(1, 7, "Cloud")
                self.assertNotIn("private account", str(failure.exception))
                self.assertEqual([tool for tool, _ in fake.calls], ["get_window_state"])

    def read(self, state):
        fake = FakeCua(state)
        old, rb.lkr.cua = rb.lkr.cua, fake
        try:
            return rb.nodes(1), fake.calls
        finally:
            rb.lkr.cua = old

    @_fork_case("ReadTest")
    def test_every_tree_read_asks_for_the_walk_budget_and_the_tree(self):
        _, calls = self.read({"elements": []})
        args = [a for tool, a in calls if tool == "get_window_state"][0]
        self.assertEqual(args["timeout_ms"], 8000)
        self.assertTrue(args["include_accessibility_tree"])

    @_fork_case("ReadTest")
    def test_structured_content_and_unindexed_markdown_rows_are_read(self):
        seen, _ = self.read({"structuredContent": {
            "elements": [{"role": "AXTextArea", "label": "Type a question", "element_index": 3}],
            "tree_markdown": MARKDOWN}})
        self.assertIsNotNone(rb.composer(seen))
        self.assertEqual(rb.has_text(seen, "Runs On"), "Runs On")
        self.assertEqual(sum(1 for e in seen if e.get("label") == "Type a question"), 1)  # indexed once, not twice
        self.assertGreater(rb.LAST_READ["markdown"], 0)

    @_fork_case("ReadTest")
    def test_markdown_only_rows_keep_their_index_so_the_composer_is_clickable(self):
        # Run 46164486946: `elements` empty, every row from tree_markdown, composer on screen yet "no composer field".
        fake = FakeCua({"elements": [], "tree_markdown": MARKDOWN, "snapshot_id": "latest"})
        with patch.object(rb, "CUA_DRIVER", SimpleNamespace(call=fake)):
            seen = rb.nodes(1, 7)
            field = rb.composer(seen)
            self.assertIsNotNone(field)
            rb.press(1, field)
        self.assertEqual(field["element_index"], 3)
        self.assertEqual(field["_window"], 7)
        self.assertEqual([tool for tool, _ in fake.calls], ["get_window_state", "click"])
        self.assertEqual(fake.calls[-1][1], {"pid": 1, "window_id": 7, "element_token": "latest:3"})
        self.assertFalse(rb.clickable(next(e for e in seen if e["role"] == "AXGroup")))  # no [N]: not clickable

    @_fork_case("ReadTest")
    def test_an_error_is_kept_and_an_empty_tree_is_the_rigs(self):
        seen, _ = self.read({"error": "exit 1: AX API disabled"})
        self.assertIn("AX API disabled", rb.read_note())
        with self.assertRaises(rb.RigFailure):
            rb.require_tree(seen, "launch")

    @_fork_case("ReadTest")
    def test_a_page_without_its_composer_is_the_rigs_and_a_read_page_without_runs_on_the_products(self):
        def chat(state):
            fake = FakeCua(state)
            old = rb.lkr.cua, rb.new_tab_page, rb.dump
            rb.lkr.cua = fake
            rb.new_tab_page = lambda sock, pid, folder: {"seen": rb.nodes(pid)}
            rb.dump = lambda *a, **k: {}
            try:
                rb.step_chat("sock", 1, "/tmp/demo", Path("/tmp"), "auto", "Hybrid", None)
            finally:
                rb.lkr.cua, rb.new_tab_page, rb.dump = old
        with self.assertRaises(rb.RigFailure):
            chat({"elements": [{"role": "AXButton", "label": "This Mac", "element_index": 1}]})
        with self.assertRaises(rb.ProductFailure):
            chat({"elements": [{"role": "AXTextArea", "label": "Type a question", "element_index": 3},
                               {"role": "AXButton", "label": "This Mac", "element_index": 4}]})


    @_fork_case("ReadTest")
    def test_the_plan_is_read_from_the_server_and_named_in_the_failure(self):
        """Run 46205074618 failed "no Runs On" with no plan value, so the account and the app could not be told apart."""
        import io
        import json
        import tempfile
        import urllib.request
        store = Path(tempfile.mkdtemp()) / "store.json"
        store.write_text(json.dumps({"accessToken": "tok"}))
        sent = []

        class Reply(io.BytesIO):
            status = 200
            def __enter__(self): return self
            def __exit__(self, *a): return False

        def urlopen(request, timeout):
            sent.append((request.full_url, request.headers.get("Authorization"), json.loads(request.data)))
            return Reply(json.dumps({"value": {"plan_state": "none", "plan_id": None, "max_size": None}}).encode())
        old = rb.lkr.rpc, urllib.request.urlopen
        rb.lkr.rpc = lambda sock, method, timeout=0: {"backend": "https://api.example/", "team_id": None}
        urllib.request.urlopen = urlopen
        try:
            plan = rb.server_plan("sock", store)
        finally:
            rb.lkr.rpc, urllib.request.urlopen = old
        self.assertEqual(sent, [("https://api.example/v1/read", "Bearer tok", {"op": "cloud.plan.get", "params": {}})])
        self.assertEqual(plan["plan_state"], "none")
        self.assertNotIn("tok", json.dumps(plan))
        self.assertEqual(rb.plan_text(plan), "none (plan_id None, max_size None)")
        self.assertTrue(rb.plan_text({"error": "no backend"}).startswith("unread (no backend"))

    @_fork_case("ReadTest")
    def test_a_refusal_with_the_apps_team_is_named_not_dropped(self):
        """Run 46247726750: the plan read active only without the team header (team None) while the app, which sends
        x-cmux-team, hid Runs On; the team read's refusal was dropped, so the line could not say why."""
        import io
        import json
        import tempfile
        import urllib.error
        import urllib.request
        store = Path(tempfile.mkdtemp()) / "store.json"
        store.write_text(json.dumps({"accessToken": "tok"}))

        class Reply(io.BytesIO):
            status = 200
            def __enter__(self): return self
            def __exit__(self, *a): return False

        def urlopen(request, timeout):
            if request.headers.get("X-cmux-team"):
                raise urllib.error.HTTPError(request.full_url, 403, "Forbidden", {}, io.BytesIO(b'{"error":"not a member"}'))
            return Reply(json.dumps({"value": {"plan_state": "active", "plan_id": "pro", "max_size": "lg"}}).encode())
        old = rb.lkr.rpc, urllib.request.urlopen
        rb.lkr.rpc = lambda sock, method, timeout=0: {"backend": "https://api.example", "team_id": "t-1"}
        urllib.request.urlopen = urlopen
        try:
            plan = rb.server_plan("sock", store)
        finally:
            rb.lkr.rpc, urllib.request.urlopen = old
        self.assertEqual(plan["team_refused"], {"team": "t-1", "header": "t-1", "http": 403, "error": '{"error":"not a member"}'})
        self.assertEqual(rb.plan_text(plan), 'active (plan_id pro, max_size lg) without a team; with team t-1 the server '
                                             'answered HTTP 403: {"error":"not a member"}')
        self.assertNotIn("tok", json.dumps(plan))

    @_fork_case("ReadTest")
    def test_a_stack_team_is_sent_as_the_apps_backend_team_id(self):
        """Run 46256755950: auth.status's team_id is the Stack team UUID; the read sent it raw and met "x-cmux-team must
        name a team id", a 403 the app (identity.rs team_header) never meets. The read sends the backend id the app does."""
        import io
        import json
        import tempfile
        import urllib.request
        store = Path(tempfile.mkdtemp()) / "store.json"
        store.write_text(json.dumps({"accessToken": "tok"}))
        sent = []

        class Reply(io.BytesIO):
            status = 200
            def __enter__(self): return self
            def __exit__(self, *a): return False

        def urlopen(request, timeout):
            sent.append(request.headers.get("X-cmux-team"))
            return Reply(json.dumps({"value": {"plan_state": "active", "plan_id": "pro", "max_size": "lg"}}).encode())
        team = "C05EE6A0-813D-4348-944B-274BC64C2A5F"
        old = rb.lkr.rpc, urllib.request.urlopen
        rb.lkr.rpc = lambda sock, method, timeout=0: {"backend": "https://api.example", "team_id": team}
        urllib.request.urlopen = urlopen
        try:
            plan = rb.server_plan("sock", store, "proj-1")
        finally:
            rb.lkr.rpc, urllib.request.urlopen = old
        import hashlib
        want = "team_" + hashlib.sha256(f"stack-team:proj-1:{team.lower()}".encode()).hexdigest()[:20]
        self.assertEqual(sent, [want])
        self.assertEqual(plan["team"], team)
        self.assertEqual(rb.team_header("proj-1", "team_0123456789abcdef0123"), "team_0123456789abcdef0123")
        self.assertEqual(rb.team_header(None, team), team)

    def toggle(self, screens):
        """step_toggle on a stand-in chat whose tree is SCREENS[face] for the chip's face, plus the menu once open."""
        state = {"face": "Auto · This Mac", "open": False}
        chip = {"role": "AXPopUpButton", "label": rb.PLACE, "element_index": 1}
        rows = {"Local": "local", "Auto": "auto"}

        def nodes(pid):
            seen = [chip, {"role": "AXStaticText", "value": state["face"]}]
            if state["open"]:
                seen += [{"role": "AXMenuItem", "title": label, "element_index": 10 + i} for i, label in enumerate(screens)]
            return seen

        def press(pid, element):
            if element is chip:
                state["open"] = True
            elif element.get("title") in rows:
                state["open"], state["face"] = False, "Local" if element["title"] == "Local" else "Auto · This Mac"
            return {}
        old = rb.nodes, rb.press, rb.dump, rb.lkr.cua, rb.time.sleep
        rb.nodes, rb.press, rb.dump, rb.lkr.cua, rb.time.sleep = nodes, press, lambda *a, **k: {}, lambda *a, **k: {}, lambda s: None
        try:
            return rb.step_toggle(1, Path("/tmp"))
        finally:
            rb.nodes, rb.press, rb.dump, rb.lkr.cua, rb.time.sleep = old

    @_fork_case("ReadTest")
    def test_the_running_chat_turns_autocloud_off_and_back_on(self):
        step = self.toggle(["Local", "Auto"])
        self.assertNotIn("failure", step)
        self.assertEqual(step["off"]["face_before"], "Auto · This Mac")
        self.assertEqual(step["off"]["face_after"], "Local")
        self.assertEqual(step["on"]["face_after"], "Auto · This Mac")
        self.assertIsNotNone(step["off"]["face_s"])
        self.assertIsNotNone(step["on"]["face_s"])

    @_fork_case("ReadTest")
    def test_a_menu_without_local_is_a_failure_the_step_keeps(self):
        step = self.toggle(["Auto"])
        self.assertIn("no 'Local' row", step["failure"])
        self.assertNotIn("off", step)

    @_fork_case("ReadTest")
    def test_the_copy_launches_with_the_accessibility_switch(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertIn('CMUX_NEXT_ACCESSIBILITY=1 "$side" launch', script)
        side = (ROOT / "scripts/cmux-next/side-instance.sh").read_text()
        self.assertIn("--env CMUX_NEXT_ACCESSIBILITY=1", side)

    @_fork_case("ReadTest")
    def test_the_copy_and_cli_share_an_isolated_state_root(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertIn('CMUX_NEXT_STATE_ROOT="$CMUX_SIDE_ROOT/state"', script)
        self.assertIn('mkdir -m 700 "$CMUX_NEXT_STATE_ROOT"', script)
        self.assertIn('--bundle-env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT"', script)

    @_fork_case("ReadTest")
    def test_the_copy_bundles_the_cloud_release_flag(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertIn("--bundle-env CMUX_FEATURE_FLAGS=cloud-environments-release=true", script)

    @_fork_case("ReadTest")
    def test_sentinel_only_models_stop_the_rig_before_the_ui_flow(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertIn("grep -c 'models\\.empty'", script)
        self.assertIn('cp "$CMUX_SIDE_ROOT/$name/app-health.json" "$out/app-health.json"', script)
        self.assertIn('status=3', script)
        self.assertLess(script.index("grep -c 'models\\.empty'"), script.index("cloud-mvp-nightly-readback.py run"))


class CleanupTest(unittest.TestCase):
    """Runs 49036782935, 49061035355 and 49076594830 each ended "CMR FAIL rig: isolated copy cleanup failed": the copy's
    daemon kept writing under side/state/.../cmux-next/builds after `side stop`, so one rm -rf answered "Directory not
    empty" and every signed run exited 3, the rig's, over whatever the product step said."""

    @classmethod
    def setUpClass(cls):
        if cls is CleanupTest:
            _ensure_fork_pool()


    def remove_work(self):
        import re
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        match = re.search(r"^remove_work\(\) \{\n.*?^\}\n", script, re.M | re.S)
        self.assertIsNotNone(match, "the readback has no remove_work() for its own work folder")
        return match.group(0)

    @_fork_case("CleanupTest")
    def test_cleanup_removes_the_work_folder_through_remove_work(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertIn('remove_work "$work" || cleanup_status=1', script)
        self.assertNotIn('rm -rf "$work" || cleanup_status=1', script)

    @_fork_case("CleanupTest")
    def test_a_writer_still_running_from_the_folder_does_not_fail_the_removal(self):
        import subprocess
        import time
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp).resolve() / "cloud-mvp-readback.fixture"
            builds = work / "side/state/Library/Application Support/cmux-next/builds/copy"
            builds.mkdir(parents=True)
            # A stand-in for the copy's daemon: started from inside the work folder, writing until stopped.
            daemon = work / "side/copy.app/acpmux"
            daemon.parent.mkdir(parents=True)
            daemon.write_text('#!/bin/bash\nwhile :; do mkdir -p "$1"; : > "$1/f$RANDOM"; done\n')
            daemon.chmod(0o755)
            writer = subprocess.Popen([str(daemon), str(builds)])
            try:
                time.sleep(0.3)
                done = subprocess.run(["bash", "-c", self.remove_work() + 'remove_work "$1"', "_", str(work)],
                                      capture_output=True, text=True, timeout=60)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertFalse(work.exists())
                writer.wait(timeout=10)
            finally:
                if writer.poll() is None:
                    writer.kill()

    @_fork_case("CleanupTest")
    def test_the_report_keeps_the_folder_miss_outline(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertIn('"$out"/outline-*.txt', script)


class KeychainLocked(unittest.TestCase):
    """Run 46226940184 (cmux11s): the install token mint answered keychain(-25308) and the missing Runs On control was
    called a product failure. A locked Keychain is the rig's; any other gate cause stays the product's."""

    @classmethod
    def setUpClass(cls):
        if cls is KeychainLocked:
            _ensure_fork_pool()


    RUN_46226940184 = {"auth": {"signed_in": True, "error": None}, "machines": {"loaded": False, "count": 0,
        "last_error": "cloud.machine.list answered credential.mint_failed, which it does not declare: this Mac could "
                      "not mint its cmux install token: keychain(-25308: User interaction is not allowed.)", "error": None}}

    @_fork_case("KeychainLocked")
    def test_a_locked_keychain_is_the_rigs(self):
        self.assertIn("-25308", rb.keychain_locked(self.RUN_46226940184))

    @_fork_case("KeychainLocked")
    def test_another_gate_cause_is_not(self):
        gate = {"auth": {"signed_in": True}, "machines": {"loaded": True, "last_error": None}}
        self.assertEqual("", rb.keychain_locked(gate))
        gate = {"auth": {"signed_in": True}, "machines": {"loaded": False, "last_error": "owner.unreachable"}}
        self.assertEqual("", rb.keychain_locked(gate))

    @_fork_case("KeychainLocked")
    def test_the_step_makes_its_own_keychain_before_launch_scoped_to_its_home(self):
        script = (ROOT / "scripts/measure/cloud-mvp-nightly-readback.sh").read_text()
        self.assertLess(script.index("step_keychain ||"), script.index('"$side" launch'))
        self.assertIn('CFFIXED_USER_HOME="${CFFIXED_USER_HOME:-$home}"', script)
        self.assertIn("not replacing it", script)


class AppTrustTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is AppTrustTest:
            _ensure_fork_pool()

    @_fork_case("AppTrustTest")
    def test_a_missing_provider_names_the_app_and_daemon_signatures_and_the_relay_log(self):
        """Run 46228594848 failed "needs the cmux Mac app connected" with no word on which side's proof was refused."""
        import tempfile
        app = Path(tempfile.mkdtemp()) / "copy.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/MacOS/cmux").write_text("")
        (app / "Contents/Resources/bin").mkdir(parents=True)
        (app / "Contents/Resources/bin/cmux").write_text("")
        calls = []

        def run(argv, timeout=30):
            calls.append(argv)
            if argv[0] == "codesign":
                return "TeamIdentifier=7WLXT3NR37\n" if argv[-1].endswith("bin/cmux") else "TeamIdentifier=not set\n"
            if argv[0] == "ps":
                return f"  10 1 {app}/Contents/Resources/bin/cmux-tui --session x\n  11 1 /Applications/cmux.app/Contents/Resources/bin/cmux-tui\n"
            return "2026-11-29 05:30:00 cmux[9] credential provider: not the verified app connection; not registered\n"
        old = rb._run, rb.lkr.rpc, dict(rb.COPY)
        rb._run = run
        rb.COPY.update({"app": str(app), "pid": 9})
        rb.lkr.rpc = lambda sock, method, timeout=0: (
            {"signed_in": True} if method == "auth.status" else {"loaded": False, "last_error": "needs the cmux Mac app connected"})
        try:
            gate = rb.cloud_gate("sock")
        finally:
            rb._run, rb.lkr.rpc = old[0], old[1]
            rb.COPY.clear(); rb.COPY.update(old[2])
        trust = gate["app_trust"]
        self.assertEqual(trust["app_team"], "not set")
        self.assertEqual(trust["bundled_daemon_team"], "7WLXT3NR37")
        self.assertEqual(len(trust["daemons_of_copy"]), 1)
        self.assertEqual(trust["other_daemons"], 1)
        self.assertIn("not the verified app connection", gate["cause"])
        self.assertTrue(any(a[0] == "log" and "processID == 9" in " ".join(a) for a in calls))

    @_fork_case("AppTrustTest")
    def test_a_loaded_list_reads_no_trust(self):
        old = rb.lkr.rpc
        rb.lkr.rpc = lambda sock, method, timeout=0: {"signed_in": True} if method == "auth.status" else {"loaded": True, "machines": []}
        try:
            gate = rb.cloud_gate("sock")
        finally:
            rb.lkr.rpc = old
        self.assertNotIn("app_trust", gate)

    def gate_with_plan(self, plan):
        old_rpc, old_answer = rb.lkr.rpc, rb.plan_answer
        rb.lkr.rpc = lambda sock, method, timeout=0: {"signed_in": True, "team_id": "t1"} if method == "auth.status" else {"loaded": True, "machines": [{}]}
        rb.plan_answer = lambda pid: plan
        try:
            return rb.cloud_gate("sock")
        finally:
            rb.lkr.rpc, rb.plan_answer = old_rpc, old_answer

    @_fork_case("AppTrustTest")
    def test_the_plan_answer_is_the_apps_last_log_line(self):
        log = ("t0 plan read failed: offline\n"
               "t1 [app.cloud] plan: unreadable state=none pays=false\n")
        self.assertEqual(rb.plan_answer(None, log), {"state": "none", "id": None, "read_error": None})
        self.assertEqual(rb.plan_answer(None, "t2 plan: pro state=active pays=true\nt3 plan read failed: offline")["read_error"], "offline")
        self.assertIsNone(rb.plan_answer(None, "t4 plan: pro pays=true"))  # a build before state= in the line

    @_fork_case("AppTrustTest")
    def test_a_team_with_no_plan_is_the_rigs(self):
        # Run 46240302232: signed in, list loaded, no Runs On; the page's gate wants plan_state active (autoCloud.ts).
        gate = self.gate_with_plan({"state": "none", "id": None, "read_error": None})
        self.assertTrue(gate.get("rig"))
        self.assertIn("plan_state none", gate["cause"])

    @_fork_case("AppTrustTest")
    def test_an_active_plan_or_an_unread_one_is_not_the_rigs(self):
        for plan in ({"state": "active", "id": "pro", "read_error": None},
                     {"state": "unknown", "id": None, "read_error": "offline"}, None):
            gate = self.gate_with_plan(plan)
            self.assertFalse(gate.get("rig"), plan)
        self.assertIn("assumed, not read", self.gate_with_plan(None)["cause"])


class WindowPickTest(unittest.TestCase):
    """Run 46245369027: Cmd-N and the window shot went to a window that was not the one on screen (an all-white shot,
    the person's window still on its terminal). The pick takes an on-screen window first, then the key one."""

    @classmethod
    def setUpClass(cls):
        if cls is WindowPickTest:
            _ensure_fork_pool()


    def pick(self, windows):
        old = rb.lkr.cua
        rb.lkr.cua = lambda tool, args, timeout=90: {"structuredContent": {"windows": windows}}
        try:
            return rb.lkr.window_of(1)
        finally:
            rb.lkr.cua = old

    @_fork_case("WindowPickTest")
    def test_a_larger_off_screen_window_loses_to_the_one_on_screen(self):
        self.assertEqual(self.pick([
            {"window_id": 83, "is_on_screen": False, "bounds": {"width": 1200, "height": 800}},
            {"window_id": 72, "is_on_screen": True, "bounds": {"width": 1100, "height": 720}}]), 72)

    @_fork_case("WindowPickTest")
    def test_the_key_window_wins_among_those_on_screen(self):
        self.assertEqual(self.pick([
            {"window_id": 5, "is_on_screen": True, "bounds": {"width": 1400, "height": 900}},
            {"window_id": 6, "is_on_screen": True, "is_key": True, "bounds": {"width": 1100, "height": 720}}]), 6)

    @_fork_case("WindowPickTest")
    def test_no_on_screen_field_keeps_the_largest(self):
        self.assertEqual(self.pick([
            {"window_id": 1, "bounds": {"width": 300, "height": 200}},
            {"window_id": 2, "bounds": {"width": 1100, "height": 720}}]), 2)

    @_fork_case("WindowPickTest")
    def test_the_composer_miss_names_where_cmd_n_went(self):
        step = {"cmd_n_window": 83, "windows": [rb.window_brief(
            {"window_id": 83, "title": "", "is_on_screen": False, "bounds": {"width": 1100, "height": 720}})]}
        note = rb.windows_note(step)
        self.assertIn("window 83", note)
        self.assertIn("'on_screen': False", note)


_FORK_CLASSES.update({"CloudFirstSendTest": CloudFirstSendTest, "ReadTest": ReadTest, "CleanupTest": CleanupTest, "KeychainLocked": KeychainLocked, "AppTrustTest": AppTrustTest, "WindowPickTest": WindowPickTest})


if __name__ == "__main__":
    unittest.main()
