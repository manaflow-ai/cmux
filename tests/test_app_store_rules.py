#!/usr/bin/env python3
"""scripts/cmux-next/check-app-store-rules.py finds what App Store Connect rejects after upload.

cmux INTERNAL builds failed Apple processing on 2026-10-20 with ITMS-90626: an App Intent
description said "transcribed on this iPhone". The checker runs on the source tree (pre-push gate,
cmux-next checks) and on the built app (testflight-build.sh, the INTERNAL builder before signing).
This test runs it on app bundles shaped like Xcode's output, on source trees, and on this checkout.
"""
from __future__ import annotations

import functools
import json
import multiprocessing
import os
import plistlib
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "scripts/cmux-next/check-app-store-rules.py"

CLEAN_INFO = {
    "CFBundleExecutable": "CmuxMobileApp",
    "NSMicrophoneUsageDescription": "Record audio messages for Chief and your agents.",
    "NSSpeechRecognitionUsageDescription": "Turn your voice notes into text on this device.",
    "NSLocalNetworkUsageDescription": "Connect directly to your Mac on this network.",
    "UIBackgroundModes": ["audio"],
    "UIDeviceFamily": [1],
}


def actions(description: str, phrase: str = "Call Chief in ${applicationName}") -> dict:
    return {
        "actions": {
            "RecordChiefVoiceNoteIntent": {
                "identifier": "RecordChiefVoiceNoteIntent",
                "fullyQualifiedTypeName": "CmuxMobileApp.RecordChiefVoiceNoteIntent",
                "title": {"key": "Record Voice Note for Chief"},
                "descriptionMetadata": {"descriptionText": {"key": description}},
            }
        },
        "autoShortcuts": [{
            "actionIdentifier": "RecordChiefVoiceNoteIntent",
            "phraseTemplates": [{"key": phrase}],
            "shortTitle": {"key": "Voice Note for Chief"},
            "systemImageName": "waveform",
        }],
        "generator": {"name": "xcode-tools", "version": "17F113"},
    }


def make_app(root: Path, *, description: str = "It is transcribed on this device.", info: dict | None = None,
             binary: bytes = b"_OBJC_CLASS_$_AVAudioApplication _OBJC_CLASS_$_SFSpeechRecognizer",
             phrase: str = "Call Chief in ${applicationName}", tables: dict[str, dict[str, str]] | None = None) -> Path:
    app = root / "CmuxMobileApp.app"
    (app / "Metadata.appintents").mkdir(parents=True)
    (app / "Metadata.appintents/extract.actionsdata").write_text(json.dumps(actions(description, phrase)))
    (app / "Info.plist").write_bytes(plistlib.dumps(CLEAN_INFO if info is None else info))
    (app / "CmuxMobileApp").write_bytes(binary)
    for rel, table in (tables or {}).items():
        (app / rel).parent.mkdir(parents=True, exist_ok=True)
        (app / rel).write_bytes(plistlib.dumps(table, fmt=plistlib.FMT_BINARY))
    return app


def make_source(root: Path, intents: str, project_props: str) -> Path:
    (root / "cmux-next-ios/App").mkdir(parents=True)
    (root / "cmux-next-ios/App/ChiefVoiceIntents.swift").write_text(intents)
    (root / "cmux-next-ios/project.yml").write_text(
        "targets:\n  CmuxMobileApp:\n    type: application\n    info:\n      path: App/Info.plist\n      properties:\n"
        + "".join(f"        {line}\n" for line in project_props.strip().splitlines()))
    return root


INTENTS = '''import AppIntents
// App Intents for the iPhone Action Button (a comment: Apple never reads it).
struct RecordChiefVoiceNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Voice Note for Chief"
    static let description = IntentDescription("%s")
}
struct Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RecordChiefVoiceNoteIntent(), phrases: ["Voice note for Chief in \\(.applicationName)"%s],
                    shortTitle: "Voice Note for Chief", systemImageName: "waveform")
    }
}
'''
PROPS = """
NSMicrophoneUsageDescription: Record audio messages for Chief and your agents.
NSLocalNetworkUsageDescription: Connect directly to your Mac on this network.
UIBackgroundModes: [audio]
"""


