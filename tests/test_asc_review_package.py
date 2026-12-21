#!/usr/bin/env python3
"""Tests for cmux-next-ios/scripts/asc_review_package.py against a loopback App Store Connect."""

from __future__ import annotations

import http.server
import json
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios" / "scripts" / "asc_review_package.py"
sys.path.insert(0, str(SCRIPT.parent))
sys.path.insert(0, str(ROOT / "tests"))
import asc_review_package as pkg  # noqa: E402
import test_ios_appstore_listing_text as listing_text  # noqa: E402  (the app-string scan)

APP = "6783338052"
VERSION = pkg.marketing_version()
LISTING = pkg.version_listing(VERSION)
SUPPORT = "https://cmux.com/support"
LIVE_ENV: dict[str, str] = {}
# Quoted text in the notes that is no source literal: what the app shows through
# interpolation (ConnectMac.swift "\(approval.name) is ready" for the demo Mac), and a
# message the reviewer types to Chief.
QUOTED_NOT_LABELS = {"MacBook Pro is ready", "How do I open a browser tab?"}
# Info.plist usage keys in project.yml, by the name the notes give each permission.
PERMISSION_NAMES = {
    "NSCameraUsageDescription": "Camera",
    "NSFaceIDUsageDescription": "Face ID",
    "NSLocalNetworkUsageDescription": "Local Network",
    "NSMicrophoneUsageDescription": "Microphone",
    "NSPhotoLibraryAddUsageDescription": "Photos",
    "NSPhotoLibraryUsageDescription": "Photos",
    "NSSpeechRecognitionUsageDescription": "Speech Recognition",
}


class FakeAsc:
    """A loopback App Store Connect with just the endpoints the package uses."""

    def __init__(self, notes="", detail=None, locales=None, sticky=()):
        self.locales = dict(locales or {"en-US": SUPPORT})
        self.sticky = set(sticky)  # locales whose supportUrl writes do not take
        self.detail = detail if detail is not None else {
            "demoAccountName": "cmux-review@mailinator.com",
            "contactEmail": "review-contact@example.com",
            "contactPhone": "+1 555 0100",
            "notes": notes,
        }
        self.requests: list[tuple[str, str, dict]] = []
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def _send(self, status, body):
                raw = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                fake.requests.append(("GET", self.path, {}))
                self._send(*fake.get(self.path))

            def do_PATCH(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length) or b"{}")
                fake.requests.append(("PATCH", self.path, body))
                self._send(*fake.patch(self.path, body))

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def get(self, full_path):
        path = full_path.split("?")[0]
        if path == f"/v1/apps/{APP}/appStoreVersions":
            if f"filter%5BversionString%5D={VERSION}" not in full_path:
                return 200, {"data": []}
            return 200, {"data": [{"id": "version-1"}]}
        if path == "/v1/appStoreVersions/version-1/appStoreVersionLocalizations":
            return 200, {"data": [
                {"id": f"loc-{locale}", "attributes": {"locale": locale, "supportUrl": url}}
                for locale, url in self.locales.items()
            ]}
        if path == "/v1/appStoreVersions/version-1/appStoreReviewDetail":
            return 200, {"data": {"id": "detail-1", "attributes": self.detail}}
        return 404, {"errors": [{"code": "NOT_FOUND"}]}

    def patch(self, path, body):
        if path.startswith("/v1/appStoreVersionLocalizations/loc-"):
            locale = path.rsplit("loc-", 1)[1]
            if locale not in self.sticky:
                self.locales[locale] = body["data"]["attributes"]["supportUrl"]
            return 200, {"data": {"id": f"loc-{locale}"}}
        if path == "/v1/appStoreReviewDetails/detail-1":
            self.detail["notes"] = body["data"]["attributes"]["notes"]
            return 200, {"data": {"id": "detail-1"}}
        return 404, {"errors": [{"code": "NOT_FOUND"}]}


def fake_env(fake: FakeAsc, extra: dict[str, str]) -> dict[str, str]:
    values = {"CMUX_ASC_API_BASE_URL": fake.url, "CMUX_ASC_TEST_TOKEN": "test-token", "ASC_TIMEOUT_SECONDS": "5"}
    values.update(extra)
    return values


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


class FakeAscCase(unittest.TestCase):
    def start(self, env=None, **kwargs) -> FakeAsc:
        fake = FakeAsc(**kwargs)
        self.addCleanup(fake.close)
        values = fake_env(fake, LIVE_ENV if env is None else env)
        old = {key: os.environ.get(key) for key in [*values, *LIVE_ENV]}
        for key in LIVE_ENV:
            os.environ.pop(key, None)
        os.environ.update(values)
        self.addCleanup(lambda: [os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v) for k, v in old.items()])
        return fake

    def writes(self, fake, method):
        return [r for r in fake.requests if r[0] == method]


