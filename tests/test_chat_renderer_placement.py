#!/usr/bin/env python3
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/measure/chat-renderer-placement.py"
SPEC = importlib.util.spec_from_file_location("chat_renderer_placement", SCRIPT)
PROBE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROBE)


def page(browser, tab, *clients):
    return {"browser": browser, "owner": {"tab": tab} if tab else None, "renderer_clients": clients}


def helper(client, pid):
    return {"client": client, "pid": pid}


class SignedNightlyTests(unittest.TestCase):
    def test_verifies_seal_and_developer_id_before_reading_code_hash(self):
        app = Path("/Applications/cmux NIGHTLY.app")
        cdhash = "abc1234567" * 4
        display = SimpleNamespace(stderr=f"Identifier={PROBE.NIGHTLY_ID}\nTeamIdentifier={PROBE.NIGHTLY_TEAM}\nCDHash={cdhash}\n")
        with patch.object(PROBE.subprocess, "run", side_effect=[Mock(), Mock(), display]) as run:
            self.assertEqual(PROBE.signed_nightly(app), {"bundle_id": PROBE.NIGHTLY_ID, "team_id": PROBE.NIGHTLY_TEAM,
                                                        "cdhash": cdhash})
        args = [call.args[0] for call in run.call_args_list]
        self.assertEqual(args[0], ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)])
        self.assertEqual(args[1], ["/usr/bin/codesign", "--verify", "-R=" + PROBE.NIGHTLY_REQUIREMENT, str(app)])
        self.assertTrue(all(call.kwargs["check"] for call in run.call_args_list))

    def test_rejects_invalid_or_incomplete_signature(self):
        with patch.object(PROBE.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "codesign", stderr="invalid seal")):
            with self.assertRaisesRegex(RuntimeError, "invalid seal"):
                PROBE.signed_nightly(Path("Nightly.app"))
        with patch.object(PROBE.subprocess, "run", return_value=SimpleNamespace(stderr="Signature=adhoc\n")):
            with self.assertRaisesRegex(RuntimeError, "no matching bundle ID"):
                PROBE.signed_nightly(Path("Nightly.app"))

    def test_rejects_different_signed_copy_before_launch(self):
        signature = {"cdhash": "installed"}
        source, root, copy = Path("original.app"), Path("scratch"), Path("scratch/original.app")
        copier = Mock(return_value=copy)
        with patch.object(PROBE, "signed_nightly", side_effect=[{"cdhash": "different"}, signature]) as verify:
            with self.assertRaisesRegex(RuntimeError, "does not match"):
                PROBE.verify_copy(copier, source, root, signature)
            self.assertEqual(PROBE.verify_copy(copier, source, root, signature), copy)
        self.assertTrue(all(call.args == (copy,) for call in verify.call_args_list))

    def test_explicit_candidate_does_not_fall_back_to_an_install(self):
        with tempfile.TemporaryDirectory() as root:
            app = Path(root) / "Explicit Nightly.app"
            contents = app / "Contents"
            with patch.object(PROBE, "signed_nightly", side_effect=RuntimeError("invalid seal")) as verify:
                with self.assertRaisesRegex(RuntimeError, "explicit Nightly candidate"):
                    PROBE.run(Mock(), Mock(), {}, app)
                verify.assert_not_called()
                contents.mkdir(parents=True)
                (contents / "Info.plist").write_bytes(b"")
                with self.assertRaisesRegex(RuntimeError, "invalid seal"):
                    PROBE.run(Mock(), Mock(), {}, app)
                verify.assert_called_once_with(app)

    def test_signed_candidate_commit_must_match_before_launch(self):
        expected = "a123456789" * 4
        with tempfile.TemporaryDirectory() as root, patch.object(PROBE, "signed_nightly", return_value={}):
            app = Path(root) / "Candidate.app"
            (app / "Contents").mkdir(parents=True)
            info_path = app / "Contents/Info.plist"
            fleet, smoke = Mock(), Mock()
            for mismatched in ("b123456789" * 4, "a12345", "unknown"):
                with self.subTest(mismatched=mismatched):
                    info_path.write_bytes(plistlib.dumps({"CMUXCommit": mismatched}))
                    with self.assertRaisesRegex(RuntimeError, "signed Nightly has CMUXCommit"):
                        PROBE.run(fleet, smoke, {}, app, expected_commit=expected)
            fleet.load.assert_not_called()
            smoke.live_copies.assert_not_called()

            info_path.write_bytes(plistlib.dumps({"CMUXCommit": expected[:7], "CFBundleVersion": "1"}))
            with self.assertRaisesRegex(RuntimeError, "Nightly does not bundle acpmux"):
                PROBE.run(fleet, smoke, {}, app, expected_commit=expected)

    def test_dmg_requires_a_full_expected_app_commit(self):
        for commit_args, message in (([], "--dmg requires --expected-app-commit"),
                                     (["--expected-app-commit", "a" * 7], "full 40-character")):
            with self.subTest(commit_args=commit_args), patch("sys.stderr", new_callable=io.StringIO) as stderr:
                with self.assertRaises(SystemExit) as thrown:
                    PROBE.main(["--dmg", "sha256:" + "a" * 64, *commit_args])
                self.assertEqual(thrown.exception.code, 2)
                self.assertIn(message, stderr.getvalue())

    def test_digest_is_validated_and_mount_is_detached_when_probe_fails(self):
        smoke = Mock()
        with patch.object(PROBE.subprocess, "run") as command:
            with self.assertRaisesRegex(ValueError, "64 lowercase hex"):
                with PROBE.mounted_nightly("https://example.invalid/candidate.dmg", smoke):
                    self.fail("must not mount unpinned input")
            command.assert_not_called()

            digest = "a" * 64
            with self.assertRaisesRegex(RuntimeError, "probe failed"):
                with PROBE.mounted_nightly("sha256:" + digest, smoke) as app:
                    self.assertEqual(app.name, "cmux NIGHTLY.app")
                    self.assertEqual(app.parent.name, "mount")
                    raise RuntimeError("probe failed")
            fetch, attach = [call.args[0] for call in command.call_args_list]
            self.assertIn(digest, fetch)
            self.assertIn("-readonly", attach)
            self.assertIn("-noautoopen", attach)
            mount = Path(attach[attach.index("-mountpoint") + 1])
            smoke.forget_apps.assert_called_once_with(mount)
            smoke.detach.assert_called_once_with(mount)

    def test_failed_attach_still_cleans_up_a_partial_mount(self):
        smoke = Mock()
        failure = subprocess.TimeoutExpired("hdiutil attach", 120)
        with patch.object(PROBE.subprocess, "run", side_effect=[None, failure]) as command:
            with self.assertRaises(subprocess.TimeoutExpired):
                with PROBE.mounted_nightly("sha256:" + "a" * 64, smoke):
                    self.fail("must not open a candidate from a failed attach")
        attach = command.call_args.args[0]
        mount = Path(attach[attach.index("-mountpoint") + 1])
        smoke.forget_apps.assert_called_once_with(mount)
        smoke.detach.assert_called_once_with(mount)

    def test_failed_digest_fetch_never_mounts(self):
        failure = subprocess.CalledProcessError(1, "store_fetch")
        with patch.object(PROBE.subprocess, "run", side_effect=failure) as command:
            with self.assertRaises(subprocess.CalledProcessError):
                with PROBE.mounted_nightly("sha256:" + "a" * 64, Mock()):
                    self.fail("must not mount an unverified image")
            command.assert_called_once()


