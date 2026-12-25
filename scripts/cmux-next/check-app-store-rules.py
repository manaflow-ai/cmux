#!/usr/bin/env python3
"""Refuse iOS app text and Info.plist entries that App Store Connect rejects after upload.

Apple finds these only in processing, after the build is uploaded (cmux INTERNAL builds on
2026-10-20 failed with ITMS-90626 for "transcribed on this iPhone" in an App Intent description).
This check finds them before upload: on the source tree (pre-push gate, CI) and on the built app
(cmux-next-ios/scripts/testflight-build.sh and the INTERNAL builder, before signing).

  check-app-store-rules.py --source ROOT   # cmux-next-ios sources under ROOT (a checkout or the gate's tree)
  check-app-store-rules.py --app APP       # a built CmuxMobileApp.app

Rules (each finding names its rule):
  90626-reserved-term    App Intents text (intent titles and descriptions, App Shortcut phrases and
                         short titles, and their translations in every language) and
                         NSSiriUsageDescription name no Apple trademark: RESERVED_TERMS.
  90626-phrase-app-name  every App Shortcut phrase contains the app name (${applicationName}).
  usage-device-name      no usage description (NS*UsageDescription) names one Apple device
                         (iPhone, iPad, iPod, Apple Watch): the app runs on several. "Mac" stays
                         allowed there: it names the user's paired computer, not this device.
  90683-purpose-string   the app uses an API that needs a purpose string (USAGE_APIS) and the
                         Info.plist has none, or it is empty.
  background-mode        every UIBackgroundModes value is one iOS knows (BACKGROUND_MODES).
  90474-ipad-orientation an app that runs on iPad without UIRequiresFullScreen lists all four
                         iPad orientations.
  2.5.1-private-framework no binary in the app names a /System/Library/PrivateFrameworks/ path
                         (App Review 2.5.1; the 1.0.0 upload's IPA check, run 44431574873, found
                         ChatKit's). On sources: no Swift file the app builds from (cmux-next-ios,
                         Packages/iOS, Packages/Shared) names one outside `#if !CMUX_MOBILE_PRODUCTION`,
                         the guard every shipping configuration compiles out. 2026-12-03: #73277
                         restored ChatKit lookups #50300 had moved behind it, and every cmux INTERNAL
                         build failed this rule on the built app for 15 hours after merge.

Exit 1 with one line per finding ("<file>: <rule>: <text>"), else 0. There is no escape hatch:
Apple has none either.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import sys
from pathlib import Path

# Apple trademarks App Intents text may not contain (ITMS-90626 and the App Intents
# naming rules). Matched case-sensitively, not inside a longer Latin word, so "このiPhoneで"
# matches and "Machine" or "pineapple" do not.
RESERVED_TERMS = (
    "Apple", "Siri", "iPhone", "iPad", "iPod", "Mac", "MacBook", "iMac", "macOS", "iOS", "iPadOS",
    "watchOS", "tvOS", "visionOS", "Apple Watch", "AirPods", "HomePod", "Apple TV", "Vision Pro",
    "CarPlay", "iCloud", "App Store", "FaceTime", "iMessage", "AirPlay", "AirDrop",
)
DEVICE_TERMS = ("iPhone", "iPad", "iPod", "Apple Watch")


def term_pattern(terms: tuple[str, ...]) -> re.Pattern[str]:
    alternatives = "|".join(re.escape(t) for t in sorted(terms, key=len, reverse=True))
    return re.compile(rf"(?<![A-Za-z])(?:{alternatives})(?![A-Za-z])")


RESERVED = term_pattern(RESERVED_TERMS)
DEVICES = term_pattern(DEVICE_TERMS)

# API (Objective-C class or Swift symbol) -> the purpose string iOS and App Store Connect require.
# A tuple value means any one of the keys is enough.
USAGE_APIS: dict[str, str | tuple[str, ...]] = {
    "SFSpeechRecognizer": "NSSpeechRecognitionUsageDescription",
    "AVAudioRecorder": "NSMicrophoneUsageDescription",
    "AVAudioApplication": "NSMicrophoneUsageDescription",
    "AVCaptureDevice": "NSCameraUsageDescription",
    "PHPhotoLibrary": "NSPhotoLibraryUsageDescription",
    "CLLocationManager": ("NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"),
    "CNContactStore": "NSContactsUsageDescription",
    "CBCentralManager": "NSBluetoothAlwaysUsageDescription",
    "CBPeripheralManager": "NSBluetoothAlwaysUsageDescription",
    "EKEventStore": ("NSCalendarsFullAccessUsageDescription", "NSCalendarsWriteOnlyAccessUsageDescription",
                     "NSRemindersFullAccessUsageDescription"),
    "LAContext": "NSFaceIDUsageDescription",
    "CMMotionManager": "NSMotionUsageDescription",
    "HKHealthStore": "NSHealthShareUsageDescription",
    "MPMediaLibrary": "NSAppleMusicUsageDescription",
    "ATTrackingManager": "NSUserTrackingUsageDescription",
    "NFCNDEFReaderSession": "NFCReaderUsageDescription",
}

# Selectors that ask for a permission without naming a class Apple's scan sees as one: the
# binary-mode check reads these bytes as the API itself (AVAudioSession's and
# AVAudioApplication's requestRecordPermission, I56).
USAGE_SELECTORS: dict[str, str] = {
    "requestRecordPermission": "NSMicrophoneUsageDescription",
}
_ALL_USAGE_NAMES = (*USAGE_APIS, *USAGE_SELECTORS)
_USAGE_API_RE = re.compile(r"\b(?:" + "|".join(re.escape(api) for api in _ALL_USAGE_NAMES) + r")\b")
_USAGE_API_B_RE = re.compile(
    rb"\b(?:" + b"|".join(re.escape(api).encode("ascii") for api in _ALL_USAGE_NAMES) + rb")\b"
)
_APP_INTENTS_IMPORT_RE = re.compile(r"^\s*(public |internal |@preconcurrency )*import AppIntents\b", re.MULTILINE)
_PHRASES_RE = re.compile(r"phrases:\s*\[(.*?)\]", re.DOTALL)

BACKGROUND_MODES = {
    "audio", "location", "voip", "fetch", "remote-notification", "processing", "external-accessory",
    "bluetooth-central", "bluetooth-peripheral", "nearby-interaction", "push-to-talk", "newsstand-content",
}
IPAD_ORIENTATIONS = {
    "UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
    "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
}
# The actionsdata keys whose LocalizedStringResource ("key") the user reads.
INTENT_TEXT_FIELDS = {"title", "descriptionText", "phraseTemplates", "shortTitle", "synonyms",
                      "displayRepresentation", "typeDisplayRepresentation", "caseDisplayRepresentations",
                      "parameterSummary", "requestValueDialog", "subtitle"}
PHRASE_APP_NAME = "${applicationName}"


class Findings:
    def __init__(self) -> None:
        self.lines: list[str] = []

    def add(self, where: str, rule: str, text: str) -> None:
        line = f"{where}: {rule}: {text}"
        if line not in self.lines:
            self.lines.append(line)

    def intent_text(self, where: str, text: str) -> None:
        for term in sorted(set(RESERVED.findall(text))):
            self.add(where, "90626-reserved-term", f"\"{term}\" in \"{text}\"")

    def usage(self, where: str, key: str, value: object) -> None:
        if not isinstance(value, str) or not value.strip():
            self.add(where, "90683-purpose-string", f"{key} is empty")
            return
        if key == "NSSiriUsageDescription":
            self.intent_text(where, value)
        for term in sorted(set(DEVICES.findall(value))):
            self.add(where, "usage-device-name", f"{key} names \"{term}\": \"{value}\"")

    def info(self, where: str, info: dict, used_apis: set[str]) -> None:
        for key, value in info.items():
            if key.endswith("UsageDescription") or key == "NFCReaderUsageDescription":
                self.usage(where, key, value)
        for api in sorted(used_apis):
            need = USAGE_APIS.get(api) or USAGE_SELECTORS[api]
            keys = need if isinstance(need, tuple) else (need,)
            if not any(isinstance(info.get(k), str) and info[k].strip() for k in keys):
                self.add(where, "90683-purpose-string", f"uses {api} but has no {' or '.join(keys)}")
        for mode in info.get("UIBackgroundModes", []) or []:
            if mode not in BACKGROUND_MODES:
                self.add(where, "background-mode", f"UIBackgroundModes has unknown value \"{mode}\"")
        families = {str(f) for f in info.get("UIDeviceFamily", []) or []}
        if "2" in families and not info.get("UIRequiresFullScreen"):
            listed = set(info.get("UISupportedInterfaceOrientations~ipad") or info.get("UISupportedInterfaceOrientations") or [])
            if not IPAD_ORIENTATIONS <= listed:
                self.add(where, "90474-ipad-orientation", "runs on iPad but does not list all four orientations")


# ---------------------------------------------------------------- source mode

SWIFT_STRING = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
SWIFT_COMMENT = re.compile(r"//[^\n]*|/\*.*?\*/", re.DOTALL)


SWIFT_DIRECTIVE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
SWIFT_CONDITION_TOKEN = re.compile(r"&&|\|\||!|\(|\)|[A-Za-z_][A-Za-z0-9_]*\([^()]*\)|[A-Za-z_][A-Za-z0-9_]*")


def shipped_condition(expr: str) -> bool | None:
    """A Swift `#if` condition as a shipping iPhone build (TestFlight, App Store) compiles it: no
    DEBUG, and the platform is iOS. None for a flag it cannot know (CMUX_MOBILE_DEMO, simulator)."""
    tokens = SWIFT_CONDITION_TOKEN.findall(expr)
    pos = 0

    def atom() -> bool | None:
        nonlocal pos
        token = tokens[pos] if pos < len(tokens) else ""
        pos += 1
        if token == "!":
            value = atom()
            return None if value is None else not value
        if token == "(":
            value = either()
            pos += 1  # the ")"
            return value
        if token in ("DEBUG", "false"):
            return False
        if token == "true":
            return True
        platform = re.fullmatch(r"os\((\w+)\)", token)
        if platform:
            return platform.group(1) == "iOS"
        module = re.fullmatch(r"canImport\((\w+)\)", token)
        if module and module.group(1) in ("UIKit", "AppKit"):
            return module.group(1) == "UIKit"
        return None

    def both() -> bool | None:
        nonlocal pos
        value = atom()
        while pos < len(tokens) and tokens[pos] == "&&":
            pos += 1
            other = atom()
            value = False if False in (value, other) else (None if None in (value, other) else True)
        return value

    def either() -> bool | None:
        nonlocal pos
        value = both()
        while pos < len(tokens) and tokens[pos] == "||":
            pos += 1
            other = both()
            value = True if True in (value, other) else (None if None in (value, other) else False)
        return value

    try:
        return either()
    except IndexError:
        return None


def shipped_swift(text: str) -> str:
    """Swift source as a shipping iPhone build compiles it: comments removed, and every `#if`
    branch that needs DEBUG (or another platform) blanked, line numbers kept. A branch on a flag
    it cannot know stays, so an API is never missed. The iPhone app's DEV builds keep voice in
    DEBUG code (I56), and their purpose strings come with them, not from project.yml."""
    code = SWIFT_COMMENT.sub(lambda m: "\n" * m.group(0).count("\n"), text)
    out: list[str] = []
    stack: list[list[bool]] = []  # [enclosing branch live, an earlier branch was certainly taken]
    live = True
    for line in code.split("\n"):
        directive = SWIFT_DIRECTIVE.match(line)
        if not directive:
            out.append(line if live else "")
            continue
        kind, condition = directive.groups()
        if kind == "if":
            value = shipped_condition(condition)
            stack.append([live, value is True])
            live = live and value is not False
        elif stack and kind == "elseif":
            value = shipped_condition(condition)
            live = stack[-1][0] and not stack[-1][1] and value is not False
            stack[-1][1] = stack[-1][1] or value is True
        elif stack and kind == "else":
            live = stack[-1][0] and not stack[-1][1]
        elif stack and kind == "endif":
            live = stack.pop()[0]
        out.append("")
    return "\n".join(out)


def swift_literals(text: str) -> list[str]:
    # Comments go first, so "the iPhone Action Button" in a comment is not text Apple reads.
    code = SWIFT_COMMENT.sub("", text.replace('"""', '"'))
    return [m.group(1) for m in SWIFT_STRING.finditer(code)]


