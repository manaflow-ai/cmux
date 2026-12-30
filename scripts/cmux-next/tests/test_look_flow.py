#!/usr/bin/env python3
"""The look's flow (look_flow.py, look-flows/*.json): picked from what a change touches, never from a flag.

    python3 -I scripts/cmux-next/tests/test_look_flow.py

The manifests' steps are also run through the capture kit's validator (cmuxterm-hq build-fleet/pr_capture/
nightly_steps.py) when a kit is on this Mac (CMUX_CAPTURE_KIT, else a cmuxterm-hq checkout beside the projects);
without one that test says so and skips.
"""
from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import types
import unittest
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parent
NEXT = HERE.parent


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


lf = load("look_flow", NEXT / "look_flow.py")
hv = load("hot_verify", NEXT / "hot-verify.py")


def kit_dir() -> Path | None:
    for candidate in (os.environ.get("CMUX_CAPTURE_KIT"),
                      Path.home() / "Projects/cmuxterm-hq-main/build-fleet/pr_capture"):
        if candidate and (Path(candidate) / "nightly_steps.py").is_file():
            return Path(candidate)
    return None


COMPOSER = ["webviews/src/agent-session/acpmux/composer/ComposerView.tsx"]
EDITED_FILES = [
    "webviews/src/agent-session/acpmux/conversation/EditedFilesCard.css",
    "webviews/src/agent-session/acpmux/conversation/conversation.css",
    "webviews/test/agent-pane-edited-side.test.ts",
]