class NotesTests(FakeAscCase):
    @classmethod
    def setUpClass(cls):
        if cls is NotesTests:
            _ensure_fork_pool()

    TEMPLATE = pkg.DEFAULT_NOTES_TEMPLATE.read_text(encoding="utf-8")
    DETAIL = {"demoAccountName": "cmux-review@mailinator.com", "contactEmail": "c@example.com", "contactPhone": "1"}

    def rendered(self) -> str:
        return pkg.render_notes(self.TEMPLATE, self.DETAIL, LIVE_ENV)

    @_fork_case("NotesTests")
    def test_template_names_only_screens_this_app_has(self):
        notes = self.rendered()
        # Classic screens and flows this app does not have.
        for phrase in (
            "Tailscale", "Add Computer", "Host:", "Port:", "Demo Mac", "Your Mac is connected",
            "Open Workspaces", "Scan Pairing Code", "Connection Method",
            "Chat Server", "Self-Hosted", "New Group",
        ):
            self.assertNotIn(phrase, notes)
        # Every double-quoted label is a string the release app shows.
        strings = listing_text.app_strings()
        quoted = re.findall(r'"([^"\n]+)"', pkg.TEMPLATE_COMMENT.sub("", self.TEMPLATE))
        self.assertTrue(quoted)
        for label in quoted:
            if "{{" in label or label in QUOTED_NOT_LABELS:
                continue
            with self.subTest(label=label):
                self.assertIn(label, strings, f"the notes quote {label!r}, which the app does not show")

    @_fork_case("NotesTests")
    def test_template_walks_sign_in_chief_and_account_deletion(self):
        for label in ('"Continue with email"', '"Check your email"', '"Delete Account"',
                      '"Delete your cmux account?"', '"Settings"', '"Account"', '"Not now"', "Chief"):
            self.assertIn(label, self.TEMPLATE)

    @_fork_case("NotesTests")
    def test_template_promises_no_purchase_while_billing_is_off(self):
        # Billing is off in v1 (BillingGate.billingEnabled = false, app_review_gate.py
        # iap.review-notes): the notes send the reviewer to no plan, purchase or restore.
        notes = self.rendered()
        self.assertIn("There are no purchases or subscriptions.", notes)
        for phrase in ('"Plan"', '"Plans"', '"Subscribe"', '"Restore Purchases"', '"Manage Subscription"', "Sandbox",
                       "cmux Go", "cmux Pro", "cmux Max", "In-app purchases"):
            with self.subTest(phrase=phrase):
                self.assertNotIn(phrase, notes)
        self.assertLessEqual(len(pkg.render_notes(self.TEMPLATE, {**self.DETAIL,
                             "demoAccountName": "cmux-rev-0e6ba145@mailinator.com",
                             "contactEmail": "a-long-review-contact@example.com", "contactPhone": "+1 415 555 0100"},
                             LIVE_ENV)), pkg.NOTES_LIMIT)

    @_fork_case("NotesTests")
    def test_template_explains_every_permission_in_project_yml(self):
        project = (ROOT / "cmux-next-ios/project.yml").read_text(encoding="utf-8")
        keys = set(re.findall(r"^\s*(NS\w+UsageDescription):", project, re.MULTILINE))
        self.assertTrue(keys)
        unknown = keys - set(PERMISSION_NAMES)
        self.assertFalse(unknown, f"name these permissions in PERMISSION_NAMES and the notes: {sorted(unknown)}")
        permissions = self.TEMPLATE.split("Permissions", 1)[1].split("\n\n", 1)[0]
        for key in sorted(keys):
            with self.subTest(key=key):
                self.assertIn(f"- {PERMISSION_NAMES[key]}:", permissions)
        self.assertIn("- Notifications:", permissions)

    @_fork_case("NotesTests")
    def test_the_review_demo_steps_spot_is_marked_and_dropped(self):
        self.assertEqual(self.TEMPLATE.count("## REVIEW DEMO STEPS: START"), 1)
        self.assertEqual(self.TEMPLATE.count("## REVIEW DEMO STEPS: END"), 1)
        start = self.TEMPLATE.index("## REVIEW DEMO STEPS: START")
        end = self.TEMPLATE.index("## REVIEW DEMO STEPS: END")
        self.assertIn("Review path", self.TEMPLATE[start:end])
        notes = self.rendered()
        self.assertNotIn("##", notes)
        self.assertNotIn("REVIEW DEMO STEPS", notes)
        self.assertIn("Review path (no Mac needed):", notes)

    @_fork_case("NotesTests")
    def test_render_fills_live_values_and_derives_the_public_inbox(self):
        notes = self.rendered()
        self.assertNotIn("{{", notes)
        self.assertIn("https://www.mailinator.com/v4/public/inboxes.jsp?to=cmux-review", notes)
        self.assertLessEqual(len(notes), pkg.NOTES_LIMIT)

    @_fork_case("NotesTests")
    def test_render_keeps_the_inbox_url_already_in_app_store_connect(self):
        notes = pkg.render_notes(self.TEMPLATE, {
            **self.DETAIL,
            "demoAccountName": "reviewer@example.com",
            "notes": "old notes: https://www.mailinator.com/v4/public/inboxes.jsp?to=reviewer.",
        }, LIVE_ENV)
        self.assertIn("https://www.mailinator.com/v4/public/inboxes.jsp?to=reviewer (no", notes)

    @_fork_case("NotesTests")
    def test_a_new_mailinator_demo_account_gets_its_own_inbox(self):
        notes = pkg.render_notes(self.TEMPLATE, {
            **self.DETAIL,
            "demoAccountName": "new-review@mailinator.com",
            "notes": "old notes: https://www.mailinator.com/v4/public/inboxes.jsp?to=old-review.",
        }, LIVE_ENV)
        self.assertIn("inboxes.jsp?to=new-review", notes)
        self.assertNotIn("old-review", notes)

    @_fork_case("NotesTests")
    def test_render_refuses_missing_review_information(self):
        with self.assertRaises(pkg.PackageError) as raised:
            pkg.render_notes(self.TEMPLATE, {**self.DETAIL, "contactEmail": ""}, LIVE_ENV)
        self.assertIn("REVIEW_CONTACT_EMAIL", str(raised.exception))

    @_fork_case("NotesTests")
    def test_the_notes_need_no_environment_value(self):
        self.assertEqual(pkg.REVIEW_ENV_VALUES, {})
        self.assertNotIn("REVIEW_CHIEF_NAME", self.TEMPLATE)
        self.assertNotIn("{{", pkg.render_notes(self.TEMPLATE, self.DETAIL, {}))

    @_fork_case("NotesTests")
    def test_a_named_review_chief_placeholder_is_refused(self):
        # The review path opens the Hosted Chief (#40831); a Chief named from a variable is gone.
        with self.assertRaises(pkg.PackageError) as raised:
            pkg.render_notes(self.TEMPLATE + '\nOpen "{{REVIEW_CHIEF_NAME}}".\n', self.DETAIL,
                             {"CMUX_IOS_REVIEW_CHIEF_NAME": "Chief"})
        self.assertIn("REVIEW_CHIEF_NAME", str(raised.exception))

    @_fork_case("NotesTests")
    def test_the_demo_steps_run_a_terminal_on_the_demo_mac(self):
        # The review path needs no Mac: the demo account is already paired with a demo Mac
        # (Aziz, 2026-12-04), whose terminal answers typed commands and whose browser tab opens a page.
        start = self.TEMPLATE.index("## REVIEW DEMO STEPS: START")
        block = self.TEMPLATE[start:self.TEMPLATE.index("## REVIEW DEMO STEPS: END")]
        # The opening paragraph says the account is paired; the steps walk the demo Mac's screens.
        self.assertIn("already paired with a demo Mac named MacBook Pro", pkg.TEMPLATE_COMMENT.sub("", self.TEMPLATE))
        for text in ("Workspaces", "website", "terminal", "git status", "Tabs"):
            self.assertIn(text, block)
        # Never a real, remote or hosted computer, nor one that runs on the iPhone. The 4.2.7 answer
        # names the guideline's own term to deny it ("not a remote desktop", app_review_gate.py
        # review-notes.remote-desktop); nothing else says remote.
        for text in ("real computer", "remote", "simulated", "run on the iPhone", "hosted"):
            self.assertNotIn(text, self.TEMPLATE.replace("not a remote desktop", ""))
        # Hidden in v1: no Cloud Chief, voice, calls or background audio (I56).
        # "no StoreKit call" (the 2.1(b) line) is an API call, not a phone call.
        for text in ("Cloud", "Microphone", "Speech", "voice", "audio", "call"):
            self.assertNotIn(text, pkg.TEMPLATE_COMMENT.sub("", self.TEMPLATE).replace("no StoreKit call", ""))
        self.assertNotIn("Chief named", block)
        self.assertNotIn("replaces the earlier", self.TEMPLATE)

    @_fork_case("NotesTests")
    def test_render_refuses_a_placeholder_with_no_source(self):
        with self.assertRaises(pkg.PackageError) as raised:
            pkg.render_notes(self.TEMPLATE + "\n{{REVIEW_MAC_HOST}}\n", self.DETAIL, LIVE_ENV)
        self.assertIn("REVIEW_MAC_HOST", str(raised.exception))

    @_fork_case("NotesTests")
    def test_a_placeholder_only_in_a_comment_line_needs_no_value(self):
        notes = pkg.render_notes("## {{REVIEW_MAC_HOST}}\nHello\n", self.DETAIL, LIVE_ENV)
        self.assertEqual(notes, "Hello\n")

    @_fork_case("NotesTests")
    def test_sync_writes_once_then_is_a_no_op(self):
        fake = self.start(notes="old notes with a Tailscale fallback")
        api = pkg.Api()
        self.assertTrue(pkg.sync_notes(api, APP, VERSION, pkg.DEFAULT_NOTES_TEMPLATE, dry_run=False))
        self.assertIn("Chief", fake.detail["notes"])
        self.assertNotIn("Tailscale", fake.detail["notes"])
        self.assertFalse(pkg.sync_notes(api, APP, VERSION, pkg.DEFAULT_NOTES_TEMPLATE, dry_run=False))
        self.assertEqual(len(self.writes(fake, "PATCH")), 1)

    @_fork_case("NotesTests")
    def test_sync_without_review_information_writes_nothing(self):
        fake = self.start(notes="old notes", detail={"demoAccountName": "", "contactEmail": "c@example.com",
                                                     "contactPhone": "1", "notes": "old notes"})
        with self.assertRaises(pkg.PackageError):
            pkg.sync_notes(pkg.Api(), APP, VERSION, pkg.DEFAULT_NOTES_TEMPLATE, dry_run=False)
        self.assertEqual(self.writes(fake, "PATCH"), [])
        self.assertEqual(fake.detail["notes"], "old notes")

    @_fork_case("NotesTests")
    def test_dry_run_reports_without_writing(self):
        fake = self.start(notes="old notes")
        self.assertTrue(pkg.sync_notes(pkg.Api(), APP, VERSION, pkg.DEFAULT_NOTES_TEMPLATE, dry_run=True))
        self.assertEqual(self.writes(fake, "PATCH"), [])