def catalog_values(catalog: dict, key: str) -> list[tuple[str, str]]:
    """[(language, text)] of one xcstrings key, every language and plural/device variation."""
    out: list[tuple[str, str]] = []

    def walk(language: str, node: object) -> None:
        if isinstance(node, dict):
            unit = node.get("stringUnit")
            if isinstance(unit, dict) and isinstance(unit.get("value"), str):
                out.append((language, unit["value"]))
            for child in node.values():
                if isinstance(child, (dict, list)) and child is not unit:
                    walk(language, child)
        elif isinstance(node, list):
            for child in node:
                walk(language, child)

    for language, node in (catalog.get("strings", {}).get(key, {}).get("localizations", {}) or {}).items():
        walk(language, node)
    return out


def project_info(project_yml: Path) -> dict:
    """The CmuxMobileApp target's Info.plist properties in project.yml (xcodegen `info: properties:`)."""
    try:
        import yaml  # noqa: PLC0415  (only the source mode needs it)
    except ImportError:
        return _project_info_without_yaml(project_yml.read_text(encoding="utf-8"))
    data = yaml.load(project_yml.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}
    for target in (data.get("targets") or {}).values():
        if isinstance(target, dict) and target.get("type") == "application":
            return ((target.get("info") or {}).get("properties")) or {}
    return {}