class PlacementTests(unittest.TestCase):
    def placement(self, pages, helpers, **tabs):
        return PROBE.placement({"pages": pages, "helpers": helpers}, {"long": "L", "short": "S", **tabs})

    def test_both_need_their_own_page_process(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20)], [helper(10, 100), helper(20, 200)])
        self.assertTrue(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["short"]["pid"], 200)

    def test_other_page_in_same_pid_counts_even_if_owner_is_missing(self):
        pages = [page(1, "L", 10), page(2, "S", 20), page(3, None, 10)]
        result = self.placement(pages, [helper(10, 100), helper(20, 200)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["long"]["state"], "cohosted")
        self.assertEqual(result["tabs"]["long"]["other_browsers"], [3])

    def test_distinct_client_ids_dont_prove_distinct_pids(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20)], [helper(10, 100), helper(20, 100)])
        self.assertFalse(result["pair_exclusive"])

    def test_missing_and_ambiguous_attribution_report_different_states(self):
        result = self.placement([page(1, "L", 10)], [helper(10, 100), helper(10, 101)], peer1="P")
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["short"]["state"], "unloaded")
        self.assertEqual(result["tabs"]["peer1"]["state"], "unloaded")
        self.assertEqual(result["tabs"]["long"]["state"], "unattributed")

    def test_nonpositive_pid_and_multiple_clients_are_not_proof(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20, 21)], [helper(10, -1), helper(20, 200)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["long"]["state"], "unattributed")
        self.assertEqual(result["tabs"]["short"]["state"], "unattributed")

    def test_several_clients_in_one_pid_attribute_the_page(self):
        # cmux-ci step 18c063f6: the short tab had clients [6, 13] and came back unattributed.
        result = self.placement([page(1, "L", 10), page(2, "S", 20, 21)],
                                [helper(10, 100), helper(20, 200), helper(21, 200)])
        self.assertTrue(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["short"]["pid"], 200)
        self.assertEqual(result["unattributed_browsers"], [])

    def test_clients_in_different_pids_report_split(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20, 21)],
                                [helper(10, 100), helper(20, 200), helper(21, 201)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["short"], {"state": "split", "browser": 2, "clients": (20, 21),
                                                   "pids": [200, 201]})

    def test_several_clients_cohosted_with_another_page(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20, 21)],
                                [helper(10, 100), helper(20, 100), helper(21, 100)])
        self.assertEqual(result["tabs"]["short"]["state"], "cohosted")
        self.assertEqual(result["tabs"]["short"]["other_browsers"], [1])

    def test_unattributed_third_page_makes_pair_isolation_unproven(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20), page(3, None)],
                                [helper(10, 100), helper(20, 200)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["unattributed_browsers"], [3])
        self.assertEqual(result["tabs"]["short"]["state"], "unproven")