class Manifests(unittest.TestCase):
    def test_every_shipped_manifest_is_a_flow(self):
        flows = lf.load_flows()
        self.assertTrue(flows)
        self.assertIn("composer-attachment", [flow["name"] for flow in flows])
        self.assertIn("edited-files-card", [flow["name"] for flow in flows])

    def test_schema_refuses_what_is_not_a_flow(self):
        good = json.loads((lf.FLOW_DIR / "composer-attachment.json").read_text())
        self.assertEqual(lf.problems(good), [])
        for broken, why in (({**good, "extra": 1}, "unknown key"), ({**good, "name": "Bad Name"}, "name"),
                            ({**good, "why": " "}, "why"), ({**good, "paths": []}, "paths"),
                            ({**good, "paths": ["/abs"]}, "paths"), ({**good, "steps": []}, "steps"),
                            ({**good, "steps": [{"wait": 1}]}, "shot"), ({**good, "engine": "gecko"}, "engine"),
                            ({**good, "cleanup": "x"}, "cleanup"), ({**good, "fakeHarness": "x"}, "fakeHarness"),
                            ({**good, "fakeHarness": {"name": "no id"}}, "fakeHarness"),
                            ({**good, "steps": [{"chat": {"prompt": "hi"}}, {"shot": "x"}]}, "fake harness"),
                            ([], "object")):
            with self.subTest(why=why):
                self.assertTrue(any(why in p for p in lf.problems(broken)), lf.problems(broken))

    def test_a_chat_flow_runs_on_the_fake_harness(self):
        # cmux#74932: chat-snapshot's chats named harness "claude" with no fakeHarness; the look host refused it.
        good = json.loads((lf.FLOW_DIR / "composer-attachment.json").read_text())
        chat = {**good, "steps": [{"chat": {"prompt": "hi", "harness": "claude"}}, {"shot": "x"}]}
        self.assertTrue(any("fake harness" in p for p in lf.problems(chat)))
        self.assertEqual(lf.problems({**chat, "fakeHarness": {"id": "claude"}}), [])
        self.assertEqual(lf.problems({**chat, "fakeHarness": True}), [])
        snapshot = json.loads((lf.FLOW_DIR / "chat-snapshot.json").read_text())
        self.assertEqual(snapshot["fakeHarness"], {"id": "claude"})

    def test_a_click_is_read_back_before_the_next_shot(self):
        """A click step's "ok" says the click was sent, not that it landed: cmux#77990's look clicked the
        composer chip's Remove, every step said ok, and composer-removed still showed the picture. So a flow
        reads a click's effect back with a `look` step before its next shot, and an element click waits for
        its target with a `look` first (the before copy's first read had 45 nodes, none of the page's)."""
        good = json.loads((lf.FLOW_DIR / "composer-attachment.json").read_text())
        self.assertEqual(lf.problems(good), [])
        target = {"element": {"role": "AXButton", "labelContains": "Remove"}}
        wait = {"look": {**target, "timeout": 10}}
        gone = {"look": {**target, "absent": True, "timeout": 5}}
        for steps, why in (([wait, {"click": target}, {"shot": "x"}], "read back"),
                           ([wait, {"click": target}], "read back"),
                           ([{"click": target}, gone, {"shot": "x"}], "waits for"),
                           ([{"look": {"element": {"role": "AXButton", "label": "Other"}}}, {"click": target}, gone,
                             {"shot": "x"}], "waits for")):
            with self.subTest(why=why, steps=steps):
                self.assertTrue(any(why in p for p in lf.problems({**good, "steps": steps})),
                                lf.problems({**good, "steps": steps}))
        self.assertEqual(lf.problems({**good, "steps": [wait, {"click": target}, gone, {"shot": "x"}]}), [])
        self.assertEqual(lf.problems({**good, "steps": [{"click": {"x": 3, "y": 4}}, {"look": target},
                                                        {"shot": "x"}]}), [])

    def test_an_nth_click_waits_with_an_nth_less_look_that_the_kit_takes(self):
        """The planner (click_problems) and the capture kit (nightly_steps.check_look) agree on an nth click: its
        look waits for the element without the nth, since a look counts every match and takes no nth. cmux#83647's
        look passed the planner with an nth look, then the kit refused it at capture."""
        good = json.loads((lf.FLOW_DIR / "composer-attachment.json").read_text())
        para = {"role": "AXStaticText", "labelContains": "Retry uploads"}
        after = {"look": {"element": {"role": "AXButton", "labelContains": "Add to chat"}, "timeout": 10}}
        nth_click = {"click": {"element": {**para, "nth": 1}, "count": 3}}
        ok = [{"look": {"element": para, "timeout": 10}}, nth_click, after, {"shot": "x"}]
        self.assertEqual(lf.problems({**good, "steps": ok}), [])
        nth_look = [{"look": {"element": {**para, "nth": 1}, "timeout": 10}}, nth_click, after, {"shot": "x"}]
        self.assertTrue(any("takes no nth" in p for p in lf.problems({**good, "steps": nth_look})))
        other = [{"look": {"element": {**para, "labelContains": "Other"}}}, nth_click, after, {"shot": "x"}]
        self.assertTrue(any("waits for" in p for p in lf.problems({**good, "steps": other})))
        kit = kit_dir()
        if kit is None:
            self.skipTest("no capture kit on this Mac (CMUX_CAPTURE_KIT)")
        kit_steps = load("nightly_steps_for_nth", kit / "nightly_steps.py")
        kit_steps.validate({"steps": ok})
        with self.assertRaisesRegex(ValueError, "takes no nth"):
            kit_steps.validate({"steps": nth_look})

    def test_a_broken_file_or_a_name_that_is_not_its_stem_raises_naming_the_file(self):
        good = json.loads((lf.FLOW_DIR / "composer-attachment.json").read_text())
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "other.json").write_text(json.dumps(good))
            with self.assertRaisesRegex(lf.FlowError, "other.json"):
                lf.load_flows(Path(tmp))
            Path(tmp, "other.json").write_text("{")
            with self.assertRaisesRegex(lf.FlowError, "other.json"):
                lf.load_flows(Path(tmp))

    def test_the_steps_pass_the_capture_kits_validator(self):
        kit = kit_dir()
        if kit is None:
            self.skipTest("no capture kit on this Mac (CMUX_CAPTURE_KIT)")
        steps = load("nightly_steps_for_flows", kit / "nightly_steps.py")
        for flow in lf.load_flows():
            with self.subTest(flow=flow["name"]):
                fixture = Path("/tmp/look-fixture.png")
                steps.validate({"steps": lf.materialize(flow["steps"], fixture)})
                if flow.get("cleanup"):
                    steps.validate({"steps": flow["cleanup"]})