def _project_info_without_yaml(text: str) -> dict:
    # Enough YAML for the `properties:` block: `Key: value` and `Key: [a, b]` lines.
    info: dict = {}
    inside, indent = False, 0
    for raw in text.splitlines():
        line = raw.split(" #")[0].rstrip()
        if not line.strip() or line.strip().startswith("#"):
            continue
        depth = len(line) - len(line.lstrip())
        if line.strip() == "properties:":
            inside, indent = True, depth
            continue
        if inside and depth <= indent:
            inside = False
        if inside and depth == indent + 2 and ":" in line:
            key, _, value = line.strip().partition(":")
            value = value.strip()
            if value.startswith("[") and value.endswith("]"):
                info[key] = [v.strip().strip("'\"") for v in value[1:-1].split(",") if v.strip()]
            elif value:
                info[key] = value.strip("'\"")
    return info


# Swift the app is built from: the app itself and the packages it links. Tests and verify trees never ship.
SHIPPED_SWIFT_ROOTS = ("cmux-next-ios", "Packages/iOS", "Packages/Shared")
NOT_SHIPPED_PARTS = {".build", "verify", "Tests", "UITests", "FlowSuite"}
PRIVATE_FRAMEWORKS_SOURCE = "PrivateFrameworks/"
# Only this condition compiles out of Production, TestFlight (cmux INTERNAL) and AppStore alike
# (cmux-next-ios/project.yml: each sets CMUX_MOBILE_PRODUCTION).
NON_PRODUCTION_GUARD = "!CMUX_MOBILE_PRODUCTION"