def check(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, "-I", str(CHECKER), *args], capture_output=True, text=True)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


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


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class BuiltApp(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    @_fork_case
    def test_the_rejected_description_is_refused(self) -> None:
        result = check("--app", str(make_app(self.root, description="It is transcribed on this iPhone and sent to your Chief.")))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('90626-reserved-term: "iPhone"', result.stdout)

    @_fork_case
    def test_a_clean_app_passes(self) -> None:
        result = check("--app", str(make_app(self.root)))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case
    def test_a_private_framework_path_is_refused(self) -> None:
        binary = b"_OBJC_CLASS_$_AVAudioApplication /System/Library/PrivateFrameworks/ChatKit.framework"
        result = check("--app", str(make_app(self.root, binary=binary)))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("CmuxMobileApp: 2.5.1-private-framework", result.stdout)

    @_fork_case
    def test_every_reserved_term_class_is_refused(self) -> None:
        for text in ("Ask Siri to call Chief", "Open on your Mac", "Works on iPad", "Sync with iCloud", "Built for Apple"):
            with self.subTest(text=text), tempfile.TemporaryDirectory() as tmp:
                result = check("--app", str(make_app(Path(tmp), description=text)))
                self.assertEqual(result.returncode, 1, text)

    @_fork_case
    def test_words_that_contain_a_term_pass(self) -> None:
        result = check("--app", str(make_app(self.root, description="Machine notes, pineapple, Macro tasks")))
        self.assertEqual(result.returncode, 0, result.stdout)

    @_fork_case
    def test_a_translation_is_checked_in_every_language(self) -> None:
        tables = {"ja.lproj/Localizable.strings": {"It is transcribed on this device.": "このiPhoneで文字起こしされます。"}}
        result = check("--app", str(make_app(self.root, tables=tables)))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("ja.lproj/Localizable.strings [ja]", result.stdout)

    @_fork_case
    def test_app_shortcuts_strings_are_checked(self) -> None:
        tables = {"de.lproj/AppShortcuts.strings": {"Call Chief in ${applicationName}": "Chief auf dem iPhone anrufen ${applicationName}"}}
        result = check("--app", str(make_app(self.root, tables=tables)))
        self.assertEqual(result.returncode, 1, result.stdout)

    @_fork_case
    def test_a_phrase_without_the_app_name_is_refused(self) -> None:
        result = check("--app", str(make_app(self.root, phrase="Call my Chief")))
        self.assertIn("90626-phrase-app-name", result.stdout)

    @_fork_case
    def test_a_missing_purpose_string_is_refused(self) -> None:
        info = {k: v for k, v in CLEAN_INFO.items() if k != "NSSpeechRecognitionUsageDescription"}
        result = check("--app", str(make_app(self.root, info=info)))
        self.assertEqual(result.returncode, 1)
        self.assertIn("90683-purpose-string: uses SFSpeechRecognizer", result.stdout)

    @_fork_case
    def test_a_release_app_without_voice_needs_no_voice_keys(self) -> None:
        # I56: voice compiled out of Release, so neither key is there; WebRTC's playback session
        # category is not the microphone API.
        info = {k: v for k, v in CLEAN_INFO.items()
                if k not in ("NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription", "UIBackgroundModes")}
        result = check("--app", str(make_app(self.root, info=info, binary=b"_OBJC_CLASS_$_AVAudioPlayer _AVAudioSessionCategoryPlayAndRecord")))
        self.assertEqual(result.returncode, 0, result.stdout)

    @_fork_case
    def test_a_record_permission_request_without_its_key_is_refused(self) -> None:
        info = {k: v for k, v in CLEAN_INFO.items() if k != "NSMicrophoneUsageDescription"}
        result = check("--app", str(make_app(self.root, info=info, binary=b"requestRecordPermissionWithCompletionHandler:")))
        self.assertEqual(result.returncode, 1)
        self.assertIn("uses requestRecordPermission but has no NSMicrophoneUsageDescription", result.stdout)

    @_fork_case
    def test_an_empty_purpose_string_is_refused(self) -> None:
        result = check("--app", str(make_app(self.root, info=CLEAN_INFO | {"NSMicrophoneUsageDescription": " "})))
        self.assertIn("NSMicrophoneUsageDescription is empty", result.stdout)

    @_fork_case
    def test_a_usage_description_naming_this_iphone_is_refused(self) -> None:
        info = CLEAN_INFO | {"NSSpeechRecognitionUsageDescription": "Turn voice notes into text on this iPhone."}
        result = check("--app", str(make_app(self.root, info=info)))
        self.assertIn('usage-device-name: NSSpeechRecognitionUsageDescription names "iPhone"', result.stdout)

    @_fork_case
    def test_an_unknown_background_mode_is_refused(self) -> None:
        result = check("--app", str(make_app(self.root, info=CLEAN_INFO | {"UIBackgroundModes": ["audio", "recording"]})))
        self.assertIn('background-mode: UIBackgroundModes has unknown value "recording"', result.stdout)

    @_fork_case
    def test_an_ipad_app_lists_every_orientation(self) -> None:
        info = CLEAN_INFO | {"UIDeviceFamily": [1, 2], "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"]}
        result = check("--app", str(make_app(self.root, info=info)))
        self.assertIn("90474-ipad-orientation", result.stdout)