class PlacementExitTests(unittest.TestCase):
    def test_only_two_exclusive_phases_pass_and_all_diagnostics_are_printed(self):
        loaded = {role: {"state": "exclusive"} for role in PROBE.ROLES}
        exclusive = {"pair_exclusive": True, "streams_advanced": True, "tabs": loaded}
        cohosted = {**exclusive, "pair_exclusive": False, "tabs": {"long": {"state": "cohosted"}}}
        unproven = {**exclusive, "pair_exclusive": False, "tabs": {"long": {"state": "unproven"}}}
        not_streaming = {**exclusive, "streams_advanced": False}
        missing_peer = {**exclusive, "tabs": {**loaded, "peer3": {"state": "unloaded"}}}
        for phases, error in (
            ({"pair": exclusive, "all_tabs": exclusive}, None),
            ({"pair": cohosted, "all_tabs": exclusive}, "renderer isolation not proven in: pair"),
            ({"pair": exclusive, "all_tabs": unproven}, "renderer isolation not proven in: all_tabs"),
            ({"pair": cohosted, "all_tabs": unproven}, "renderer isolation not proven in: pair, all_tabs"),
            ({"pair": exclusive}, "four live peer streams not proven in: all_tabs"),
            ({"pair": not_streaming, "all_tabs": exclusive}, "four live peer streams not proven in: pair"),
            ({"pair": exclusive, "all_tabs": not_streaming}, "four live peer streams not proven in: all_tabs"),
            ({"pair": exclusive, "all_tabs": missing_peer}, "expected chat pages not attributed: peer3"),
        ):
            with self.subTest(phases=phases), patch.object(PROBE.sys, "platform", "darwin"), \
                    patch.object(PROBE.importlib.util, "module_from_spec") as loader, \
                    patch.object(PROBE.importlib.util, "spec_from_file_location"), \
                    patch.object(PROBE, "run", side_effect=lambda _fleet, _smoke, receipt, _app, **_kw: receipt.update(phases)), \
                    patch("sys.stdout", new_callable=io.StringIO) as stdout:
                loader.return_value.fleet_refusal.return_value = None
                self.assertEqual(PROBE.main([]), int(bool(error)))
                receipt = json.loads(stdout.getvalue())
                self.assertEqual(receipt["policy"], "stock")
                for phase, diagnostic in phases.items():
                    self.assertEqual(receipt[phase], diagnostic)
                self.assertEqual(receipt.get("error"), error)