def private_framework_lines(text: str) -> list[int]:
    """1-based lines naming a PrivateFrameworks/ path outside `#if !CMUX_MOBILE_PRODUCTION` (comments ignored)."""
    code = SWIFT_COMMENT.sub(lambda m: "\n" * m.group(0).count("\n"), text)
    stack: list[bool] = []  # per open #if: is the current branch the non-production one?
    found = []
    for number, line in enumerate(code.splitlines(), 1):
        directive = line.strip()
        if directive.startswith("#if"):
            stack.append(directive[3:].strip() == NON_PRODUCTION_GUARD)
        elif directive.startswith(("#elseif", "#else")) and stack:
            stack[-1] = False
        elif directive.startswith("#endif") and stack:
            stack.pop()
        elif PRIVATE_FRAMEWORKS_SOURCE in line and not any(stack):
            found.append(number)
    return found


def _walk_files(root: Path, base: str, suffix: str, skip_dirs: set[str]) -> list[Path]:
    base_dir = root / base
    if not base_dir.is_dir():
        return []
    found: list[Path] = []
    stack = [os.fspath(base_dir)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in skip_dirs:
                                stack.append(entry.path)
                        elif name.endswith(suffix):
                            found.append(Path(entry.path))
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    return found


def check_private_framework_paths(
    root: Path,
    findings: Findings,
    *,
    _raw_cache: dict[Path, bytes] | None = None,
) -> None:
    for base in SHIPPED_SWIFT_ROOTS:
        for path in _walk_files(root, base, ".swift", NOT_SHIPPED_PARTS):
            if NOT_SHIPPED_PARTS & set(path.relative_to(root).parts):
                continue
            if _raw_cache is not None and path in _raw_cache:
                raw = _raw_cache[path]
            else:
                raw = path.read_bytes()
                if _raw_cache is not None:
                    _raw_cache[path] = raw
            if b"PrivateFrameworks/" not in raw and b"/*" not in raw:
                continue
            for number in private_framework_lines(raw.decode("utf-8", errors="replace")):
                findings.add(f"{path.relative_to(root).as_posix()}:{number}", "2.5.1-private-framework",
                             "names a /System/Library/PrivateFrameworks/ path outside #if !CMUX_MOBILE_PRODUCTION; "
                             "every cmux INTERNAL and App Store build would fail the built-app check")


def check_source(root: Path, findings: Findings) -> None:
    raw_cache: dict[Path, bytes] = {}
    check_private_framework_paths(root, findings, _raw_cache=raw_cache)
    app_root = root / "cmux-next-ios"
    skip_app_dirs = {".build", "verify"}
    swift_files = _walk_files(root, "cmux-next-ios", ".swift", skip_app_dirs)
    intent_keys: set[str] = set()
    used_apis: set[str] = set()
    for path in swift_files:
        raw = raw_cache.get(path)
        if raw is None:
            raw = path.read_bytes()
        need_apis = b"/*" in raw or _USAGE_API_B_RE.search(raw) is not None
        need_intents = b"AppIntents" in raw
        if not need_apis and not need_intents:
            continue
        text = raw.decode("utf-8", errors="replace")
        if need_apis:
            code = shipped_swift(text)
            used_apis.update(_USAGE_API_RE.findall(code))
        if not need_intents or not _APP_INTENTS_IMPORT_RE.search(text):
            continue
        rel = path.relative_to(root).as_posix()
        for literal in swift_literals(text):
            # `\(.applicationName)` is how Swift spells the phrase placeholder.
            findings.intent_text(rel, literal.replace("\\(.applicationName)", PHRASE_APP_NAME))
            intent_keys.add(literal)
        for phrases in _PHRASES_RE.findall(SWIFT_COMMENT.sub("", text)):
            for phrase in swift_literals(phrases):
                if "\\(.applicationName)" not in phrase:
                    findings.add(rel, "90626-phrase-app-name", f"phrase \"{phrase}\" lacks the app name")
    for catalog_path in _walk_files(root, "cmux-next-ios", ".xcstrings", skip_app_dirs):
        rel = catalog_path.relative_to(root).as_posix()
        try:
            catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
        except ValueError as error:
            findings.add(rel, "catalog", f"not readable JSON: {error}")
            continue
        whole = catalog_path.stem in ("AppShortcuts", "InfoPlist")
        for key in catalog.get("strings", {}):
            if not whole and key not in intent_keys:
                continue
            for language, value in catalog_values(catalog, key):
                if catalog_path.stem == "InfoPlist":
                    findings.usage(f"{rel} [{language}]", key, value) if key.endswith("UsageDescription") else None
                else:
                    findings.intent_text(f"{rel} [{language}]", value)
    project = app_root / "project.yml"
    if project.is_file():
        findings.info(project.relative_to(root).as_posix(), project_info(project), used_apis)


# ---------------------------------------------------------------- built-app mode

def localized_tables(app: Path) -> list[tuple[str, str, dict]]:
    """[(file, language, {key: text})] of every compiled .strings table in the app's .lproj folders."""
    out = []
    for path in sorted(app.glob("*.lproj/*.strings")) + sorted(app.glob("*.lproj/*.stringsdict")):
        try:
            table = plistlib.loads(path.read_bytes())
        except Exception:  # noqa: BLE001  (old-style text .strings)
            table = dict(re.findall(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', path.read_text(errors="replace")))
        if isinstance(table, dict):
            flat = {k: v for k, v in table.items() if isinstance(v, str)}
            out.append((path.relative_to(app).as_posix(), path.parent.stem, flat))
    return out


def intent_texts(node: object, field: str | None = None):
    """(field, text) of every user-read LocalizedStringResource in an actionsdata tree."""
    if isinstance(node, dict):
        if field in INTENT_TEXT_FIELDS and isinstance(node.get("key"), str):
            yield field, node["key"]
        for key, child in node.items():
            yield from intent_texts(child, key if key in INTENT_TEXT_FIELDS else field)
    elif isinstance(node, list):
        for child in node:
            yield from intent_texts(child, field)


PRIVATE_FRAMEWORKS = b"/System/Library/PrivateFrameworks/"


def app_binaries(app: Path) -> list[Path]:
    binaries = [app / app.stem]
    info_path = app / "Info.plist"
    if info_path.is_file():
        executable = plistlib.loads(info_path.read_bytes()).get("CFBundleExecutable")
        if executable:
            binaries = [app / executable]
    binaries += sorted(p / p.stem for p in (app / "Frameworks").glob("*.framework"))
    return [b for b in binaries if b.is_file()]


def used_apis_in_binaries(app: Path, findings: Findings) -> set[str]:
    used: set[str] = set()
    for binary in app_binaries(app):
        data = binary.read_bytes()
        used |= {api for api in USAGE_APIS if f"_OBJC_CLASS_$_{api}".encode() in data}
        used |= {selector for selector in USAGE_SELECTORS if selector.encode() in data}
        if PRIVATE_FRAMEWORKS in data:
            findings.add(binary.relative_to(app).as_posix(), "2.5.1-private-framework",
                         f"names {PRIVATE_FRAMEWORKS.decode()}")
    return used


def check_app(app: Path, findings: Findings) -> None:
    metadata = app / "Metadata.appintents"
    intent_keys: set[str] = set()
    for path in sorted(metadata.glob("*.actionsdata")):
        rel = path.relative_to(app).as_posix()
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except ValueError as error:
            findings.add(rel, "catalog", f"not readable JSON: {error}")
            continue
        for field, text in intent_texts(data):
            findings.intent_text(rel, text)
            intent_keys.add(text)
            if field == "phraseTemplates" and PHRASE_APP_NAME not in text:
                findings.add(rel, "90626-phrase-app-name", f"phrase \"{text}\" lacks the app name")
    for rel, language, table in localized_tables(app):
        name = Path(rel).stem
        for key, value in table.items():
            where = f"{rel} [{language}]"
            if name == "AppShortcuts" or key in intent_keys:
                findings.intent_text(where, value)
            elif name == "InfoPlist" and key.endswith("UsageDescription"):
                findings.usage(where, key, value)
    info_path = app / "Info.plist"
    if info_path.is_file():
        findings.info("Info.plist", plistlib.loads(info_path.read_bytes()), used_apis_in_binaries(app, findings))
    else:
        findings.add(app.name, "info-plist", "missing Info.plist")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--source", type=Path, help="a tree holding cmux-next-ios/")
    mode.add_argument("--app", type=Path, help="a built .app bundle")
    args = parser.parse_args(argv)
    findings = Findings()
    if args.source:
        check_source(args.source.resolve(), findings)
        what = "cmux-next-ios sources"
    else:
        check_app(args.app.resolve(), findings)
        what = args.app.name
    if findings.lines:
        print(f"error: {what}: App Store Connect would reject this (scripts/cmux-next/check-app-store-rules.py):",
              file=sys.stderr)
        for line in findings.lines:
            print(line)
        return 1
    print(f"ok: {what}: no App Store review rule broken")
    return 0


if __name__ == "__main__":
    sys.exit(main())