class ListingTests(FakeAscCase):
    @classmethod
    def setUpClass(cls):
        if cls is ListingTests:
            _ensure_fork_pool()

    def sync(self, dry_run=False):
        return pkg.sync_listing(pkg.Api(), APP, VERSION, LISTING, dry_run=dry_run)

    @_fork_case("ListingTests")
    def test_the_listing_in_git_uses_the_support_page(self):
        self.assertEqual(LISTING["supportUrl"], SUPPORT)

    @_fork_case("ListingTests")
    def test_every_store_locale_in_git_uses_the_support_page(self):
        paths = sorted((pkg.VERSION_METADATA_DIR / VERSION).glob("*.json"))
        self.assertEqual(len(paths), len(listing_text.PRODUCTION_LOCALES))
        for path in paths:
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")).get("supportUrl"), SUPPORT, path)

    @_fork_case("ListingTests")
    def test_a_locale_on_the_home_page_is_rewritten_and_read_back(self):
        fake = self.start(locales={"en-US": SUPPORT, "ja": "https://cmux.com", "de-DE": None})
        self.assertEqual(self.sync(), [])
        self.assertEqual(set(fake.locales.values()), {SUPPORT})
        self.assertEqual(len(self.writes(fake, "PATCH")), 2)

    @_fork_case("ListingTests")
    def test_matching_locales_make_no_write(self):
        fake = self.start(locales={"en-US": SUPPORT, "fr-FR": SUPPORT})
        self.assertEqual(self.sync(), [])
        self.assertEqual(self.writes(fake, "PATCH"), [])

    @_fork_case("ListingTests")
    def test_a_locale_that_keeps_the_wrong_url_fails(self):
        self.start(locales={"en-US": SUPPORT, "ko": "https://cmux.com"}, sticky={"ko"})
        wrong = self.sync()
        self.assertEqual(len(wrong), 1)
        self.assertIn("ko", wrong[0])

    @_fork_case("ListingTests")
    def test_dry_run_reports_without_writing(self):
        fake = self.start(locales={"en-US": "https://cmux.com"})
        self.assertEqual(len(self.sync(dry_run=True)), 1)
        self.assertEqual(self.writes(fake, "PATCH"), [])


class ApiTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ApiTests:
            _ensure_fork_pool()

    @_fork_case("ApiTests")
    def test_a_test_base_url_off_loopback_is_refused(self):
        old = os.environ.get("CMUX_ASC_API_BASE_URL")
        os.environ["CMUX_ASC_API_BASE_URL"] = "https://example.com"
        self.addCleanup(lambda: os.environ.pop("CMUX_ASC_API_BASE_URL") if old is None
                        else os.environ.__setitem__("CMUX_ASC_API_BASE_URL", old))
        with self.assertRaises(pkg.PackageError):
            pkg.Api()

    @_fork_case("ApiTests")
    def test_a_missing_key_names_what_to_set(self):
        names = ("ASC_API_KEY_ID", "ASC_KEY_ID", "ASC_API_ISSUER_ID", "ASC_ISSUER_ID", "ASC_API_KEY_PATH",
                 "ASC_PRIVATE_KEY_PATH", "ASC_API_KEY_P8_BASE64")
        old = {name: os.environ.pop(name, None) for name in names}
        self.addCleanup(lambda: [os.environ.__setitem__(k, v) for k, v in old.items() if v is not None])
        with self.assertRaises(pkg.PackageError) as raised:
            pkg.asc_token()
        self.assertIn("ASC_API_KEY_ID", str(raised.exception))

    @_fork_case("ApiTests")
    def test_der_signatures_become_raw_r_and_s(self):
        der = bytes([0x30, 0x08, 0x02, 0x02, 0x00, 0x81, 0x02, 0x02, 0x01, 0x02])
        raw = pkg._der_to_raw(der)
        self.assertEqual(len(raw), 64)
        self.assertEqual(raw[31], 0x81)
        self.assertEqual(raw[62:], b"\x01\x02")

    @_fork_case("ApiTests")
    def test_the_default_version_is_project_yml_marketing_version(self):
        text = (ROOT / "cmux-next-ios/project.yml").read_text(encoding="utf-8")
        self.assertIn(f"MARKETING_VERSION: {VERSION}", text)

    @_fork_case("ApiTests")
    def test_the_appstore_configuration_version_wins_over_the_base_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            yml = Path(tmp) / "project.yml"
            yml.write_text("settings:\n  base:\n    MARKETING_VERSION: 1.2.0\n  configs:\n"
                           "    TestFlight:\n      CMUX_MOBILE_TAG: \"\"\n"
                           "    AppStore:\n      CMUX_MOBILE_APP_BUNDLE_ID: com.cmux.app\n      MARKETING_VERSION: 1.0.0\n"
                           "packages:\n  X:\n    path: X\n", encoding="utf-8")
            self.assertEqual(pkg.marketing_version(yml), "1.0.0")
            yml.write_text("settings:\n  base:\n    MARKETING_VERSION: 1.2.0\n  configs:\n"
                           "    AppStore:\n      CMUX_MOBILE_APP_BUNDLE_ID: com.cmux.app\n", encoding="utf-8")
            self.assertEqual(pkg.marketing_version(yml), "1.2.0")

    @_fork_case("ApiTests")
    def test_cmux_internal_reads_the_testflight_configurations_version(self):
        # cmux INTERNAL (app 6791408425) ships the TestFlight configuration:
        # --config TestFlight reads its version, never the AppStore one.
        with tempfile.TemporaryDirectory() as tmp:
            yml = Path(tmp) / "project.yml"
            yml.write_text("settings:\n  base:\n    MARKETING_VERSION: 1.2.0\n  configs:\n"
                           "    TestFlight:\n      CMUX_MOBILE_TAG: \"\"\n"
                           "    AppStore:\n      CMUX_MOBILE_APP_BUNDLE_ID: com.cmux.app\n      MARKETING_VERSION: 1.0.0\n",
                           encoding="utf-8")
            self.assertEqual(pkg.marketing_version(yml, config="TestFlight"), "1.2.0")
            self.assertEqual(pkg.marketing_version(yml), "1.0.0", "the default stays the AppStore record's")
        self.assertEqual(pkg.marketing_version(config="TestFlight"), "1.2.0")
        with self.assertRaises(SystemExit):
            pkg.main(["--app", "6791408425", "--config", "Debug", "sync-notes"])