class ReservationTests(unittest.TestCase):
    def test_same_browser_must_report_a_new_loaded_document(self):
        old = {"browser": 7, "document": 12}
        new = {**old, "document": 13}
        unavailable = PROBE.RPCError(PROBE.RESERVATION_METHOD, {"code": "unavailable"})
        evidence = {}
        with patch.object(PROBE, "rpc", side_effect=[old, {**old, "accepted": True}, unavailable, old, new]) as rpc, \
                patch.object(PROBE.time, "sleep"), patch.object(PROBE, "wait_for_renderer", return_value=7):
            PROBE.reserve_renderer("/scratch/socket", "long", "tab-id", "session-id", 7, evidence)
        self.assertEqual(evidence, {"browser": 7, "before_document": 12, "after_document": 13})
        self.assertEqual(rpc.call_args_list[1].args[2], {"action": "isolate", "tab": "tab-id", "session": "session-id", **old})

    def test_does_not_treat_an_unchanged_document_as_a_reload(self):
        with patch.object(PROBE, "rpc", return_value={"browser": 7, "document": 12}), \
                patch.object(PROBE.time, "monotonic", side_effect=iter(range(20))), patch.object(PROBE.time, "sleep"):
            with self.assertRaisesRegex(RuntimeError, "did not report a new loaded document"):
                PROBE.wait_for_document("/scratch/socket", "long", {}, 7, previous=12, timeout=3)

    def test_refuses_a_replacement_browser_or_document_regression(self):
        for state, reason in (({"browser": 8, "document": 13}, "browser changed"),
                              ({"browser": 7, "document": 11}, "invalid document")):
            with self.subTest(state=state), patch.object(PROBE, "rpc", return_value=state):
                with self.assertRaisesRegex(RuntimeError, reason):
                    PROBE.wait_for_document("/scratch/socket", "long", {}, 7, previous=12)

    def test_refuses_mismatched_reload_acknowledgement(self):
        with patch.object(PROBE, "wait_for_document", return_value=12) as document, \
                patch.object(PROBE, "rpc", return_value={"browser": 8, "document": 12, "accepted": True}):
            with self.assertRaisesRegex(RuntimeError, "not accepted for the loaded document"):
                PROBE.reserve_renderer("/scratch/socket", "long", "tab-id", "session-id", 7, {})
        document.assert_called_once()

    def test_fixture_is_disabled_if_a_reservation_fails(self):
        chats = {role: {"session": role} for role in PROBE.ROLES}
        gate = []

        def rpc(_path, method, args, **_kwargs):
            if method == "action.run":
                return args["args"]["session"]
            self.assertEqual(method, "perf.probes.enable")
            gate.append(args["on"])
            return {"enabled": args["on"]}

        with patch.object(PROBE, "rpc", side_effect=rpc), patch.object(PROBE, "wait_for_renderer", return_value=7), \
                patch.object(PROBE, "reserve_renderer", side_effect=RuntimeError("reservation refused")):
            with self.assertRaisesRegex(RuntimeError, "reservation refused"):
                PROBE.read_tabs("/scratch/socket", SimpleNamespace(find_tab=lambda result: result), chats,
                                {"policy": "reserve-measured"}, Mock(), Mock())
        self.assertEqual(gate, [True, False])