class Source(unittest.TestCase):
    @_fork_case
    def test_the_rejected_description_is_refused_and_comments_are_not(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_source(Path(tmp), INTENTS % ("It is transcribed on this iPhone.", ""), PROPS)
            result = check("--source", str(root))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertEqual(result.stdout.count("90626-reserved-term"), 1, result.stdout)
            self.assertIn("cmux-next-ios/App/ChiefVoiceIntents.swift", result.stdout)

    @_fork_case
    def test_clean_sources_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_source(Path(tmp), INTENTS % ("It is transcribed on this device.", ""), PROPS)
            result = check("--source", str(root))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case
    def test_a_phrase_without_the_app_name_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_source(Path(tmp), INTENTS % ("Fine.", ', "Voice note for Chief"'), PROPS)
            self.assertIn("90626-phrase-app-name", check("--source", str(root)).stdout)

    @_fork_case
    def test_speech_without_a_purpose_string_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = make_source(Path(tmp), INTENTS % ("Fine.", ""), PROPS)
            (root / "cmux-next-ios/App/Transcriber.swift").write_text("import Speech\nlet r = SFSpeechRecognizer()\n")
            self.assertIn("uses SFSpeechRecognizer", check("--source", str(root)).stdout)

    @_fork_case
    def test_voice_compiled_out_of_release_needs_no_voice_keys(self) -> None:
        # I56: the recorder and the recognizer only in DEBUG code (DEV builds), and named in a
        # comment, ask for no microphone or speech key in project.yml.
        with tempfile.TemporaryDirectory() as tmp:
            props = "NSLocalNetworkUsageDescription: Connect directly to your Mac on this network.\n"
            root = make_source(Path(tmp), INTENTS % ("Fine.", ""), props)
            (root / "cmux-next-ios/App/Voice.swift").write_text(
                "// Release links no AVAudioRecorder.\n#if os(iOS) && DEBUG\nimport Speech\n"
                "let r = SFSpeechRecognizer()\nlet a = try AVAudioRecorder(url: u, settings: [:])\n"
                "#elseif CMUX_MOBILE_DEMO\nlet b = 1\n#else\nlet c = 2\n#endif\n")
            result = check("--source", str(root))
            self.assertNotIn("90683-purpose-string", result.stdout)
            # The same code outside DEBUG still needs its keys.
            (root / "cmux-next-ios/App/Voice.swift").write_text(
                "#if os(iOS)\nlet r = SFSpeechRecognizer()\nlet ok = await AVAudioApplication.requestRecordPermission()\n#endif\n")
            result = check("--source", str(root))
            self.assertIn("uses SFSpeechRecognizer", result.stdout)
            self.assertIn("uses AVAudioApplication", result.stdout)

    def _private_framework_tree(self, swift: str, rel: str = "Packages/iOS/Kit/Sources/Kit/Art.swift") -> Path:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, tmp, True)
        make_source(tmp, INTENTS % ("It is transcribed on this device.", ""), PROPS)
        (tmp / rel).parent.mkdir(parents=True, exist_ok=True)
        (tmp / rel).write_text(swift)
        return tmp

    @_fork_case
    def test_a_private_framework_path_in_a_shipped_package_is_refused(self) -> None:
        # 2026-12-03, #73277: CmuxConversationUI named ChatKit's path again; 7 INTERNAL builds failed after merge.
        tree = self._private_framework_tree('let p = "/System/Library/PrivateFrameworks/ChatKit.framework"\n')
        result = check("--source", str(tree))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Art.swift:1: 2.5.1-private-framework", result.stdout + result.stderr)

    @_fork_case
    def test_the_path_behind_the_non_production_guard_passes(self) -> None:
        tree = self._private_framework_tree(
            "#if !CMUX_MOBILE_PRODUCTION\n#if targetEnvironment(simulator)\nlet x = 1\n#endif\n"
            'let p = "/System/Library/PrivateFrameworks/ChatKit.framework"\n#endif\n'
            '// a comment may name /System/Library/PrivateFrameworks/ freely\n', "cmux-next-ios/App/Art.swift")
        result = check("--source", str(tree))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case
    def test_the_else_branch_of_the_guard_is_refused(self) -> None:
        tree = self._private_framework_tree(
            '#if !CMUX_MOBILE_PRODUCTION\nlet a = 1\n#else\nlet p = "/System/Library/PrivateFrameworks/X.framework"\n#endif\n')
        self.assertEqual(check("--source", str(tree)).returncode, 1)

    @_fork_case
    def test_tests_never_ship(self) -> None:
        tree = self._private_framework_tree('let p = "/System/Library/PrivateFrameworks/X.framework"\n',
                                            "Packages/iOS/Kit/Tests/KitTests/ArtTests.swift")
        self.assertEqual(check("--source", str(tree)).returncode, 0)

    @_fork_case
    def test_this_checkout_passes(self) -> None:
        result = check("--source", str(ROOT))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)



def setUpModule() -> None:
    _run_cases_in_fork_pool(BuiltApp, Source)


if __name__ == "__main__":
    unittest.main()