class Selection(unittest.TestCase):
    def test_globs(self):
        self.assertTrue(lf.glob_re("a/**").fullmatch("a/b/c.ts"))
        self.assertTrue(lf.glob_re("a/*.ts").fullmatch("a/c.ts"))
        self.assertFalse(lf.glob_re("a/*.ts").fullmatch("a/b/c.ts"))
        self.assertTrue(lf.glob_re("**/x.ts").fullmatch("x.ts"))

    def test_the_composer_change_picks_the_composer_flow(self):
        flow, paths = lf.select(lf.load_flows(), ["README.md", *COMPOSER])
        self.assertEqual(flow["name"], "composer-attachment")
        self.assertEqual(paths, COMPOSER)

    def test_an_edited_files_change_picks_the_edited_files_flow(self):
        flow, paths = lf.select(lf.load_flows(), ["README.md", *EDITED_FILES])
        self.assertEqual(flow["name"], "edited-files-card")
        self.assertEqual(paths, EDITED_FILES)

    def test_a_transcript_change_looks_at_a_reply_while_it_streams(self):
        # cmux#81198 (transcript height estimates while streaming) got the generic walk: a New Tab and Settings,
        # its dark frame byte-identical before and after, so the gate could not judge it. A transcript change
        # gets a chat with history and a scripted reply (the fake agent's "ticking": a word every few ms) shot
        # while it streams and once it is in, the same on NIGHTLY's copy and with the change.
        changed = ["webviews/src/agent-session/acpmux/conversation/TurnRows.tsx",
                   "webviews/src/agent-session/acpmux/conversation/turnRowsModel.ts",
                   "webviews/src/agent-session/acpmux/model.ts"]
        flow, paths = lf.select(lf.load_flows(), ["README.md", *changed])
        self.assertIsNotNone(flow, "a transcript change picks a flow, not the generic walk")
        self.assertEqual(flow["name"], "transcript-streaming")
        self.assertEqual(paths, changed)
        steps = flow["steps"]
        sent = next(i for i, s in enumerate(steps) if s.get("type", {}).get("text", "").startswith("ticking:"))
        self.assertEqual(steps[sent + 1].get("key"), "return")
        count, ms = (int(v) for v in steps[sent]["type"]["text"][len("ticking:"):].split(":"))
        streamed = count * ms / 1000
        clock, mid = 0.0, []
        for step in steps[sent + 2:]:
            clock += float(step.get("wait", 0))
            if "shot" in step and clock < streamed:
                mid.append(step["shot"])
            elif "shot" in step:
                self.assertIn(f"tick{count - 1}", step.get("with", []))
                break
        else:
            self.fail("no shot once the scripted reply is in")
        self.assertGreaterEqual(len(mid), 2, "shots while the reply streams")
        self.assertGreaterEqual(next(s["chat"] for s in steps if "chat" in s).get("history", 0), 8)

    def test_transcript_virtualizer_and_list_files_select_transcript_streaming(self):
        changed = [
            "webviews/src/agent-session/acpmux/list/TanStackTranscript.tsx",
            "webviews/src/agent-session/acpmux/list/AnchoredList.tsx",
            "webviews/src/agent-session/acpmux/transcript/useHiddenRelease.ts",
            "webviews/src/ui/useChatVirtualizer.ts",
        ]
        flow, paths = lf.select(lf.load_flows(), ["README.md", *changed])
        self.assertIsNotNone(flow)
        self.assertEqual(flow["name"], "transcript-streaming")
        self.assertEqual(paths, changed)

    def test_no_match_is_no_flow(self):
        self.assertEqual(lf.select(lf.load_flows(), ["README.md", "rust/x.rs"]), (None, []))
        self.assertEqual(lf.select(lf.load_flows(), []), (None, []))

    def test_most_matching_paths_wins_and_a_tie_goes_to_the_first_name(self):
        def flow(name, glob):
            return {"name": name, "paths": [glob]}
        flows = [flow("aa", "a/*"), flow("bb", "b/*"), flow("cc", "b/**")]
        self.assertEqual(lf.select(flows, ["a/1", "b/1", "b/2"])[0]["name"], "bb")
        self.assertEqual(lf.select(flows, ["a/1", "b/1"])[0]["name"], "aa")

    def test_the_fixture_is_deterministic_and_a_png(self):
        with tempfile.TemporaryDirectory() as tmp:
            one = lf.fixture_png(Path(tmp, "a.png")).read_bytes()
            two = lf.fixture_png(Path(tmp, "b.png")).read_bytes()
        self.assertEqual(one, two)
        self.assertEqual(one[:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(lf.materialize({"a": ["${look:fixture}"]}, Path("/x.png")), {"a": ["/x.png"]})


class Choosing(unittest.TestCase):
    """hot-verify.py choose_flow: from the plan's changed paths, with --state winning and the walk as the fallback."""

    def args(self, state=None):
        return types.SimpleNamespace(state=state)

    def choose(self, changed, state=None, kit=None):
        with tempfile.TemporaryDirectory() as tmp:
            return hv.choose_flow(self.args(state), {"changed": changed}, kit, Path(tmp))

    def validating_kit(self):
        return types.SimpleNamespace(validate=lambda data: data["steps"])

    def test_a_composer_change_with_the_kit_runs_the_flow(self):
        flow, steps, info = self.choose(COMPOSER, kit=self.validating_kit())
        self.assertEqual(flow["name"], "composer-attachment")
        self.assertEqual(info["steps_source"], "look-flows/composer-attachment.json")
        self.assertEqual(info["matched_paths"], COMPOSER)
        self.assertEqual(info["errors"], [])
        self.assertNotIn(lf.FIXTURE_TOKEN, json.dumps(steps))

    def test_an_edited_files_change_with_the_kit_runs_the_flow(self):
        flow, steps, info = self.choose(EDITED_FILES, kit=self.validating_kit())
        self.assertEqual(flow["name"], "edited-files-card")
        self.assertEqual(info["steps_source"], "look-flows/edited-files-card.json")
        self.assertEqual(info["matched_paths"], EDITED_FILES)
        self.assertEqual(info["errors"], [])

    def test_a_chat_flow_gets_a_fake_harness_state_for_both_passes(self):
        steps = [{"chat": {"prompt": "surfaces-tour", "harness": "claude"}}, {"shot": "x"}]
        with tempfile.TemporaryDirectory() as tmp:
            state = hv.fake_chat_state(steps, Path(tmp))
            self.assertEqual(steps[0]["chat"]["harness"], "claude")
            self.assertEqual(json.loads(Path(state).read_text()), {
                "fakeHarness": {"id": "claude", "name": "Claude Code", "family": "claude"}
            })

    def test_stop_and_send_follows_the_prompt_from_queue_to_transcript(self):
        for source in ("ComposerQueue.tsx", "conversation/PendingSteer.tsx", "conversation/pendingSteerModel.ts"):
            with self.subTest(source=source):
                path = "webviews/src/agent-session/acpmux/" + source
                flow, steps, info = self.choose([path], kit=self.validating_kit())
                self.assertEqual(info["errors"], [])
                self.assertEqual(flow["name"], "stop-and-send")
                self.assertEqual([s["key"] for s in steps if "key" in s], ["return", "cmd+return"])
                self.assertFalse(next(s["chat"] for s in steps if "chat" in s)["reply"])

    def test_no_match_is_the_generic_walk(self):
        flow, steps, info = self.choose(["README.md"], kit=self.validating_kit())
        self.assertIsNone(flow)
        self.assertEqual(steps, hv.DEFAULT_WALK)
        self.assertEqual(info["steps_source"], "generic walk")
        self.assertIsNone(info["name"])

    def test_state_overrides_the_flow(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp, "s.json")
            state.write_text(json.dumps({"steps": [{"wait": 1}, {"shot": "x"}]}))
            flow, steps, info = hv.choose_flow(self.args(str(state)), {"changed": COMPOSER}, None, Path(tmp))
        self.assertIsNone(flow)
        self.assertEqual(info["steps_source"], "--state")
        self.assertEqual([next(iter(s)) for s in steps], ["wait", "shot"])

    def test_a_compare_state_runs_before_and_after(self):
        # cmux#81320: a motion-only fix (a bounce gone) has the same settled frames before and after; its --state ran
        # only with the change in, so its look could not show it. "compare": true runs the state as a flow.
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp, "s.json")
            state.write_text(json.dumps({"compare": True, "cleanup": [{"key": "cmd+a"}],
                                         "steps": [{"shot": "before"}, {"recording": "start"},
                                                   {"type": {"text": "one\ntwo"}},
                                                   {"recording": "stop", "clip": "newlines"}, {"shot": "grown"}]}))
            flow, steps, info = hv.choose_flow(self.args(str(state)), {"changed": COMPOSER},
                                               self.validating_kit(), Path(tmp))
            self.assertEqual(flow["name"], "state")
            self.assertEqual(flow["cleanup"], [{"key": "cmd+a"}])
            self.assertEqual([next(iter(s)) for s in steps], ["shot", "type", "shot"])
            self.assertEqual(steps, flow["steps"])
            self.assertEqual(info["steps_source"], "--state, before and after")
            self.assertIsNone(hv.video_refusal(flow, False))
            # Without the kit (no Recorder for the passes), or without compare, the state runs once, after.
            for kit, compare in ((None, True), (self.validating_kit(), False)):
                state.write_text(json.dumps({"compare": compare, "steps": [{"wait": 1}, {"shot": "x"}]}))
                flow, steps, info = hv.choose_flow(self.args(str(state)), {"changed": COMPOSER}, kit, Path(tmp))
                self.assertIsNone(flow)
                self.assertEqual(info["steps_source"], "--state")
            # Only recording steps: nothing to compare, said before the copy launches (not an empty pass).
            state.write_text(json.dumps({"compare": True, "steps": [{"recording": "start"},
                                                                     {"recording": "stop", "clip": "c"}]}))
            with self.assertRaisesRegex(hv.Usage, "every step is a recording step"):
                hv.choose_flow(self.args(str(state)), {"changed": COMPOSER}, self.validating_kit(), Path(tmp))

    def test_without_a_kit_a_flow_that_needs_one_falls_back_and_says_so(self):
        flow, steps, info = self.choose(COMPOSER)
        self.assertIsNone(flow)
        self.assertEqual(steps, hv.DEFAULT_WALK)
        self.assertEqual(info["name"], "composer-attachment")
        self.assertIn("needs the capture kit", info["steps_source"])

    def test_a_flow_the_kit_refuses_is_an_error_not_a_quiet_walk(self):
        def refuse(data):
            raise ValueError("no such step")
        flow, steps, info = self.choose(COMPOSER, kit=types.SimpleNamespace(validate=refuse))
        self.assertIsNone(flow)
        self.assertEqual(steps, hv.DEFAULT_WALK)
        self.assertTrue(any("refused" in error for error in info["errors"]))

    def test_a_broken_manifest_is_an_error(self):
        with unittest.mock.patch.object(lf, "load_flows", side_effect=lf.FlowError("x.json: bad")):
            flow, steps, info = self.choose(COMPOSER, kit=self.validating_kit())
        self.assertIsNone(flow)
        self.assertTrue(any("x.json" in error for error in info["errors"]))

    def test_plan_exposes_the_changed_paths(self):
        self.assertIn('out["changed"]', (NEXT / "hot-verify.py").read_text())


class PressAndVideo(unittest.TestCase):
    """The composer flow presses Remove by accessibility, and a flow look with no video is refused before it starts."""

    def test_the_composer_flow_presses_remove_by_accessibility_not_a_pixel(self):
        # cmux#77990's look (2026-12-11): a pixel click on the chip's 16x17 Remove button (opacity 0 until hovered)
        # removed nothing, and "The picture is gone" still matched the button. The kit's "press": true is its AXPress.
        flow = next(f for f in lf.load_flows() if f["name"] == "composer-attachment")
        removes = [s for s in flow["steps"] if "click" in s and "Remove" in json.dumps(s["click"])]
        self.assertEqual([s["click"].get("press") for s in removes], [True])

    def test_the_plan_names_the_flow_the_look_will_run(self):
        # The hot-verify client reads it to refuse a recorded flow look without --video before queueing anything.
        self.assertEqual(hv.planned_flow(COMPOSER), "composer-attachment")
        self.assertIsNone(hv.planned_flow(["README.md"]))
        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.object(lf, "FLOW_DIR", Path(tmp)):
            # A broken flow file the change does not touch stays the generic walk (choose_flow names it).
            with unittest.mock.patch.object(lf, "load_flows", side_effect=lf.FlowError("x.json: bad")):
                self.assertIsNone(hv.planned_flow(COMPOSER))

    def test_the_plan_names_the_flow_steps_so_the_client_routes_typing_to_the_console(self):
        # cmux#82919 (2026-12-14): chat-picture-rail types into the composer; the client saw only the flow's name,
        # queued it on an off-console session, and the look stopped at its input preflight, 1 of 36 steps.
        steps = hv.planned_flow_steps("chat-picture-rail")
        self.assertTrue(any("type" in s or "key" in s for s in steps))
        self.assertEqual(hv.planned_flow_steps(None), [])
        self.assertEqual(hv.planned_flow_steps("no-such-flow"), [])

    def test_a_flow_with_click_problems_the_change_picks_fails_the_plan_naming_them(self):
        # cmux#81349 (2026-12-13): annotation-scroll.json clicked with no look step reading the click back; the plan
        # read flow:null with no reason and the PR merged without its flow. The plan fails and names the step.
        flow = {"name": "click-unread", "why": "a click nothing reads back", "paths": ["webviews/**"],
                "steps": [{"look": {"element": {"role": "AXButton", "label": "Go"}}},
                          {"click": {"element": {"role": "AXButton", "label": "Go"}}},
                          {"shot": "after"}]}
        self.assertTrue(lf.click_problems(flow["steps"]))
        real = lf.load_flows
        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.object(lf, "FLOW_DIR", Path(tmp)), \
                unittest.mock.patch.object(lf, "load_flows", lambda: real(Path(tmp))):
            (Path(tmp) / "click-unread.json").write_text(json.dumps(flow))
            for changed in (["webviews/src/a.ts"], ["scripts/cmux-next/look-flows/click-unread.json"]):
                with self.assertRaisesRegex(hv.Usage, r"click-unread\.json: step 1: a click is read back by a look"):
                    hv.planned_flow(changed)
            self.assertIsNone(hv.planned_flow(["README.md"]))

    def test_a_flow_look_with_no_video_is_refused_before_the_copy_launches(self):
        # cmux#77990 (2026-12-11): with --no-video the look ran every step and only then failed "flow before: no
        # video and no GIF (--no-video)". It is refused before the side copy is touched.
        side = unittest.mock.Mock()
        kit = types.SimpleNamespace(validate=lambda data: data["steps"])
        args = types.SimpleNamespace(kit="k", state=None, no_video=True)
        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.object(hv, "load_kit", return_value=kit):
            with self.assertRaisesRegex(hv.Usage, "--no-video"):
                hv.look(args, Path(tmp), {"changed": COMPOSER}, side, Path(tmp), Path(tmp), {"app": {}},
                        None, 0.0)
        self.assertEqual(side.mock_calls, [])
        self.assertIsNone(hv.video_refusal(None, True))
        self.assertIsNone(hv.video_refusal({"name": "f"}, False))


class FlowPass(unittest.TestCase):
    """flow_pass with a fake kit runner: clips, GIF, shots and failures land where the receipt says."""

    def run_pass(self, results, video_ok=True, gif_why=None, no_video=False):
        flow = {"name": "f", "cleanup": [{"wait": 0}]}
        steps = [{"wait": 0}, {"shot": "a"}]
        info = {"name": "f", "matched_paths": [], "steps_source": "x", "gif": False, "errors": []}
        with tempfile.TemporaryDirectory() as tmp:
            out, scratch = Path(tmp, "out"), Path(tmp, "scratch")
            out.mkdir()

            def run(kit, steps_, pid, sock, app, work, env=None, prepared=None):
                (work / "steps").mkdir(parents=True, exist_ok=True)
                (work / "steps" / "a.png").write_bytes(b"png")
                return results

            class FakeVideo:
                running = False

                def __init__(self, folder, kit, stage, sock=None):
                    self.folder, self.stage, self.facts = folder, stage, {"window": video_ok, "display": "why"}

                def start(self, pid):
                    return 1

                def stop(self):
                    mp4 = self.folder / f"{self.stage}.mp4"
                    mp4.write_bytes(b"mp4")
                    return mp4

            def gif(mp4, dest):
                if gif_why is None:
                    dest.write_bytes(b"gif")
                return gif_why

            kit = types.SimpleNamespace(validate=lambda data: data["steps"])
            ctx = {"out": out, "kit": kit, "pid": 1, "sock": "s", "app": Path("/app"), "env": {}, "prepared": None,
                   "scratch": scratch, "no_video": no_video}
            with unittest.mock.patch.object(hv, "run_kit_steps", run), unittest.mock.patch.object(hv, "Video", FakeVideo), \
                    unittest.mock.patch.object(hv, "make_flow_gif", gif):
                got = hv.flow_pass("after", flow, steps, info, ctx)
            files = sorted(p.name for p in (out / "flow").iterdir())
        return got, info, files

    def test_a_good_pass_leaves_the_agreed_files(self):
        got, info, files = self.run_pass([{"ok": True, "name": "w"}, {"ok": True, "name": "a", "shot": "steps/a.png"}])
        self.assertEqual(files, ["after-a.png", "after.gif", "after.mp4"])
        self.assertEqual(info["errors"], [])
        self.assertTrue(info["gif"])
        self.assertEqual(got[1]["shot"], "flow/after-a.png")

    def test_a_failed_step_and_a_short_run_are_errors(self):
        _, info, _ = self.run_pass([{"ok": False, "name": "Remove it", "answer": "no such button"}])
        self.assertTrue(any("Remove it" in error for error in info["errors"]))
        self.assertTrue(any("1 of 2 steps ran" in error for error in info["errors"]))

    def test_a_clip_that_is_the_whole_display_is_withheld(self):
        _, info, files = self.run_pass([{"ok": True}, {"ok": True}], video_ok=False)
        self.assertNotIn("after.mp4", files)
        self.assertNotIn("after.gif", files)
        self.assertTrue(any("withheld" in error for error in info["errors"]))

    def test_a_gif_that_could_not_be_made_is_said_in_the_errors(self):
        _, info, files = self.run_pass([{"ok": True}, {"ok": True}], gif_why="no ffmpeg here to make a GIF")
        self.assertFalse(info["gif"])
        self.assertTrue(any("no ffmpeg" in error for error in info["errors"]))


    def test_flow_pass_surfaces_chat_turn_error_ahead_of_long_reply(self):
        long_reply = "echo: Compare the two caches:\n" + ("| a | b | c |\n" * 30)
        answer = {"chat": "c1", "expect": "row's height", "seen": False, "reply": long_reply,
                  "turns": 12, "turn": 13, "turn_error": "rate_limited: at most 5 messages in 10 seconds"}
        _, info, _ = self.run_pass([{"ok": False, "name": "A chat with history", "answer": answer}])
        err = next(e for e in info["errors"] if "A chat with history" in e)
        self.assertIn("turn=13", err)
        self.assertIn("rate_limited", err)

    def test_wrap_kit_cli_retries_rate_limited_chat_send(self):
        import subprocess
        replies = [
            subprocess.CompletedProcess([], 1, "", "rate_limited: at most 5 messages in 10 seconds"),
            subprocess.CompletedProcess([], 1, "at most 5 messages in 10 seconds", ""),
            subprocess.CompletedProcess([], 0, '{"ok": true}', ""),
        ]
        sleeps = []

        def base(cli, sock, env, args):
            return replies.pop(0)

        wrapped = hv.wrap_kit_cli(base, sleep=sleeps.append, max_retries=4, wait_s=2.5)
        got = wrapped("/bin/cmux", "/sock", {}, ["agents", "chat", "send", "c1", "--", "hello"])
        self.assertEqual(got.returncode, 0)
        self.assertEqual(sleeps, [2.5, 2.5])

    def test_wrap_kit_cli_does_not_retry_other_errors_or_commands(self):
        import subprocess
        calls = []

        def base(cli, sock, env, args):
            calls.append(args)
            return subprocess.CompletedProcess([], 1, "", "unknown chat")

        wrapped = hv.wrap_kit_cli(base, sleep=lambda _: self.fail("should not sleep"))
        got = wrapped("/bin/cmux", "/sock", {}, ["agents", "chat", "send", "c1", "--", "hello"])
        self.assertEqual(got.returncode, 1)
        self.assertEqual(len(calls), 1)

        calls.clear()

        def rate_limited(cli, sock, env, args):
            calls.append(args)
            return subprocess.CompletedProcess([], 1, "", "rate_limited")

        wrapped2 = hv.wrap_kit_cli(rate_limited, sleep=lambda _: self.fail("should not sleep"))
        got2 = wrapped2("/bin/cmux", "/sock", {}, ["agents", "chat", "read", "c1"])
        self.assertEqual(got2.returncode, 1)
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