class StreamingTests(unittest.TestCase):
    def test_only_exact_peer_session_ids_count(self):
        peers = dict(zip(PROBE.PEERS, ("one", "two", "three", "four")))
        rows = [{"sessionId": sid, "status": "running", "lastSeq": 10}
                for sid in ("one", "two", "two", "four", "unrelated")]
        acp = Mock()
        acp.call.return_value = {"rows": rows}
        result = PROBE.peer_snapshot(acp, peers)
        acp.call.assert_called_once_with("_acpmux/info", {"sessionIds": list(peers.values()), "row": True})
        self.assertEqual(result, {
            "peer1": {"status": "running", "seq": 10},
            "peer2": {"status": "ambiguous", "seq": None},
            "peer3": {"status": "missing", "seq": None},
            "peer4": {"status": "running", "seq": 10},
        })

    def test_all_four_must_keep_running_and_make_progress(self):
        before = {role: {"status": "running", "seq": 10} for role in PROBE.PEERS}
        after = {role: {"status": "running", "seq": 11} for role in PROBE.PEERS}
        self.assertTrue(PROBE.streams_advanced(before, after))
        for state in ({"status": "idle", "seq": 11}, {"status": "queued", "seq": 11},
                      {"status": "running", "seq": 10}, {"status": "running", "seq": True}):
            with self.subTest(state=state):
                self.assertFalse(PROBE.streams_advanced(before, {**after, "peer2": state}))
        del after["peer3"]
        self.assertFalse(PROBE.streams_advanced(before, after))

    def test_starts_four_bounded_prompts_before_considering_load_ready(self):
        peers = {role: f"session-{role}" for role in PROBE.PEERS}
        daemon = SimpleNamespace(acpmux="/scratch/acpmux", root="/scratch", env=lambda: {"ACPMUX_SOCKET": "/scratch/socket"})
        before = {role: {"status": "running", "seq": 10} for role in peers}
        after = {role: {"status": "running", "seq": 12} for role in peers}
        evidence = {}
        with patch.object(PROBE.subprocess, "run") as send, patch.object(PROBE.time, "sleep"), \
                patch.object(PROBE, "peer_snapshot", side_effect=[before, after]) as snapshot:
            PROBE.start_peers(daemon, object(), peers, 300, evidence)
        self.assertEqual([call.args[0] for call in send.call_args_list],
                         [[daemon.acpmux, "send", "--no-wait", sid, "stream: 300"] for sid in peers.values()])
        self.assertTrue(all(call.kwargs["env"] == daemon.env() and call.kwargs["timeout"] == 15
                            for call in send.call_args_list))
        self.assertEqual(snapshot.call_count, 2)
        self.assertEqual(evidence["startup"], {"before": before, "after": after})

    def test_waits_for_the_exact_page_to_gain_a_live_renderer(self):
        reports = [
            {"pages": [page(1, "other", 10)], "helpers": [helper(10, 100)]},
            {"pages": [page(2, "target", 20)], "helpers": [helper(20, 0)]},
            {"pages": [page(2, "target", 20)], "helpers": [helper(20, 200)]},
        ]
        with patch.object(PROBE, "rpc", side_effect=reports) as read, patch.object(PROBE.time, "sleep"):
            self.assertEqual(PROBE.wait_for_renderer("/scratch/socket", "long", "target"), 2)
        self.assertEqual(read.call_count, 3)

    def test_renderer_timeout_distinguishes_missing_page_from_missing_pid(self):
        for pages, diagnostic in (
            ([page(1, "other", 10), page(2, None, 20)],
             "owned browsers=[]; unowned pages=1; owned clients=[]; live owned clients=[]"),
            ([page(1, "other", 10), page(2, "target", 20)],
             "owned browsers=[2]; unowned pages=0; owned clients=[20]; live owned clients=[]"),
            ([page(1, "target", 10), page(2, "target", 20)],
             "owned browsers=[1, 2]; unowned pages=0; owned clients=[10, 20]; live owned clients=[10]"),
        ):
            report = {"pages": pages, "helpers": [helper(10, 100), helper(20, 0)]}
            with self.subTest(pages=pages), patch.object(PROBE, "rpc", return_value=report), \
                    patch.object(PROBE.time, "sleep"), patch.object(PROBE.time, "monotonic", side_effect=[0, 1, 2, 3]):
                with self.assertRaisesRegex(RuntimeError, "long tab never reported a live renderer after focus") as failure:
                    PROBE.wait_for_renderer("/scratch/socket", "long", "target", timeout=3)
                self.assertIn(diagnostic, str(failure.exception))

    def test_hydrates_each_tab_before_snapshot_and_returns_to_composer(self):
        chats = {role: {"session": role} for role in PROBE.ROLES}
        events = []

        def rpc(_path, method, args, **_kwargs):
            if method == "action.run":
                role = args["args"]["session"]
                events.append((role, args.get("focus")))
                return role
            if args["interval_ms"] == 0:
                events.append("renderer")
            return {"helpers": [], "pages": []}

        def read_peers():
            events.append("peer snapshot")
            return {role: {"status": "running", "seq": len(events)} for role in PROBE.PEERS}

        def wait_for_renderer(_path, role, tab):
            self.assertEqual(role, tab)
            events.append(("live", role))
            return list(PROBE.ROLES).index(role) + 1

        receipt = {}
        with patch.object(PROBE, "rpc", side_effect=rpc), \
                patch.object(PROBE, "wait_for_renderer", side_effect=wait_for_renderer):
            PROBE.read_tabs("/scratch/socket", SimpleNamespace(find_tab=lambda result: result), chats, receipt,
                            lambda: events.append("start peers"), read_peers)
        pair = ("long", "short", "composer")
        pair_focus = [event for role in pair for event in ((role, True), ("live", role))]
        peer_focus = [event for role in PROBE.PEERS for event in ((role, True), ("live", role))]
        bracket = ["peer snapshot", "renderer", "peer snapshot"]
        self.assertEqual(events, [*((role, False) for role in pair), *pair_focus, "start peers", *bracket,
                                  *((role, False) for role in PROBE.PEERS), *peer_focus,
                                  ("composer", True), ("live", "composer"), *bracket])
        self.assertEqual(set(receipt["focused_browsers"]), set(PROBE.ROLES))
        self.assertTrue(receipt["pair"]["streams_advanced"])
        self.assertTrue(receipt["all_tabs"]["streams_advanced"])

    def test_standin_emits_chunks_and_stops_at_the_time_bound(self):
        here = SCRIPT.parent / "chats-felt-fleet.py"
        spec = importlib.util.spec_from_file_location("chats_felt_fleet", here)
        fleet = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fleet)
        fake = Mock()
        fallback = fake.handle_prompt
        fake.prompt_text.side_effect = lambda params: params["prompt"]

        def run_prompts():
            fake.handle_prompt(1, {"sessionId": "peer", "prompt": "stream: 1"})
            fake.handle_prompt(2, {"sessionId": "peer", "prompt": "stream: 301"})

        fake.main.side_effect = run_prompts
        with patch.object(fleet, "load", return_value=fake), patch.object(fleet.time, "sleep"), \
                patch.object(fleet.time, "monotonic", side_effect=[0, 0, 0.1, 1]):
            fleet.run_agent()
        self.assertEqual([(call.args[0], call.args[1]["sessionUpdate"]) for call in fake.update.call_args_list],
                         [("peer", "agent_message_chunk"), ("peer", "agent_message_chunk")])
        fake.send.assert_called_once_with({"jsonrpc": "2.0", "id": 1, "result": {"stopReason": "end_turn"}})
        fallback.assert_called_once_with(2, {"sessionId": "peer", "prompt": "stream: 301"})


if __name__ == "__main__":
    unittest.main()