class InternalNotesTests(FakeAscCase):
    """cmux INTERNAL (dev.cmux.app.internal, --config TestFlight) has no
    subscriptions: its plans screen is read-only, so its notes promise none."""

    @classmethod
    def setUpClass(cls):
        if cls is InternalNotesTests:
            _ensure_fork_pool()


    TEMPLATE = pkg.NOTES_TEMPLATES["TestFlight"].read_text(encoding="utf-8")
    DETAIL = NotesTests.DETAIL

    @_fork_case("InternalNotesTests")
    def test_each_record_gets_its_own_template(self):
        self.assertEqual(pkg.NOTES_TEMPLATES["AppStore"], pkg.DEFAULT_NOTES_TEMPLATE)
        self.assertEqual(pkg.NOTES_TEMPLATES["TestFlight"].name, "review-notes-asc-internal.txt")

    @_fork_case("InternalNotesTests")
    def test_the_notes_promise_no_purchase(self):
        # Billing is off in every build (BillingGate): no Plan row to name either.
        notes = pkg.render_notes(self.TEMPLATE, self.DETAIL, LIVE_ENV)
        self.assertIn("This version sells nothing: it offers no purchase, no subscription and no external purchase link.", notes)
        for phrase in ('"Plan"', '"Subscribe"', '"Restore Purchases"', '"Manage Subscription"', "Sandbox", "cmux Pro"):
            self.assertNotIn(phrase, notes)
        self.assertIn("Launch cmux INTERNAL", notes)
        self.assertLessEqual(len(notes), pkg.NOTES_LIMIT)

    @_fork_case("InternalNotesTests")
    def test_records_keep_the_same_sign_in_and_deletion_steps(self):
        # The App Store build offers a diagnostics choice that INTERNAL does not.
        # Compare the shared reviewer instructions after rendering both templates.
        public = NotesTests().rendered()
        internal = pkg.render_notes(self.TEMPLATE, self.DETAIL, LIVE_ENV).replace("Launch cmux INTERNAL", "Launch cmux")
        for start in ("Sign in (", "Account deletion (", "Contact during review:"):
            with self.subTest(section=start):
                def section(notes):
                    return notes[notes.index(start):].split("\n\n", 1)[0].strip()
                self.assertEqual(section(public), section(internal))

    # test-category: guard why=reviewers need the public sharing control and current demo path
    @_fork_case("InternalNotesTests")
    def test_app_store_instructions_show_the_sharing_control_only_on_the_public_record(self):
        public = NotesTests().rendered()
        internal = pkg.render_notes(self.TEMPLATE, self.DETAIL, LIVE_ENV)
        self.assertNotIn('"Share diagnostics"', internal)
        self.assertIn('"Share diagnostics"', public)
        self.assertIn("https://cmux.com/privacy-policy", public)
        self.assertNotIn("What changed for submission", public)
        self.assertNotIn("screen recording of the whole flow is attached", public)
        for notes in (public, internal):
            path = notes.split("Review path (no Mac needed):", 1)[1].split("\n\n", 1)[0]
            for step in ('"Workspaces"', "git status", '"Tabs"', '"Chief"'):
                self.assertIn(step, path)

    @_fork_case("InternalNotesTests")
    def test_every_quoted_label_is_a_string_the_app_shows(self):
        strings = listing_text.app_strings()
        for label in re.findall(r'"([^"\n]+)"', pkg.TEMPLATE_COMMENT.sub("", self.TEMPLATE)):
            if "{{" not in label and label not in QUOTED_NOT_LABELS:
                with self.subTest(label=label):
                    self.assertIn(label, strings)

    @_fork_case("InternalNotesTests")
    def test_config_testflight_writes_the_internal_notes(self):
        fake = self.start(notes="old notes")
        self.assertEqual(pkg.main(["--app", APP, "--config", "TestFlight", "sync-notes", "--version", VERSION]), 0)
        self.assertIn("offers no purchase", fake.detail["notes"])
        self.assertEqual(pkg.main(["--app", APP, "sync-notes", "--version", VERSION]), 0)
        self.assertIn("Launch cmux and", fake.detail["notes"], "the AppStore default writes the App Store notes")
        self.assertNotIn("cmux INTERNAL", fake.detail["notes"])


