#!/usr/bin/env python3
"""launch-ready-profile.py reads the main thread's stacks from the time-profile export the fleet Macs write, keeps
them beside the trace, and names a stripped app's frames from its dSYM.

    python3 scripts/measure/tests/launch-ready-profile.test.py
"""

import contextlib
import importlib.util
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("launch_ready_profile", HERE.parent / "launch-ready-profile.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

APP = "/Applications/cmux NIGHTLY.app/Contents/MacOS/cmux"


class TaggedBacktraceTests(unittest.TestCase):
    def setUp(self):
        xml = (HERE / "fixtures" / "launch-ready-profile-tagged.xml").read_bytes()
        self.samples, self.others, self.images = module.parse(xml, 11153)

    def test_main_thread_samples_from_tagged_backtraces(self):
        # Three main-thread rows: one written out, one referring to it, one with its own stack. Before the fix all
        # three were dropped and the profile printed "no main-thread samples".
        self.assertEqual(len(self.samples), 3)
        self.assertEqual([s[0] for s in self.samples], [1300000000, 1301000000, 1302000000])
        self.assertEqual(self.samples[0][2][0], ("CGFontGetDescriptor", "CoreGraphics", "0x1a0000010"))
        self.assertEqual(self.samples[0][2][-1], ("0x10245f24c", "cmux", "0x10245f24c"))
        self.assertEqual(self.samples[1][2], self.samples[0][2])
        self.assertEqual(self.samples[2][2], [("objc_msgSend", "libobjcMsgSend.dylib", "0x19a000000"),
                                              ("0x10245f24c", "cmux", "0x10245f24c")])
        self.assertTrue(all(w == 1000000 for _, w, _ in self.samples))

    def test_kperf_stacks_keep_frames_images_and_references(self):
        xml = (HERE / "fixtures" / "launch-ready-profile-tagged.xml").read_bytes()
        xml = xml.replace(b"tagged-backtrace", b"kperf-bt")
        self.assertEqual(module.parse(xml, 11153), (self.samples, self.others, self.images))

    def test_frames_directly_in_stack_columns(self):
        for tag in ("tagged-backtrace", "kperf-bt"):
            with self.subTest(tag=tag):
                xml = f"""<root>
                    <row><thread id="1" fmt="Main Thread (cmux, pid: 42)"/><sample-time>1</sample-time>
                    <thread-state id="2">Running</thread-state><weight id="3">750000</weight>
                    <{tag} id="4"><frame name="draw" addr="0x20"><binary name="App" load-addr="0x10"/></frame>
                    <frame ref="5"/></{tag}></row>
                    <row><thread ref="1"/><sample-time>2</sample-time><thread-state ref="2"/>
                    <weight ref="3"/><{tag} ref="4"/></row>
                    <frame id="5" name="caller" addr="0x30"/>
                </root>"""
                counts = {}
                samples, _, images = module.parse(xml, 42, counts)
                frames = [("draw", "App", "0x20"), ("caller", "?", "0x30")]
                self.assertEqual(samples, [(1, 750000, frames), (2, 750000, frames)])
                self.assertEqual(images["App"]["load"], "0x10")
                self.assertEqual(counts["stacks"], 2)

    def test_populated_nested_backtrace_takes_precedence(self):
        xml = b"""<root><row><sample-time>1</sample-time><thread fmt="Main Thread (cmux, pid: 42)"/>
            <tagged-backtrace><frame name="summary"/><backtrace><frame name="work"/></backtrace>
            </tagged-backtrace></row></root>"""
        self.assertEqual(module.parse(xml, 42)[0], [(1, 1000000, [("work", "?", "")])])

    def test_empty_direct_stack_does_not_shadow_wrapped_stack(self):
        xml = b"""<root><backtrace id="1"><frame name="work"/></backtrace>
            <row><sample-time>1</sample-time><thread fmt="Main Thread (cmux, pid: 42)"/>
            <backtrace/><kperf-bt><backtrace ref="1"/></kperf-bt></row></root>"""
        self.assertEqual(module.parse(xml, 42)[0], [(1, 1000000, [("work", "?", "")])])

    def test_other_processes_kept_apart(self):
        self.assertEqual(self.others, [(250592458, 1000000, "simdiskimaged (478)")])

    def test_running_samples_without_frames_keep_time_but_name_no_functions(self):
        xml = b"""<root>
            <row><thread id="1" fmt="Main Thread (cmux, pid: 42)"/><sample-time>1000000</sample-time>
            <thread-state id="2">Running</thread-state><weight id="3">750000</weight>
            <tagged-backtrace id="4" fmt="private"><backtrace><sentinel/></backtrace></tagged-backtrace></row>
            <row><thread ref="1"/><sample-time>2000000</sample-time><thread-state ref="2"/>
            <weight ref="3"/><tagged-backtrace ref="4"/></row>
        </root>"""
        counts = {}
        samples, others, images = module.parse(xml, 42, counts)
        self.assertEqual(samples, [(1000000, 750000, []), (2000000, 750000, [])])
        self.assertEqual(counts["stacks"], 0)
        self.assertEqual(counts["unattributed"], 2)
        self.assertIn("tagged-backtrace/backtrace/sentinel:2", counts["stack_shapes"])
        self.assertNotIn("private", str(counts))
        self.assertEqual((others, images), ([], {}))
        marks = {"window.flush_done": 0.5, "frame.loop_1": 2.5, "first_window_frame_committed": 3.0}
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            module.report("head", samples, 0, marks, 0.1, 3.0)
        self.assertIn("phase window.flush_done..frame.loop_1 1.5 ms", out.getvalue())
        self.assertNotIn(" self ", out.getvalue())
        self.assertNotIn(" binary ", out.getvalue())

    def test_no_cpu_estimate_for_incomplete_or_nonrunning_stackless_rows(self):
        for state, weight in [("Waiting", "1000000"), ("", "1000000"), ("Running", ""),
                              ("Running", "unknown"), ("Running", "0")]:
            with self.subTest(state=state, weight=weight):
                xml = (f'<root><row><thread fmt="Main Thread (cmux, pid: 42)"/><sample-time>1</sample-time>'
                       f'<thread-state>{state}</thread-state><weight>{weight}</weight><sentinel/></row></root>')
                self.assertEqual(module.parse(xml, 42)[0], [])

    def test_images_with_their_load_address(self):
        self.assertEqual(self.images, {"cmux": {"load": "0x102300000", "uuid": "D61F3064-FA02-36DF-8B91-B1D69F7DC881"}})


class ProcessIdentityTests(unittest.TestCase):
    def test_pid_without_thread_label_suffix_in_tagged_export(self):
        xml = (HERE / "fixtures" / "launch-ready-profile-tagged.xml").read_bytes()
        xml = xml.replace(b" (cmux, pid: 11153)", b"")
        samples, others, _ = module.parse(xml, 11153)
        self.assertEqual(len(samples), 3)
        self.assertEqual(others, [(250592458, 1000000, "simdiskimaged (478)")])

    def test_pid_sources(self):
        cases = [
            ("row PID reference", "Main Thread", "", '<process><pid ref="1"/></process>', 1),
            ("thread process", "Main Thread", "<process><pid>42</pid></process>", "", 1),
            ("legacy label", "Main Thread (cmux, pid: 42)", "", "", 1),
            ("similar PID", "Main Thread (cmux, pid: 142)", "", "", 0),
            ("missing PID", "Main Thread", "", "", 0),
            ("conflicting label", "Main Thread (cmux, pid: 42)", "", "<process><pid>43</pid></process>", 0),
            ("malformed PID", "Main Thread (cmux, pid: 42)", "", "<process><pid>?</pid></process>", 0),
            ("conflicting owners", "Main Thread", "<process><pid>43</pid></process>",
             "<process><pid>42</pid></process>", 0),
            ("worker", "Other Main Thread (cmux, pid: 42)", "", "<process><pid>42</pid></process>", 0),
        ]
        for name, label, nested, process, expected in cases:
            with self.subTest(name):
                xml = (f'<root><pid id="1">42</pid><row><sample-time>1</sample-time>'
                       f'<thread fmt="{label}">{nested}</thread>{process}'
                       '<backtrace><frame name="work"/></backtrace></row></root>')
                self.assertEqual(len(module.parse(xml, 42)[0]), expected)

    def test_missing_samples_diagnose_each_filter(self):
        xml = b"""<root>
            <row><thread fmt="Main Thread (other, pid: 1)"/></row>
            <row><thread fmt="worker (cmux, pid: 42)"/></row>
            <row><thread fmt="Main Thread (cmux, pid: 42)"/></row>
            <row><thread fmt="Main Thread (cmux, pid: 42)"/><sample-time>1</sample-time>
            <backtrace/><unknown-stack fmt="private">secret</unknown-stack></row>
        </root>"""
        buf = io.StringIO()
        with mock.patch.object(module.sys, "argv", ["profile", "test.trace", '{"pid":42}', "head"]), \
                mock.patch.object(module.subprocess, "run", return_value=mock.Mock(stdout=xml)), \
                contextlib.redirect_stdout(buf), self.assertRaises(SystemExit) as exit_code:
            module.main()
        self.assertEqual(exit_code.exception.code, 0)
        self.assertEqual(buf.getvalue().strip(), "LR-PROFILE head no main-thread samples for pid 42 "
                         "rows=4 pid_rows=3 main_rows=2 timed_main_rows=1 stacks=0 "
                         "columns=thread:1,sample-time:1,backtrace:1,unknown-stack:1 stack_shapes=backtrace/empty:1")


class SavedSamplesTests(unittest.TestCase):
    """The samples file round-trips, and --samples prints the spans, the busy stretch and the dSYM's names."""

    def setUp(self):
        xml = (HERE / "fixtures" / "launch-ready-profile-tagged.xml").read_bytes()
        samples, _, images = module.parse(xml, 11153)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "head-run1.samples.json.gz")
        # Process start 1290 ms on the trace's clock: the three samples land at 10, 11 and 12 ms.
        run = {"pid": 11153, "window_on_screen": 11.5, "marks": {"main_start": 9.0, "first_window_frame_committed": 12.5}}
        module.save(self.path, samples, 1_290_000_000, 12.5 + 600, images, run, "head")

    def output(self, dsym=None):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            module.from_samples(self.path, dsym)
        return buf.getvalue().splitlines()

    def test_spans_and_busy_stretch(self):
        lines = self.output()
        self.assertIn("LR-PROFILE head phase main_start..window_on_screen 2.0 ms of 2 ms wall", lines)
        self.assertIn("LR-PROFILE head busy 10.0..12.0 ms, 2 ms wall, 3.0 ms sampled, ends 0.5 ms before the frame; "
                      "spans (ms): main_start..window_on_screen 2, window_on_screen..first_window_frame_committed 0", lines)
        self.assertIn("LR-PROFILE head self     2.0 ms CGFontGetDescriptor", lines)

    def test_stackless_samples_round_trip_beside_resolved_frames(self):
        run = {"marks": {"main_start": 2.5, "first_window_frame_committed": 3.0}, "window_on_screen": 2.0}
        samples = [(1_000_000, 800_000, []), (2_000_000, 500_000, [("work", "cmux", "0x1")])]
        module.save(self.path, samples, 0, 3, {}, run, "head")
        lines = self.output()
        self.assertIn("LR-PROFILE head total 1.3 ms sampled on the main thread, 0..3 ms", lines)
        self.assertIn("LR-PROFILE head unattributed 0.8 ms sampled without a stack", lines)
        self.assertIn("LR-PROFILE head self     0.5 ms work", lines)
        self.assertIn("LR-PROFILE head premain     0.5 ms work (cmux)", lines)

    def test_first_frame_phases(self):
        marks = {
            "main_start": 1.0,
            "window.display_done": 2.0,
            "window.flush_done": 3.0,
            "frame.loop_1": 4.0,
            "frame.loop_2": 5.0,
            "frame.loop_3": 6.0,
            "frame.loop_4": 7.0,
            "first_window_frame_committed": 8.0,
        }
        samples = [(i * 1_000_000, 1_000_000, [("work", "cmux", "0x1")]) for i in range(1, 9)]
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            module.report("head", samples, 0, marks, 1.5, 8.0)
        lines = buf.getvalue().splitlines()
        self.assertIn("LR-PROFILE head phase window.flush_done..frame.loop_1 1.0 ms of 1 ms wall", lines)
        self.assertFalse(any(" interval " in line for line in lines))

    def test_flush_to_loop_includes_interleaved_launch_marks(self):
        marks = {
            "window.ordered_front": 1.0, "window.display_done": 2.0, "window.flush_done": 3.0,
            "first_window_flushed": 4.0, "frame.loop_1": 9.0, "first_window_frame_committed": 10.0,
        }
        samples = [(i * 1_000_000, 1_000_000, [("work", "cmux", "0x1"), ("caller", "cmux", "0x2")])
                   for i in range(1, 11)]
        run = {"window_on_screen": 6.0, "marks": marks}
        module.save(self.path, samples, 0, 10, {}, run, "head")
        lines = self.output()
        self.assertIn("LR-PROFILE head total 10.0 ms sampled on the main thread, 0..10 ms", lines)
        self.assertIn("LR-PROFILE head phase window.ordered_front..window.display_done 1.0 ms of 1 ms wall", lines)
        self.assertIn("LR-PROFILE head phase first_window_flushed..window_on_screen 2.0 ms of 2 ms wall", lines)
        self.assertIn("LR-PROFILE head interval window.flush_done..frame.loop_1 6.0 ms of 6 ms wall", lines)
        self.assertIn("LR-PROFILE head span window.flush_done..frame.loop_1 self     6.0 ms work", lines)
        self.assertIn("LR-PROFILE head span window.flush_done..frame.loop_1 incl     6.0 ms caller", lines)

    def test_names_from_the_dsym_symbol_table(self):
        # 0x10245f24c is the call's return address: 0x10015f24b at the link address, inside the first symbol.
        nm = os.path.join(self.tmp.name, "llvm-nm")
        Path(nm).write_text("#!/bin/sh\nprintf '%s\\n' '0000000100150000 T _$s4cmux11AppDelegateC6launchyyF' "
                            "'000000010015f24c t _next' '0000000100160000 T _end'\n")
        os.chmod(nm, 0o755)
        which = module.shutil.which
        module.shutil.which = lambda name: None  # the nm path, also on a Mac where atos is found
        os.environ["LLVM_NM"] = nm
        try:
            lines = self.output(os.path.join(self.tmp.name, "cmux.app.dSYM"))
        finally:
            module.shutil.which = which
            del os.environ["LLVM_NM"]
        self.assertIn("LR-PROFILE head cmux image D61F3064-FA02-36DF-8B91-B1D69F7DC881 at 0x102300000", lines)
        self.assertIn("LR-PROFILE head incl     3.0 ms $s4cmux11AppDelegateC6launchyyF", lines)

    def test_names_the_framework_frames_from_a_folder_of_dsyms(self):
        # Since the stub executable (cmux#44204) the app's code is CmuxNextApp.framework, a dylib linked at 0:
        # a frame at load + 0x163a420 is a return address inside the symbol at 0x163a400.
        folder = Path(self.tmp.name, "Release")
        dwarf = folder / "CmuxNextApp.framework.dSYM" / "Contents" / "Resources" / "DWARF" / "CmuxNextApp"
        dwarf.parent.mkdir(parents=True)
        dwarf.write_bytes(b"")
        nm = os.path.join(self.tmp.name, "llvm-nm")
        Path(nm).write_text("#!/bin/sh\nprintf '%s\\n' '0000000000001000 T _first' "
                            "'000000000163a400 T _$s11CmuxNextApp14LaunchWarmupV5startyyFZ' '000000000163b000 T _end'\n")
        os.chmod(nm, 0o755)
        images = {"cmux": {"load": "0x100390000", "uuid": "A"}, "CmuxNextApp": {"load": "0x106f80000", "uuid": "B"}}
        samples = [(1, 1, [("0x1085ba420", "?", "0x1085ba420"), ("0x1085ba424", "?", "0x1085ba424"),
                           ("0x100390de0", "?", "0x100390de0")])]
        which = module.shutil.which
        module.shutil.which = lambda name: None
        os.environ["LLVM_NM"] = nm
        try:
            named = module.symbolicate(samples, images, str(folder))
        finally:
            module.shutil.which = which
            del os.environ["LLVM_NM"]
        frames = named[0][2]
        self.assertEqual(frames[0][:2], ("$s11CmuxNextApp14LaunchWarmupV5startyyFZ", "CmuxNextApp"))  # the leaf, as is
        self.assertEqual(frames[1][:2], ("$s11CmuxNextApp14LaunchWarmupV5startyyFZ", "CmuxNextApp"))  # a caller, one back
        self.assertEqual(frames[2], ("0x100390de0", "?", "0x100390de0"))  # the stub: no dSYM for it in the folder

if __name__ == "__main__":
    unittest.main()