class CheckoutTests(unittest.TestCase):
    """A workflow on another branch runs the script from a feat-cmux-next checkout at any path."""

    @classmethod
    def setUpClass(cls):
        if cls is CheckoutTests:
            _ensure_fork_pool()


    @_fork_case("CheckoutTests")
    def test_runs_from_a_copied_checkout_in_another_directory(self):
        fake = FakeAsc(locales={"en-US": SUPPORT, "it": "https://cmux.com"})
        self.addCleanup(fake.close)
        with tempfile.TemporaryDirectory() as tmp:
            checkout = Path(tmp) / "next-checkout" / "cmux-next-ios"
            shutil.copytree(SCRIPT.parent, checkout / "scripts", ignore=shutil.ignore_patterns("host", "*.swift", "*.sh"))
            shutil.copytree(ROOT / "cmux-next-ios/AppStoreReview", checkout / "AppStoreReview")
            shutil.copy(ROOT / "cmux-next-ios/project.yml", checkout / "project.yml")
            env = {k: v for k, v in os.environ.items() if not k.startswith("ASC_")}
            env.update(fake_env(fake, LIVE_ENV))
            script = checkout / "scripts" / "asc_review_package.py"
            for command in ("sync-listing", "sync-notes"):
                result = subprocess.run([sys.executable, "-I", str(script), "--app", APP, command],
                                        cwd=tmp, env=env, capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(fake.locales.values()), {SUPPORT})
        self.assertIn("Review path (no Mac needed):", fake.detail["notes"])


class FakeReviewServices:
    """A loopback App Store Connect (the preflight's reads) and production sign-in (Stack's
    send-sign-in-code), in one server: the paths do not overlap."""

    def __init__(self, state="PREPARE_FOR_SUBMISSION", demo="cmux-rev-0e6ba145@mailinator.com", required=True,
                 answers=None, stack=(200, {"nonce": "nonce-1"})):
        self.state, self.demo, self.required, self.stack = state, demo, required, stack
        self.answers = dict(answers if answers is not None else
                            json.loads((ROOT / "cmux-next-ios/AppStoreReview/age-rating.json").read_text())["answers"])
        self.requests: list[tuple[str, str, dict, dict]] = []
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def _send(self, status, body):
                raw = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                fake.requests.append(("GET", self.path, {}, dict(self.headers)))
                self._send(*fake.get(self.path))

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length) or b"{}")
                fake.requests.append(("POST", self.path, body, dict(self.headers)))
                if self.path == "/api/v1/auth/otp/send-sign-in-code":
                    self._send(*fake.stack)
                else:
                    self._send(404, {})

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def get(self, full_path):
        path = full_path.split("?")[0]
        if path == f"/v1/apps/{APP}/appStoreVersions":
            return 200, {"data": [{"id": "version-1", "attributes": {"appStoreState": self.state}}]}
        if path == "/v1/appStoreVersions/version-1/appStoreReviewDetail":
            return 200, {"data": {"id": "detail-1", "attributes": {
                "demoAccountRequired": self.required, "demoAccountName": self.demo}}}
        if path == f"/v1/apps/{APP}/appInfos":
            return 200, {"data": [{"id": "info-live", "attributes": {"state": "READY_FOR_DISTRIBUTION"}},
                                  {"id": "info-next", "attributes": {"state": "PREPARE_FOR_SUBMISSION"}}]}
        if path == "/v1/appInfos/info-next/ageRatingDeclaration":
            return 200, {"data": {"id": "age-1", "attributes": self.answers}}
        return 404, {"errors": [{"code": "NOT_FOUND"}]}

    def sign_in_codes(self) -> list[dict]:
        return [r[2] for r in self.requests if r[0] == "POST"]


class PreflightTests(unittest.TestCase):
    """asc_review_package.py preflight (the review gate's asc-validate job): the demo account App
    Store Connect names is the one the app gives the demo to and signs in, and the age rating
    answers are the recorded ones. 2026-12-05: a reviewer's Delete Account must not leave the next
    review without a demo account (T3 Code audit, precaution 3)."""

    @classmethod
    def setUpClass(cls):
        if cls is PreflightTests:
            _ensure_fork_pool()


    def run_preflight(self, fake: FakeReviewServices, *args: str) -> tuple[int, dict, str]:
        env = {k: v for k, v in os.environ.items() if not k.startswith("ASC_")}
        env.update({"CMUX_ASC_API_BASE_URL": fake.url, "CMUX_ASC_TEST_TOKEN": "test-token",
                    "CMUX_STACK_API_BASE_URL": fake.url, "ASC_TIMEOUT_SECONDS": "5"})
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "asc-preflight.json"
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--app", APP, "preflight", "--version", VERSION,
                                     "--source-root", str(ROOT), "--out", str(out), *args],
                                    env=env, capture_output=True, text=True, timeout=60)
            body = json.loads(out.read_text()) if out.exists() else {}
        return result.returncode, body, result.stderr

    def fake(self, **kwargs) -> FakeReviewServices:
        fake = FakeReviewServices(**kwargs)
        self.addCleanup(fake.close)
        return fake

    def codes(self, body: dict) -> list[tuple[str, str]]:
        return [(i["code"], i["severity"]) for i in body.get("issues", [])]

    @_fork_case("PreflightTests")
    def test_the_named_demo_account_signs_in_and_the_answers_match(self):
        fake = self.fake()
        code, body, err = self.run_preflight(fake)
        self.assertEqual((code, self.codes(body)), (0, []), err)
        self.assertEqual(body["checked"], ["review.demo_account", "review.demo_account.sign_in", "age_rating"])
        # Production sign-in, as "Continue with email" asks it: the production project, no key.
        (post,) = [r for r in fake.requests if r[0] == "POST"]
        self.assertEqual(post[2], {"email": "cmux-rev-0e6ba145@mailinator.com", "callback_url": "https://cmux.com/auth/callback"})
        headers = {k.lower(): v for k, v in post[3].items()}
        self.assertEqual(headers["x-stack-project-id"], pkg.STACK_PRODUCTION_PROJECT_ID)
        self.assertEqual(headers["x-stack-access-type"], "client")
        self.assertNotIn("x-stack-publishable-client-key", headers)
        # Read-only in App Store Connect: nothing but GETs went there.
        self.assertEqual({r[0] for r in fake.requests}, {"GET", "POST"})

    @_fork_case("PreflightTests")
    def test_a_demo_account_that_no_longer_signs_in_blocks(self):
        # Sign-up closed and the account deleted: production sends no code, so the reviewer is stuck.
        fake = self.fake(stack=(400, {"code": "SIGN_UP_NOT_ENABLED", "error": "echoed cmux-rev-0e6ba145@mailinator.com"}))
        code, body, _ = self.run_preflight(fake)
        self.assertEqual(code, 1)
        self.assertEqual(self.codes(body), [("review.demo_account.sign_in", "error")])
        message = body["issues"][0]["message"]
        self.assertIn("HTTP 400 (SIGN_UP_NOT_ENABLED)", message)
        self.assertNotIn("echoed", message)

    @_fork_case("PreflightTests")
    def test_a_demo_account_the_app_does_not_know_blocks_before_any_code(self):
        fake = self.fake(demo="someone-else@mailinator.com")
        code, body, _ = self.run_preflight(fake)
        self.assertEqual((code, self.codes(body)), (1, [("review.demo_account.unknown", "error")]))
        self.assertIn("cmux-rev-0e6ba145@mailinator.com", body["issues"][0]["message"])
        self.assertEqual(fake.sign_in_codes(), [])
        fake = self.fake(required=False)
        self.assertEqual(self.codes(self.run_preflight(fake)[1]), [("review.demo_account.missing", "error")])

    @_fork_case("PreflightTests")
    def test_no_code_while_a_reviewer_may_be_signing_in_or_when_asked_not_to(self):
        # A new code would be the newest email in the inbox the notes send the reviewer to.
        for state in ("WAITING_FOR_REVIEW", "IN_REVIEW"):
            fake = self.fake(state=state)
            code, body, _ = self.run_preflight(fake)
            self.assertEqual((code, self.codes(body)), (0, [("review.demo_account.sign_in", "info")]), state)
            self.assertEqual(fake.sign_in_codes(), [], state)
        fake = self.fake()
        code, body, _ = self.run_preflight(fake, "--no-send-code")
        self.assertEqual((code, self.codes(body)), (0, [("review.demo_account.sign_in", "info")]))
        self.assertEqual(fake.sign_in_codes(), [])

    @_fork_case("PreflightTests")
    def test_age_rating_answers_that_differ_from_the_record_block(self):
        answers = json.loads((ROOT / "cmux-next-ios/AppStoreReview/age-rating.json").read_text())["answers"]
        fake = self.fake(answers=dict(answers, unrestrictedWebAccess=False, newQuestion=True))
        code, body, _ = self.run_preflight(fake)
        self.assertEqual(code, 1)
        self.assertEqual(self.codes(body), [("age_rating.unrecorded", "error"), ("age_rating.mismatch", "error")])
        self.assertIn("unrestrictedWebAccess=False", body["issues"][1]["message"])

    @_fork_case("PreflightTests")
    def test_the_report_blocks_on_the_preflight_and_names_the_guidelines(self):
        import app_review_gate as gate
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "asc-preflight.json"
            path.write_text(json.dumps({"issues": [
                {"severity": "error", "code": "review.demo_account.sign_in", "message": "no code"},
                {"severity": "error", "code": "age_rating.mismatch", "message": "differs"},
                {"severity": "info", "code": "review.demo_account.sign_in", "message": "not tried"}]}))
            found = [(f["rule"], f["guideline"], f["severity"]) for f in gate.asc_findings(path)]
        self.assertEqual(found, [("asc.review.demo_account.sign_in", "2.1", "blocker"),
                                 ("asc.age_rating.mismatch", "2.3.6", "blocker"),
                                 ("asc.review.demo_account.sign_in", "2.1", "info")])

    @_fork_case("PreflightTests")
    def test_the_sign_in_constants_are_the_app_store_builds(self):
        auth = (ROOT / "Packages/Shared/CmuxAuthRuntime/Sources/CmuxAuthRuntime/Coordinator/AuthConfig.swift").read_text()
        self.assertIn(f'productionProjectId = "{pkg.STACK_PRODUCTION_PROJECT_ID}"', auth)
        config_tests = (ROOT / "Packages/Shared/CmuxAuthRuntime/Tests/CmuxAuthRuntimeTests/AuthConfigTests.swift").read_text()
        self.assertIn(f'config.magicLinkCallbackURL == "{pkg.STACK_CALLBACK_URL}"', config_tests)
        self.assertEqual(pkg.app_demo_account(ROOT), "cmux-rev-0e6ba145@mailinator.com")

    @_fork_case("PreflightTests")
    def test_a_stack_base_off_loopback_is_refused(self):
        old = os.environ.get("CMUX_STACK_API_BASE_URL")
        os.environ["CMUX_STACK_API_BASE_URL"] = "https://example.com"
        try:
            with self.assertRaises(pkg.PackageError):
                pkg.stack_base()
        finally:
            if old is None:
                os.environ.pop("CMUX_STACK_API_BASE_URL", None)
            else:
                os.environ["CMUX_STACK_API_BASE_URL"] = old


_FORK_CLASSES.update({"NotesTests": NotesTests, "ListingTests": ListingTests, "ApiTests": ApiTests, "InternalNotesTests": InternalNotesTests, "CheckoutTests": CheckoutTests, "PreflightTests": PreflightTests})


if __name__ == "__main__":
    unittest.main()
