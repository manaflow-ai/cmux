"""cmux-next-ios/scripts/app_review_gate.py: each rejection class is caught on a fixture of the
NEXT iOS app (cmux-next-ios), and the real history names detectors that exist."""

from __future__ import annotations

import json
import multiprocessing
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path


def _safe_load_yaml(stream):
    import yaml  # noqa: PLC0415

    return yaml.load(stream, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, os.path.dirname(str(ROOT / "cmux-next-ios/scripts/app_review_gate.py")))
import app_review_gate as gate  # noqa: E402  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)


def write(root: Path, rel: str, text: str) -> None:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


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


class AppReviewGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is AppReviewGateTests:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/app-info/en-US.json",
              json.dumps({"name": "cmux", "subtitle": "x", "privacyPolicyUrl": "https://cmux.com/privacy-policy"}))
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux for iPhone", "supportUrl": "https://cmux.com/support"}))
        for family in ("iphone", "ipad"):
            write(self.root, f"cmux-next-ios/AppStoreReview/screenshots/en-US/{family}/1.png", "png")
        write(self.root, "cmux-next-ios/project.yml",
              "configs:\n  TestFlight: release\n  AppStore: release\nsettings:\n  MARKETING_VERSION: 1.2.0\n  configs:\n"
              "    AppStore:\n      CMUX_MOBILE_APP_BUNDLE_ID: com.cmux.app\n      MARKETING_VERSION: 1.0.0\n"
              "targets:\n  CmuxMobileApp:\n    type: application\n"
              "    settings:\n      base:\n        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n      configs:\n"
              "        TestFlight:\n          CMUX_MOBILE_ENTITLEMENTS_NO: App/CmuxMobileApp-TestFlight.entitlements\n"
              "          CMUX_MOBILE_APPLE_SIGN_IN: \"YES\"\n"
              "        AppStore:\n          CMUX_MOBILE_ENTITLEMENTS_NO: App/CmuxMobileApp-TestFlight.entitlements\n"
              "          CMUX_MOBILE_APPLE_SIGN_IN: \"YES\"\n"
              "    info:\n      path: App/Info.plist\n      properties:\n        ITSAppUsesNonExemptEncryption: false\n")
        write(self.root, "cmux-next-ios/App/CmuxMobileApp-TestFlight.entitlements",
              plistlib.dumps({"aps-environment": "production", "com.apple.developer.applesignin": ["Default"]}).decode())
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/Welcome.swift",
              'let a = "Continue with Apple"; let g = "Continue with Google"; let h = "Continue with GitHub"\n')
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/SettingsPages.swift",
              'Text("Delete Account").accessibilityIdentifier("settings.deleteAccount")\n')
        write(self.root, "cmux-next-ios/UITests/AppReviewGateUITests.swift", "func testX() {}\n")
        write(self.root, "cmux-next-ios/AppStoreReview/rejection-history.json",
              json.dumps({"rejections": [{"date": "d", "guideline": "1.5", "summary": "s", "detectors": ["uitest:testX"]}]}))

    def tearDown(self) -> None:
        if hasattr(self, "tmp"):
            self.tmp.cleanup()

    def run_lint(self, lane: str = "appstore") -> list[str]:
        lint = gate.Lint(self.root, lane)
        lint.check_metadata()
        if lint.check_next_app_present():
            lint.check_sources()
        lint.check_history()
        return lint

    def rules(self, lint) -> set[str]:
        return {f.rule for f in lint.findings if f.severity == "blocker"}

    @_fork_case("AppReviewGateTests")
    def test_clean_fixture_has_no_blockers(self) -> None:
        self.assertEqual(self.rules(self.run_lint()), set())

    @_fork_case("AppReviewGateTests")
    def test_missing_support_url_blocks(self) -> None:
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux for iPhone"}))
        self.assertIn("metadata.support-url", self.rules(self.run_lint()))

    def screenshot_findings(self, families: str | None) -> set[str]:
        """The screenshot blockers with only an iphone folder, for an app
        target built for `families` (None: project.yml never sets it)."""
        shutil.rmtree(self.root / "cmux-next-ios/AppStoreReview/screenshots/en-US/ipad")
        project = self.root / "cmux-next-ios/project.yml"
        if families is not None:
            project.write_text(project.read_text().replace(
                "        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n",
                f"        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n        TARGETED_DEVICE_FAMILY: \"{families}\"\n"))
        return {f.message for f in self.run_lint().findings if f.rule == "metadata.screenshots"}

    @_fork_case("AppReviewGateTests")
    def test_an_iphone_only_app_needs_no_ipad_screenshots(self) -> None:
        # App Store Connect: iPad screenshots are "Required if app runs on iPad".
        self.assertEqual(self.screenshot_findings("1"), set())

    @_fork_case("AppReviewGateTests")
    def test_an_app_that_runs_on_ipad_needs_ipad_screenshots(self) -> None:
        self.assertEqual(self.screenshot_findings("1,2"), {"no ipad screenshots"})

    @_fork_case("AppReviewGateTests")
    def test_an_app_with_no_device_family_runs_on_ipad_too(self) -> None:
        # xcodegen's and Xcode's iOS default is "1,2".
        self.assertEqual(self.screenshot_findings(None), {"no ipad screenshots"})

    @_fork_case("AppReviewGateTests")
    def test_an_iphone_only_app_still_needs_iphone_screenshots(self) -> None:
        shutil.rmtree(self.root / "cmux-next-ios/AppStoreReview/screenshots/en-US/iphone")
        self.assertEqual(self.screenshot_findings("1"), {"no iphone screenshots"})

    @_fork_case("AppReviewGateTests")
    def test_the_real_app_targets_iphone_and_ipad(self) -> None:
        # Every shipping build in the real project.yml is native on both families.
        self.assertEqual(gate.app_device_families(ROOT), frozenset({"1", "2"}))

    @_fork_case("AppReviewGateTests")
    def test_a_debug_only_family_does_not_change_the_shipping_family(self) -> None:
        project = self.root / "cmux-next-ios/project.yml"
        project.write_text(project.read_text().replace(
            "        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n",
            "        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n        TARGETED_DEVICE_FAMILY: \"1\"\n"
            "      configs:\n        Debug:\n          TARGETED_DEVICE_FAMILY: \"1,2\"\n"))
        self.assertEqual(gate.app_device_families(self.root), frozenset({"1"}))

    @_fork_case("AppReviewGateTests")
    def test_families_prints_the_shipped_families(self) -> None:
        # ios-review-gate.yml uses this output to require the native iPad leg.
        out = subprocess.run([sys.executable, "-I", str(ROOT / "cmux-next-ios/scripts/app_review_gate.py"), "families",
                              "--source-root", str(ROOT)], capture_output=True, text=True, check=True).stdout
        self.assertEqual(out.strip(), "1,2")

    @_fork_case("AppReviewGateTests")
    def test_missing_account_deletion_blocks(self) -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/SettingsPages.swift", 'Text("Account")\n')
        self.assertIn("account.deletion", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_external_purchase_link_blocks(self) -> None:
        write(self.root, "cmux-next-ios/App/Buy.swift", 'let u = URL(string: "https://checkout.stripe.com/x")\n')
        self.assertIn("iap.external-purchase", self.rules(self.run_lint()))

    # Classes mapped from the public rejection lists (hq docs/handbook/app-review-rejections.md).

    def write_chief(self, consent: str, report: str = "ChiefReport.open(conversationID: id)") -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/Chief.swift",
              f"final class ChiefSession {{}}\n{consent}\n{report}\n")

    @_fork_case("AppReviewGateTests")
    def test_ai_chat_without_consent_blocks(self) -> None:
        self.write_chief(consent="")
        self.assertIn("ai.consent", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_ai_consent_must_name_the_providers(self) -> None:
        self.write_chief(consent='let k = "cmuxMobile.chief.aiSharingConsent"; let p = String(localized: "p", defaultValue: "our AI")')
        self.assertIn("ai.consent", self.rules(self.run_lint()))

    NAMED = ('let k = "cmuxMobile.chief.aiSharingConsent"; '
             'let a = String(localized: "a", defaultValue: "Anthropic (Claude)"); '
             'let o = String(localized: "o", defaultValue: "OpenAI (Codex)")')
    GATED = ("conversation.sendGate = { retry in guard !ChiefAIConsent.isGranted "
             "else { return true }; return false }")

    @_fork_case("AppReviewGateTests")
    def test_ai_consent_naming_the_providers_passes(self) -> None:
        self.write_chief(consent=f"{self.NAMED}\n{self.GATED}")
        self.assertEqual(self.rules(self.run_lint()), set())

    @_fork_case("AppReviewGateTests")
    def test_ai_consent_only_on_the_send_button_blocks(self) -> None:
        # Asked in the Send button's handler alone: Return and the effect picker skip it.
        self.write_chief(consent=f"{self.NAMED}\nfunc sendTapped() {{ if !ChiefAIConsent.isGranted {{ return }} }}")
        self.assertIn("ai.consent", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_ai_consent_naming_one_fixed_list_blocks(self) -> None:
        # The question named "Anthropic (Claude) and OpenAI" whatever engine Chief ran on: a Chief on
        # Gemini or cmux models sent to a company it never named.
        fixed = ('let k = "cmuxMobile.chief.aiSharingConsent"; '
                 'let p = String(localized: "p", defaultValue: "Anthropic (Claude) and OpenAI")')
        self.write_chief(consent=f"{fixed}\nconversation.sendGate = {{ retry in guard !ChiefAIConsent.isGranted "
                                 "else {{ return true }}; return false }}")
        self.assertIn("ai.consent", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_ai_chat_without_a_report_control_blocks(self) -> None:
        self.write_chief(consent='let k = "aiSharingConsent"; let p = String(localized: "p", defaultValue: "Anthropic and OpenAI")',
                         report="")
        self.assertIn("ugc.report", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_unfinished_copy_blocks(self) -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/Labs.swift",
              'Text("Adds a toggle. Still in progress.")\n// Text("coming soon") in a comment is fine\n')
        lint = self.run_lint()
        self.assertEqual([f.where for f in lint.findings if f.rule == "copy.unfinished"],
                         ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/Labs.swift:1"])

    @_fork_case("AppReviewGateTests")
    def test_an_ipv4_only_lookup_and_an_allow_pre_prompt_warn(self) -> None:
        write(self.root, "cmux-next-ios/App/Net.swift",
              'let h = gethostbyname(name)\nlet u = "http://10.0.0.1:8080/x"\nButton("Allow Camera") {}\n')
        found = {(f.rule, f.severity) for f in self.run_lint().findings}
        self.assertIn(("net.ipv4-only", "warning"), found)
        self.assertIn(("privacy.pre-prompt", "warning"), found)

    @_fork_case("AppReviewGateTests")
    def test_a_decorated_name_or_a_competitor_keyword_blocks(self) -> None:
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/app-info/en-US.json",
              json.dumps({"name": "cmux: Best Agent App", "subtitle": "x", "privacyPolicyUrl": "https://cmux.com/privacy-policy"}))
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux", "keywords": "agent,ChatGPT,terminal", "supportUrl": "https://cmux.com/support"}))
        rules = self.rules(self.run_lint())
        self.assertIn("metadata.decoration", rules)
        self.assertIn("metadata.competitor-terms", rules)

    @_fork_case("AppReviewGateTests")
    def test_the_real_app_asks_before_sharing_with_ai_and_can_report(self) -> None:
        lint = gate.Lint(ROOT, "appstore")
        lint.check_sources()
        self.assertEqual({f.rule for f in lint.findings} & {"ai.consent", "ugc.report", "copy.unfinished"}, set())

    @_fork_case("AppReviewGateTests")
    def test_a_source_without_the_next_app_is_never_a_pass(self) -> None:
        # main ships the classic ios/ app today; the gate judges NEXT only.
        (self.root / "cmux-next-ios/project.yml").unlink()
        self.assertIn("source.not-next", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_the_app_store_lane_needs_the_app_store_configuration(self) -> None:
        project = self.root / "cmux-next-ios/project.yml"
        lint = gate.Lint(self.root, "appstore")
        lint.check_appstore_config()
        self.assertEqual(self.rules(lint), set())
        project.write_text(project.read_text().replace("com.cmux.app", "dev.cmux.app.internal"))
        lint = gate.Lint(self.root, "appstore")
        lint.check_appstore_config()
        self.assertIn("appstore.bundle-id", self.rules(lint))
        project.write_text(project.read_text().replace("  AppStore: release\n", ""))
        lint = gate.Lint(self.root, "appstore")
        lint.check_appstore_config()
        self.assertIn("appstore.config-missing", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_the_internal_submission_lane_needs_testflight_and_cmux_internals_bundle(self) -> None:
        project = self.root / "cmux-next-ios/project.yml"
        project.write_text(project.read_text().replace(
            "  configs:\n    AppStore:", "  configs:\n    TestFlight:\n      CMUX_MOBILE_APP_BUNDLE_ID: dev.cmux.app.internal\n    AppStore:"))
        lint = gate.Lint(self.root, "internal-submission")
        lint.check_appstore_config()
        self.assertEqual(self.rules(lint), set())
        project.write_text(project.read_text().replace(
            "CMUX_MOBILE_APP_BUNDLE_ID: dev.cmux.app.internal", "CMUX_MOBILE_APP_BUNDLE_ID: dev.cmux.app.other"))
        lint = gate.Lint(self.root, "internal-submission")
        lint.check_appstore_config()
        self.assertIn("appstore.bundle-id", self.rules(lint))
        project.write_text(project.read_text().replace("  TestFlight: release\n", ""))
        lint = gate.Lint(self.root, "internal-submission")
        lint.check_appstore_config()
        self.assertIn("appstore.config-missing", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_only_the_submission_lanes_run_the_configuration_check_in_lint(self) -> None:
        checked = {}
        for lane in gate.LANES:
            out = self.root / f"lint-{lane}.json"
            gate.main(["lint", "--source-root", str(self.root), "--lane", lane, "--json", str(out)])
            checked[lane] = "appstore-config" in json.loads(out.read_text())["checked"]
        self.assertEqual(checked, {"appstore": True, "internal": False, "internal-submission": True})

    @_fork_case("AppReviewGateTests")
    def test_the_internal_submission_lane_holds_entitlements_to_the_app_store_rules(self) -> None:
        ents = {"get-task-allow": True, "aps-environment": "development",
                "com.apple.developer.networking.networkextension": ["packet-tunnel-provider"]}
        submission = gate.Lint(self.root, "internal-submission")
        submission.check_entitlements(ents, "x")
        internal = gate.Lint(self.root, "internal")
        internal.check_entitlements(ents, "x")
        self.assertEqual(self.rules(submission), {"entitlement.debug", "entitlement.aps", "entitlement.vpn"})
        self.assertEqual(self.rules(internal), set(), "the ordinary internal lane is unchanged")

    @_fork_case("AppReviewGateTests")
    def test_the_internal_submission_binary_must_be_cmux_internal_without_vpn(self) -> None:
        app = self.root / "Payload/CmuxMobileApp.app"
        app.mkdir(parents=True)
        (app / "PrivacyInfo.xcprivacy").write_text("x")
        (app / "CmuxMobileApp").write_bytes(b"\x00NEVPNManager\x00")
        for bundle_id, lane, want in (("dev.cmux.app.internal", "internal-submission", {"api.vpn"}),
                                      ("com.cmux.app", "internal-submission", {"api.vpn", "binary.bundle-id"}),
                                      ("dev.cmux.app.internal", "internal", set())):
            (app / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleExecutable": "CmuxMobileApp", "CFBundleIdentifier": bundle_id,
                "ITSAppUsesNonExemptEncryption": False, "CmuxMobileAppleSignIn": "YES"}))
            lint = gate.Lint(self.root, lane)
            lint.check_app_bundle(app)
            self.assertEqual(self.rules(lint) & {"api.vpn", "binary.bundle-id"}, want, (bundle_id, lane))

    @_fork_case("AppReviewGateTests")
    def test_an_internal_submission_is_never_judged_without_asc_validate(self) -> None:
        out = self.root / "report.md"
        for lane, want in (("internal-submission", True), ("internal", False), ("appstore", False)):
            lint_json = self.root / f"lint-{lane}.json"
            lint_json.write_text(json.dumps({"lane": lane, "checked": [], "findings": []}))
            gate.main(["report", "--lint", str(lint_json), "--asc-skipped", "--out", str(out)])
            self.assertEqual("asc validate did not run" in out.read_text(), want, lane)

    @_fork_case("AppReviewGateTests")
    def test_asc_validates_the_app_store_configurations_version(self) -> None:
        self.assertEqual(gate.marketing_version(self.root, "appstore"), "1.0.0")
        self.assertEqual(gate.marketing_version(self.root, "internal"), "1.2.0")
        # cmux INTERNAL as a submission: the TestFlight configuration sets no version of its own.
        self.assertEqual(gate.marketing_version(self.root, "internal-submission"), "1.2.0")

    @_fork_case("AppReviewGateTests")
    def test_missing_store_metadata_is_a_clear_blocker(self) -> None:
        import shutil
        shutil.rmtree(self.root / "cmux-next-ios/AppStoreReview/metadata")
        lint = self.run_lint()
        self.assertIn("metadata.missing", self.rules(lint))
        self.assertTrue(any("cmux-next-ios/AppStoreReview/metadata" in f.message for f in lint.findings))

    @_fork_case("AppReviewGateTests")
    def test_a_raw_error_dump_in_user_text_warns_but_a_log_line_does_not(self) -> None:
        rel = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/Failing.swift"
        write(self.root, rel,
              'log.error("failed: \\(String(describing: error), privacy: .public)")\n'
              'let shown = UserFacingError.message(error)\n'
              '// was: (error as? LocalizedError)?.errorDescription ?? String(describing: error)\n')
        lint = self.run_lint()
        self.assertEqual([f for f in lint.findings if f.rule == "ux.raw-error"], [])
        write(self.root, rel, 'failure = (error as? LocalizedError)?.errorDescription ?? String(describing: error)\n')
        write(self.root, "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests/FailingTests.swift",
              'let text = x ?? String(describing: error)\n')
        lint = self.run_lint()
        raw = [f for f in lint.findings if f.rule == "ux.raw-error"]
        self.assertEqual([(f.severity, f.where) for f in raw], [("warning", f"{rel}:1")])
        self.assertNotIn("ux.raw-error", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_google_and_github_without_apple_block(self) -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/Welcome.swift",
              'let g = "Continue with Google"; let h = "Continue with GitHub"\n')
        self.assertIn("signin.apple", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_apple_sign_in_off_in_every_shipping_configuration_blocks(self) -> None:
        # Debug hides the Apple button; a shipping configuration must turn it on.
        project = self.root / "cmux-next-ios/project.yml"
        project.write_text(project.read_text().replace('"YES"', '"NO"'))
        self.assertIn("signin.apple-shipping", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_apple_sign_in_is_judged_in_this_lanes_configuration_only(self) -> None:
        # TestFlight turning it on proves nothing about the AppStore build.
        project = self.root / "cmux-next-ios/project.yml"
        text = project.read_text()
        head, tail = text.split("        AppStore:\n", 1)
        project.write_text(head + "        AppStore:\n" + tail.replace('"YES"', '"NO"', 1))
        self.assertIn("signin.apple-shipping", self.rules(self.run_lint("appstore")))
        self.assertNotIn("signin.apple-shipping", self.rules(self.run_lint("internal")))

    @_fork_case("AppReviewGateTests")
    def test_a_missing_app_store_entitlements_file_blocks(self) -> None:
        (self.root / "cmux-next-ios/App/CmuxMobileApp-TestFlight.entitlements").unlink()
        self.assertIn("signin.apple-entitlement", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_a_configuration_with_no_entitlements_blocks(self) -> None:
        project = self.root / "cmux-next-ios/project.yml"
        text = project.read_text()
        head, tail = text.split("        AppStore:\n", 1)
        tail = tail.replace("          CMUX_MOBILE_ENTITLEMENTS_NO: App/CmuxMobileApp-TestFlight.entitlements\n", "", 1)
        project.write_text(head + "        AppStore:\n" + tail)
        self.assertIn("signin.apple-entitlement", self.rules(self.run_lint()))

    def bundle(self, **info) -> Path:
        app = self.root / "Payload/CmuxMobileApp.app"
        app.mkdir(parents=True, exist_ok=True)
        body = {"CFBundleExecutable": "CmuxMobileApp", "ITSAppUsesNonExemptEncryption": False,
                "CmuxMobileAppleSignIn": "YES", "CFBundleIdentifier": "com.cmux.app",
                "CmuxMobileSourceCommit": "a" * 40}
        body.update(info)
        (app / "Info.plist").write_bytes(plistlib.dumps(body))
        (app / "PrivacyInfo.xcprivacy").write_text("x")
        (app / "CmuxMobileApp").write_bytes(b"\x00")
        return app

    @_fork_case("AppReviewGateTests")
    def test_the_binary_must_be_this_lanes_app_from_the_judged_commit(self) -> None:
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(self.bundle(), "a" * 40)
        self.assertFalse({"binary.bundle-id", "binary.source-commit"} & self.rules(lint))
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(self.bundle(CFBundleIdentifier="dev.cmux.app.internal"), "a" * 40)
        self.assertIn("binary.bundle-id", self.rules(lint))
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(self.bundle(CmuxMobileSourceCommit="b" * 40), "a" * 40)
        self.assertIn("binary.source-commit", self.rules(lint))
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(self.bundle(CmuxMobileSourceCommit=""), "a" * 40)
        self.assertIn("binary.source-commit", self.rules(lint))
        lint = gate.Lint(self.root, "internal")
        lint.check_app_bundle(self.bundle(), "a" * 40)
        self.assertIn("binary.bundle-id", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_app_store_entitlements_without_sign_in_with_apple_block(self) -> None:
        write(self.root, "cmux-next-ios/App/CmuxMobileApp-TestFlight.entitlements",
              plistlib.dumps({"aps-environment": "production"}).decode())
        self.assertIn("signin.apple-entitlement", self.rules(self.run_lint()))

    def write_billing(self, notes: str | None = None, plans: str | None = None) -> None:
        """A selling app: StoreKit, the plans screen and review notes as the real tree has them."""
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBilling/LiveStoreKitClient.swift",
              "import StoreKit\nfunc restore() async throws { try await AppStore.sync() }\n")
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBillingUI/MobilePlansView.swift", plans if plans is not None else (
            'import StoreKit\nButton("Restore Purchases") { restorePurchases() }\n'
            'let v = x.manageSubscriptionsSheet(isPresented: $m)\n'
            'let terms = URL(string: "https://cmux.com/terms-of-service")!\n'
            'let privacy = URL(string: "https://cmux.com/privacy-policy")!\n'
            'let d = "Subscriptions renew automatically at the end of each month."\n'))
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc.txt", notes if notes is not None else (
            '## comment\nSettings > "Plan" opens "Plans". "Subscribe" buys in the Sandbox.\n'
            '"Restore Purchases" is there; "Manage Subscription" opens Apple\'s settings.\n'))
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux for iPhone. Terms of Use: https://cmux.com/terms-of-service",
                          "supportUrl": "https://cmux.com/support"}))

    def iap_rules(self) -> set[str]:
        return {f.rule for f in self.run_lint().findings if f.rule.startswith(("iap.", "metadata.subscription"))}

    @_fork_case("AppReviewGateTests")
    def test_an_app_without_storekit_has_no_subscription_rules(self) -> None:
        self.assertEqual(self.iap_rules(), set())

    @_fork_case("AppReviewGateTests")
    def test_a_selling_app_with_restore_terms_and_notes_passes(self) -> None:
        self.write_billing()
        self.assertEqual(self.iap_rules(), set())
        self.assertIn("subscriptions", self.run_lint().checked)

    @_fork_case("AppReviewGateTests")
    def test_storekit_without_restore_or_renewal_terms_blocks(self) -> None:
        self.write_billing(plans="import StoreKit\nText(\"Plans\")\n")
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBilling/LiveStoreKitClient.swift", "import StoreKit\n")
        rules = self.iap_rules()
        self.assertTrue({"iap.restore", "iap.disclosure"} <= rules, rules)
        self.assertIn("iap.manage", {f.rule for f in self.run_lint().findings if f.severity == "warning"})

    @_fork_case("AppReviewGateTests")
    def test_review_notes_that_say_the_app_sells_nothing_block(self) -> None:
        self.write_billing(notes="Payments: the app sells no digital goods and has no purchase links.\n")
        self.assertIn("iap.review-notes", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_review_notes_must_name_the_plan_row_and_restore(self) -> None:
        self.write_billing(notes='Settings > "Plan" opens the plans. Buy in the Sandbox.\n')
        messages = [f.message for f in self.run_lint().findings if f.rule == "iap.review-notes"]
        self.assertEqual(len(messages), 1)
        self.assertIn('"Restore Purchases"', messages[0])

    @_fork_case("AppReviewGateTests")
    def test_a_listing_without_a_terms_link_blocks_a_selling_app(self) -> None:
        self.write_billing()
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux for iPhone", "supportUrl": "https://cmux.com/support"}))
        self.assertIn("metadata.subscription-terms", self.rules(self.run_lint()))

    INTERNAL_NOTES = "cmux-next-ios/AppStoreReview/review-notes-asc-internal.txt"
    TRUTHFUL_INTERNAL_NOTES = ('## comment: "Subscribe" in a comment line is not sent\n'
                               'Settings > "Plan" shows the account\'s current plan.\n'
                               "This version offers no purchase, no subscription and no external purchase link.\n")

    def write_no_sale(self, internal_notes: str, bundles: str = '"dev.cmux.app.internal"') -> None:
        """A selling tree (write_billing) whose app lists cmux INTERNAL in
        appsWithoutSubscriptions (cmux#50453), with INTERNAL's own notes."""
        self.write_billing()
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBilling/BillingPurchaseAvailability.swift",
              f"public struct BillingPurchaseAvailability {{\n"
              f"    public static let appsWithoutSubscriptions: Set<String> = [{bundles}]\n}}\n")
        write(self.root, self.INTERNAL_NOTES, internal_notes)

    def iap_findings(self, lane: str) -> dict[str, list[str]]:
        found: dict[str, list[str]] = {}
        for f in self.run_lint(lane).findings:
            if f.rule.startswith(("iap.", "metadata.subscription")):
                found.setdefault(f.rule, []).append(f"{f.severity}: {f.message}")
        return found

    @_fork_case("AppReviewGateTests")
    def test_internal_notes_that_promise_a_purchase_block_a_build_that_sells_nothing(self) -> None:
        self.write_no_sale('Settings > "Plan" opens "Plans". "Subscribe" buys in the Sandbox.\n'
                           '"Restore Purchases" is there; "Manage Subscription" opens Apple\'s settings.\n')
        found = self.iap_findings("internal-submission")
        self.assertEqual(set(found), {"iap.review-notes"}, found)
        message = found["iap.review-notes"][0]
        self.assertTrue(message.startswith("blocker: "), message)
        for word in (self.INTERNAL_NOTES, '"Subscribe"', '"Restore Purchases"', '"Manage Subscription"', "Sandbox",
                     "dev.cmux.app.internal"):
            self.assertIn(word, message)

    @_fork_case("AppReviewGateTests")
    def test_internal_notes_must_still_name_the_plan_row(self) -> None:
        self.write_no_sale("This version offers no purchase.\n")
        self.assertIn('never names "Plan"', self.iap_findings("internal-submission")["iap.review-notes"][0])

    @_fork_case("AppReviewGateTests")
    def test_truthful_internal_notes_pass_and_the_selling_rules_do_not_apply(self) -> None:
        self.write_no_sale(self.TRUTHFUL_INTERNAL_NOTES)
        # No restore, renewal terms, manage sheet or listing Terms link: a build that sells nothing owes none.
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBillingUI/MobilePlansView.swift",
              'import StoreKit\nText("Plans")\n')
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBilling/LiveStoreKitClient.swift",
              "import StoreKit\n")
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux for iPhone", "supportUrl": "https://cmux.com/support"}))
        self.assertEqual(self.iap_findings("internal-submission"), {})
        self.assertIn("subscriptions", self.run_lint("internal-submission").checked)

    @_fork_case("AppReviewGateTests")
    def test_the_internal_notes_in_the_repository_pass_the_inverted_rule(self) -> None:
        gate_file = ROOT / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/BillingGate.swift"
        if gate_file.is_file() and gate.billing_enabled({gate_file: gate_file.read_text()}) is False:
            # Billing off hides Settings > Plan in every build: the notes name no Plan row
            # (test_the_repository_notes_pass_while_billing_is_off judges them).
            self.skipTest("billing is off (BillingGate)")
        self.write_no_sale((ROOT / self.INTERNAL_NOTES).read_text())
        self.assertEqual(self.iap_findings("internal-submission"), {})

    @_fork_case("AppReviewGateTests")
    def test_internal_notes_are_held_to_the_selling_rules_while_the_app_sells(self) -> None:
        # Before the app lists dev.cmux.app.internal (cmux#50453), or once INTERNAL gets
        # subscriptions and leaves the list, its build shows the purchase controls.
        for bundles in ("", '"some.other.app"'):
            with self.subTest(bundles=bundles):
                self.write_no_sale(self.TRUTHFUL_INTERNAL_NOTES, bundles=bundles)
                found = self.iap_findings("internal-submission")
                self.assertEqual(set(found), {"iap.review-notes"}, found)
                self.assertIn(self.INTERNAL_NOTES, found["iap.review-notes"][0])
                self.assertIn('never names "Restore Purchases"', found["iap.review-notes"][0])

    @_fork_case("AppReviewGateTests")
    def test_the_appstore_lane_is_unchanged_by_the_internal_no_sale_list(self) -> None:
        # com.cmux.app sells: its lane reads review-notes-asc.txt with every selling rule,
        # whatever INTERNAL's notes or list say.
        self.write_no_sale(self.TRUTHFUL_INTERNAL_NOTES)
        self.assertEqual(self.iap_findings("appstore"), {})
        self.write_no_sale('"Subscribe" "Restore Purchases" "Manage Subscription" Sandbox\n',
                           bundles='"dev.cmux.app.internal", "com.cmux.app.not-this-one"')
        self.assertEqual(self.iap_findings("appstore"), {})
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc.txt", self.TRUTHFUL_INTERNAL_NOTES)
        found = self.iap_findings("appstore")
        self.assertEqual(set(found), {"iap.review-notes"}, found)
        self.assertIn("cmux-next-ios/AppStoreReview/review-notes-asc.txt", found["iap.review-notes"][0])
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBillingUI/MobilePlansView.swift",
              'import StoreKit\nText("Plans")\n')
        self.assertTrue({"iap.restore", "iap.disclosure", "iap.manage"} <= set(self.iap_findings("appstore")))

    BILLING_GATE = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/BillingGate.swift"

    def write_billing_off(self, notes: str, enabled: str = "false") -> None:
        """A selling tree (write_billing) whose BillingGate turns billing off (v1)."""
        self.write_billing(notes=notes)
        write(self.root, self.BILLING_GATE, f"public enum BillingGate {{\n    public static let billingEnabled = {enabled}\n}}\n")

    @_fork_case("AppReviewGateTests")
    def test_billing_off_notes_that_promise_a_purchase_block(self) -> None:
        selling = ('Settings > "Plan" opens "Plans". "Subscribe" buys in the Sandbox.\n'
                   '"Restore Purchases" is there; "Manage Subscription" opens Apple\'s settings.\n')
        self.write_billing_off(selling)
        write(self.root, self.INTERNAL_NOTES, selling)
        for lane in ("appstore", "internal-submission", "internal"):
            with self.subTest(lane=lane):
                found = self.iap_findings(lane)
                self.assertEqual(set(found), {"iap.review-notes"}, found)
                message = found["iap.review-notes"][0]
                self.assertTrue(message.startswith("blocker: "), message)
                for word in ('"Subscribe"', '"Restore Purchases"', '"Manage Subscription"', "Sandbox", "BillingGate"):
                    self.assertIn(word, message)

    @_fork_case("AppReviewGateTests")
    def test_billing_off_with_truthful_notes_owes_no_selling_rule(self) -> None:
        # StoreKit still linked, no restore, terms or listing Terms link: billing off owes none of them.
        self.write_billing_off("This version offers no purchase, no subscription and no external purchase link.\n")
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc-internal.txt",
              "This version offers no purchase, no subscription and no external purchase link.\n")
        write(self.root, "Packages/iOS/CmuxMobileBilling/Sources/CmuxMobileBillingUI/MobilePlansView.swift", 'import StoreKit\nText("Plans")\n')
        write(self.root, "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json",
              json.dumps({"description": "cmux for iPhone", "supportUrl": "https://cmux.com/support"}))
        for lane in ("appstore", "internal-submission"):
            with self.subTest(lane=lane):
                self.assertEqual(self.iap_findings(lane), {})

    @_fork_case("AppReviewGateTests")
    def test_billing_on_keeps_every_selling_rule(self) -> None:
        self.write_billing_off("This version offers no purchase.\n", enabled="true")
        self.assertIn("iap.review-notes", self.iap_findings("appstore"))

    @_fork_case("AppReviewGateTests")
    def test_the_repository_notes_pass_while_billing_is_off(self) -> None:
        if gate.billing_enabled({ROOT / self.BILLING_GATE: (ROOT / self.BILLING_GATE).read_text()}) is not False:
            self.skipTest("billing is on in this tree")
        self.write_billing_off((ROOT / "cmux-next-ios/AppStoreReview/review-notes-asc.txt").read_text())
        write(self.root, self.INTERNAL_NOTES, (ROOT / self.INTERNAL_NOTES).read_text())
        for lane in ("appstore", "internal-submission"):
            with self.subTest(lane=lane):
                self.assertEqual(self.iap_findings(lane), {})

    @_fork_case("AppReviewGateTests")
    def test_billing_off_blocks_a_listing_that_sells(self) -> None:
        self.privacy_link()
        self.write_billing_off("Sign in with the demo account {{DEMO_ACCOUNT_EMAIL}}.\n")
        rel = "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json"
        write(self.root, rel, json.dumps({"description": "cmux Go and cmux Pro are optional monthly subscriptions."}))
        lint = gate.Lint(self.root, "appstore")
        lint.check_common_rejection_rules({})
        claims = [f for f in lint.findings if f.rule == "metadata.iap-claim"]
        self.assertEqual([f.severity for f in claims], ["blocker"], claims)
        write(self.root, rel, json.dumps({"description": "cmux for iPhone. Terms of Use: https://cmux.com/terms-of-service"}))
        lint = gate.Lint(self.root, "appstore")
        lint.check_common_rejection_rules({})
        self.assertEqual([f for f in lint.findings if f.rule == "metadata.iap-claim"], [])

    @_fork_case("AppReviewGateTests")
    def test_the_ordinary_internal_lane_keeps_the_appstore_notes_rule(self) -> None:
        # The TestFlight nightly lane submits nothing: it judges as it did before.
        self.write_no_sale('Settings > "Plan" opens "Plans". "Subscribe" buys in the Sandbox.\n')
        self.assertEqual(self.iap_findings("internal"), {})

    @_fork_case("AppReviewGateTests")
    def test_a_switched_entitlements_setting_judges_every_file_it_can_pick(self) -> None:
        # project.yml's AppStore configuration picks its entitlements by
        # CMUX_MOBILE_ASSOCIATED_DOMAINS; both files must carry Sign in with Apple.
        project = (self.root / "cmux-next-ios/project.yml").read_text()
        project = project.replace(
            "    settings:\n      base:\n        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n",
            "    settings:\n      base:\n        CMUX_MOBILE_APPLE_SIGN_IN: \"NO\"\n"
            "        CMUX_MOBILE_DISTRIBUTION_ENTITLEMENTS_NO: App/CmuxMobileApp-TestFlight.entitlements\n"
            "        CMUX_MOBILE_DISTRIBUTION_ENTITLEMENTS_YES: App/CmuxMobileApp-TestFlight-Links.entitlements\n", 1)
        project = project.replace(
            "        AppStore:\n          CMUX_MOBILE_ENTITLEMENTS_NO: App/CmuxMobileApp-TestFlight.entitlements\n",
            "        AppStore:\n          CMUX_MOBILE_ENTITLEMENTS_NO: "
            "$(CMUX_MOBILE_DISTRIBUTION_ENTITLEMENTS_$(CMUX_MOBILE_ASSOCIATED_DOMAINS))\n", 1)
        write(self.root, "cmux-next-ios/project.yml", project)
        lint = self.run_lint()
        self.assertIn("signin.apple-entitlement", self.rules(lint))
        self.assertTrue(any("TestFlight-Links.entitlements" in f.where for f in lint.findings))
        write(self.root, "cmux-next-ios/App/CmuxMobileApp-TestFlight-Links.entitlements",
              plistlib.dumps({"aps-environment": "production", "com.apple.developer.applesignin": ["Default"],
                              "com.apple.developer.associated-domains": ["applinks:cmux.com"]}).decode())
        self.assertEqual(self.rules(self.run_lint()), set())

    @_fork_case("AppReviewGateTests")
    def test_history_detector_that_vanished_blocks(self) -> None:
        write(self.root, "cmux-next-ios/AppStoreReview/rejection-history.json",
              json.dumps({"rejections": [{"date": "d", "guideline": "2.1", "summary": "s", "detectors": ["uitest:testGone"]}]}))
        self.assertIn("history.detector-missing", self.rules(self.run_lint()))

    @_fork_case("AppReviewGateTests")
    def test_face_id_without_purpose_string_blocks(self) -> None:
        write(self.root, "cmux-next-ios/App/Keys.swift", "import LocalAuthentication\nlet c = LAContext()\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False}, "Info.plist")
        self.assertIn("privacy.purpose-string", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_a_privacy_api_in_a_linked_package_needs_its_purpose_string(self) -> None:
        # The microphone lives in a shared package the kit links, not in the
        # app's own folders; the prompt is still the app's.
        write(self.root, "cmux-next-ios/CmuxMobileKit/Package.swift",
              'let p = Package(dependencies: [.package(path: "../../Packages/Shared/Voice")])\n')
        write(self.root, "Packages/Shared/Voice/Package.swift", "let p = Package()\n")
        write(self.root, "Packages/Shared/Voice/Sources/Voice/Rec.swift", "let e = AVAudioEngine()\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False}, "Info.plist")
        self.assertIn("privacy.purpose-string", self.rules(lint))
        self.assertTrue(any("NSMicrophoneUsageDescription" in f.message for f in lint.findings))

    def voice_package(self) -> None:
        """The real tree's shape (I56): the recorder compiled only into DEBUG builds, a comment
        that names it, and the judged source's store rules (their ``shipped_swift``)."""
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileVoice/AudioSessionRecorder.swift",
              "#if os(iOS) && DEBUG\nimport AVFoundation\nlet r = try AVAudioRecorder(url: u, settings: [:])\n"
              "let ok = await AVAudioApplication.requestRecordPermission()\n#endif\n")
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileVoice/VoiceBuild.swift",
              "/// Release links no AVAudioRecorder or SFSpeechRecognizer.\n#if os(iOS) && !DEBUG\n"
              "struct CompiledOutRecorder {}\n#endif\n")
        rules = self.root / gate.STORE_RULES
        rules.parent.mkdir(parents=True, exist_ok=True)
        rules.write_text((ROOT / gate.STORE_RULES).read_text())

    def voice_findings(self, lint) -> list[str]:
        return [f.message for f in lint.findings if f.rule == "privacy.purpose-string"
                and ("NSMicrophoneUsageDescription" in f.message or "NSSpeechRecognitionUsageDescription" in f.message)]

    @_fork_case("AppReviewGateTests")
    def test_voice_compiled_out_of_release_needs_no_voice_keys(self) -> None:
        # Source: DEBUG-only voice code and a comment ask for no key in project.yml.
        self.voice_package()
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False}, "project.yml")
        self.assertEqual(self.voice_findings(lint), [])
        # Built app: a Release binary with voice compiled out, no keys, passes (WebRTC's
        # playback session category is not the microphone API).
        app = self.bundle()
        (app / "CmuxMobileApp").write_bytes(b"\x00_OBJC_CLASS_$_AVAudioPlayer\x00")
        (app / "Frameworks/WebRTC.framework").mkdir(parents=True)
        (app / "Frameworks/WebRTC.framework/WebRTC").write_bytes(b"\x00_AVAudioSessionCategoryPlayAndRecord\x00")
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(app, "a" * 40)
        self.assertEqual(self.voice_findings(lint), [])

    @_fork_case("AppReviewGateTests")
    def test_shipped_voice_code_still_needs_its_key(self) -> None:
        self.voice_package()
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileVoice/Dictation.swift",
              "#if os(iOS)\nlet s = SFSpeechRecognizer()\n#endif\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False}, "project.yml")
        self.assertEqual(len(self.voice_findings(lint)), 1)
        self.assertIn("NSSpeechRecognitionUsageDescription", self.voice_findings(lint)[0])

    @_fork_case("AppReviewGateTests")
    def test_a_binary_that_links_voice_without_its_keys_blocks(self) -> None:
        self.voice_package()
        for marker, key in ((b"_OBJC_CLASS_$_AVAudioRecorder", "NSMicrophoneUsageDescription"),
                            (b"requestRecordPermissionWithCompletionHandler:", "NSMicrophoneUsageDescription"),
                            (b"_OBJC_CLASS_$_SFSpeechRecognizer", "NSSpeechRecognitionUsageDescription")):
            app = self.bundle()
            (app / "CmuxMobileApp").write_bytes(b"\x00" + marker + b"\x00")
            lint = gate.Lint(self.root, "appstore")
            lint.check_app_bundle(app, "a" * 40)
            self.assertEqual(len(self.voice_findings(lint)), 1, marker)
            self.assertIn(key, self.voice_findings(lint)[0])
        # A DEV binary that links both, with both keys, passes.
        app = self.bundle(NSMicrophoneUsageDescription="Record audio messages for Chief and your agents.",
                          NSSpeechRecognitionUsageDescription="Turn your voice notes for Chief into text on this device.")
        (app / "CmuxMobileApp").write_bytes(b"_OBJC_CLASS_$_AVAudioRecorder _OBJC_CLASS_$_SFSpeechRecognizer")
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(app, "a" * 40)
        self.assertEqual(self.voice_findings(lint), [])

    @_fork_case("AppReviewGateTests")
    def test_a_package_the_app_does_not_link_is_not_judged(self) -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Package.swift", "let p = Package()\n")
        write(self.root, "Packages/iOS/Classic/Package.swift", "let p = Package()\n")
        write(self.root, "Packages/iOS/Classic/Sources/Classic/Rec.swift", "let e = AVAudioEngine()\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False}, "Info.plist")
        self.assertNotIn("privacy.purpose-string", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_the_share_sheet_proves_saving_photos_only_when_an_image_reaches_it(self) -> None:
        # The photo viewer since cmux#81228 hands the sheet a local bound to the image (or a video's
        # file): that is Save Image, so NSPhotoLibraryAddUsageDescription is used. A local bound to
        # something else, or another name in activityItems, proves nothing.
        plist = {"ITSAppUsesNonExemptEncryption": False,
                 "NSPhotoLibraryAddUsageDescription": "Save photos from your chats to your photo library."}
        def unused(source: str) -> bool:
            write(self.root, "cmux-next-ios/App/Viewer.swift", source)
            lint = gate.Lint(self.root, "appstore")
            lint.check_info_plist(plist, "Info.plist")
            return any(f.rule == "privacy.purpose-string-unused" and "NSPhotoLibraryAddUsageDescription" in f.message
                       for f in lint.findings)
        sheet = "        let activity = UIActivityViewController(activityItems: [{}], applicationActivities: nil)\n"
        self.assertFalse(unused("let item: Any = videoURL ?? image\n" + sheet.format("item")))
        self.assertFalse(unused(sheet.format("image")))
        self.assertTrue(unused("let item: Any = videoURL\n" + sheet.format("item")))
        self.assertTrue(unused("let item: Any = image\n" + sheet.format("other")))
        self.assertTrue(unused("let item: Any = imageURL\n" + sheet.format("item")))

    @_fork_case("AppReviewGateTests")
    def test_a_biometry_locked_key_needs_the_face_id_purpose_string(self) -> None:
        # The classic app's SSH key lock (#40636): Secure Enclave keys with
        # biometry access control ask for Face ID with no LAContext call.
        write(self.root, "cmux-next-ios/App/Keys.swift", "var flags: SecAccessControlCreateFlags = [.privateKeyUsage, .biometryCurrentSet]\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False}, "Info.plist")
        self.assertTrue(any("NSFaceIDUsageDescription" in f.message and f.severity == "blocker" for f in lint.findings))

    @_fork_case("AppReviewGateTests")
    def test_a_generic_purpose_string_is_flagged(self) -> None:
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False,
                               "NSCameraUsageDescription": "This app uses the camera for features."}, "Info.plist")
        self.assertIn("privacy.purpose-string-vague", {f.rule for f in lint.findings})

    @_fork_case("AppReviewGateTests")
    def test_bonjour_services_are_asked_for_only_when_bonjour_is_used(self) -> None:
        plist = {"ITSAppUsesNonExemptEncryption": False,
                 "NSLocalNetworkUsageDescription": "Connect directly to your Mac on this network for a faster link."}
        write(self.root, "cmux-next-ios/App/Dial.swift", "let l = try NWListener(using: .tcp, on: 0)\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist(plist, "Info.plist")
        self.assertNotIn("privacy.bonjour", {f.rule for f in lint.findings})
        write(self.root, "cmux-next-ios/App/Browse.swift", 'let b = NWBrowser(for: .bonjour(type: "_cmux._tcp", domain: nil), using: .tcp)\n')
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist(plist, "Info.plist")
        self.assertIn("privacy.bonjour", self.rules(lint))

    # A valid reason code per category (the first one Apple lists that an app may use).
    REASONS = {"NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"], "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
               "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"], "NSPrivacyAccessedAPICategoryDiskSpace": ["E174.1"],
               "NSPrivacyAccessedAPICategoryActiveKeyboards": ["54BD.1"]}

    def manifests(self, app: list[str], reasons: dict[str, list[str]] | None = None, extra: dict | None = None,
                  **extensions: list[str]) -> None:
        def body(categories: list[str]) -> str:
            codes = dict(self.REASONS, **(reasons or {}))
            return plistlib.dumps(dict({"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": c, "NSPrivacyAccessedAPITypeReasons": codes.get(c, ["X.1"])}
                for c in categories]}, **(extra or {}))).decode()
        write(self.root, "cmux-next-ios/App/PrivacyInfo.xcprivacy", body(app))
        for name in ("NotificationContent", "NotificationService"):
            if name in extensions:
                write(self.root, f"cmux-next-ios/{name}/PrivacyInfo.xcprivacy", body(extensions[name]))

    def privacy_rules(self) -> set[str]:
        lint = gate.Lint(self.root, "appstore")
        lint.check_privacy_manifests()
        return self.rules(lint)

    @_fork_case("AppReviewGateTests")
    def test_a_required_reason_api_the_manifest_omits_blocks(self) -> None:
        # ITMS-91053: PreviewStorage read free space with no DiskSpace entry (2026-11-12).
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileArtifacts/PreviewStorage.swift",
              "let v = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])\n")
        self.manifests([], NotificationContent=[], NotificationService=[])
        self.assertIn("privacy.required-reason", self.privacy_rules())
        self.manifests(["NSPrivacyAccessedAPICategoryDiskSpace"], NotificationContent=[], NotificationService=[])
        self.assertEqual(self.privacy_rules(), set())

    # ---- common-rejections.json: the public lists' rejections the gate now proves.

    @_fork_case("AppReviewGateTests")
    def test_a_reason_code_outside_its_category_or_for_sdks_only_blocks(self) -> None:
        # ITMS-91056: a reason Apple does not list for the category invalidates the manifest.
        for codes in (["35F9.1"], ["C56D.1"]):
            self.manifests(["NSPrivacyAccessedAPICategoryUserDefaults"], reasons={"NSPrivacyAccessedAPICategoryUserDefaults": codes},
                           NotificationContent=[], NotificationService=[])
            self.assertIn("privacy.manifest-reason-code", self.privacy_rules(), codes)
        self.manifests(["NSPrivacyAccessedAPICategoryUserDefaults"], NotificationContent=[], NotificationService=[])
        self.assertNotIn("privacy.manifest-reason-code", self.privacy_rules())

    @_fork_case("AppReviewGateTests")
    def test_app_group_defaults_need_1c8f_in_the_manifest_of_the_bundle_that_reads_them(self) -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileNotifications/PushActions.swift",
              'static func sharedDefaults() -> UserDefaults? { UserDefaults(suiteName: "group.x") }\n')
        write(self.root, "cmux-next-ios/NotificationContent/View.swift", "let p = PushSharedPreference.live(group: g)\n")
        ud = "NSPrivacyAccessedAPICategoryUserDefaults"
        self.manifests([ud], NotificationContent=[ud], NotificationService=[])
        lint = gate.Lint(self.root, "appstore")
        lint.check_privacy_manifests()
        where = {f.where.split(" -> ")[1] for f in lint.findings if f.rule == "privacy.reason-app-group"}
        self.assertEqual(where, {"cmux-next-ios/App/PrivacyInfo.xcprivacy", "cmux-next-ios/NotificationContent/PrivacyInfo.xcprivacy"})
        self.manifests([ud], reasons={ud: ["CA92.1", "1C8F.1"]}, NotificationContent=[ud], NotificationService=[])
        self.assertNotIn("privacy.reason-app-group", self.privacy_rules())

    @_fork_case("AppReviewGateTests")
    def test_collected_data_must_use_apples_identifiers_and_tracking_needs_domains_and_att(self) -> None:
        good = {"NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypeEmailAddress", "NSPrivacyCollectedDataTypeLinked": True,
                "NSPrivacyCollectedDataTypeTracking": False,
                "NSPrivacyCollectedDataTypePurposes": ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]}
        self.manifests([], extra={"NSPrivacyCollectedDataTypes": [good]}, NotificationContent=[], NotificationService=[])
        self.assertEqual(self.privacy_rules(), set())
        bad = dict(good, NSPrivacyCollectedDataType="NSPrivacyCollectedDataTypeEmail",
                   NSPrivacyCollectedDataTypePurposes=["AppFunctionality"])
        self.manifests([], extra={"NSPrivacyCollectedDataTypes": [bad]}, NotificationContent=[], NotificationService=[])
        lint = gate.Lint(self.root, "appstore")
        lint.check_privacy_manifests()
        self.assertEqual(sum(f.rule == "privacy.collected-data" and f.where == "cmux-next-ios/App/PrivacyInfo.xcprivacy"
                             for f in lint.findings), 2)
        self.manifests([], extra={"NSPrivacyTracking": True}, NotificationContent=[], NotificationService=[])
        self.assertIn("privacy.tracking", self.privacy_rules())

    def lint_rules(self, plist: dict | None = None, lane: str = "appstore") -> set[str]:
        lint = gate.Lint(self.root, lane)
        lint.check_common_rejection_rules(plist or {})
        return {f.rule for f in lint.findings}

    def privacy_link(self) -> None:
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/Legal.swift",
              'let p = URL(string: "https://cmux.com/privacy-policy")!\n')

    @_fork_case("AppReviewGateTests")
    def test_a_background_mode_the_app_never_uses_blocks(self) -> None:
        self.privacy_link()
        self.assertIn("background.unused-mode", self.lint_rules({"UIBackgroundModes": ["audio"]}))
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileVoice/Call.swift",
              "try session.setCategory(.playAndRecord, mode: .voiceChat)\n")
        self.assertNotIn("background.unused-mode", self.lint_rules({"UIBackgroundModes": ["audio"]}))
        self.assertIn("background.unused-mode", self.lint_rules({"UIBackgroundModes": ["audio", "location"]}))

    @_fork_case("AppReviewGateTests")
    def test_uiwebview_in_source_or_binary_blocks(self) -> None:
        self.privacy_link()
        write(self.root, "cmux-next-ios/App/Old.swift", "// UIWebView was here\nlet w = WKWebView()\n")
        self.assertNotIn("api.uiwebview", self.lint_rules())
        write(self.root, "cmux-next-ios/App/Old.swift", "let w = UIWebView()\n")
        self.assertIn("api.uiwebview", self.lint_rules())
        app = self.root / "Payload/CmuxMobileApp.app"
        app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "CmuxMobileApp", "ITSAppUsesNonExemptEncryption": False,
                                                         "CmuxMobileAppleSignIn": "YES"}))
        (app / "CmuxMobileApp").write_bytes(b"\x00_OBJC_CLASS_$_UIWebView\x00")
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(app)
        self.assertIn("api.uiwebview", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_the_privacy_policy_must_be_linked_inside_the_app(self) -> None:
        self.assertIn("privacy.policy-in-app", self.lint_rules())
        self.privacy_link()
        self.assertNotIn("privacy.policy-in-app", self.lint_rules())

    @_fork_case("AppReviewGateTests")
    def test_keywords_that_name_another_company_block_but_generic_words_do_not(self) -> None:
        self.privacy_link()
        rel = "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json"
        write(self.root, rel, json.dumps({"description": "d", "keywords": "coding agent,cursor,warp,terminal"}))
        self.assertNotIn("metadata.keyword-trademark", self.lint_rules())
        write(self.root, rel, json.dumps({"description": "d", "keywords": "coding agent,Claude Code,chatgpt"}))
        lint = gate.Lint(self.root, "appstore")
        lint.check_common_rejection_rules({})
        self.assertEqual(sorted(f.message.split("'")[1] for f in lint.findings if f.rule == "metadata.keyword-trademark"),
                         ["Claude", "chatgpt"])

    @_fork_case("AppReviewGateTests")
    def test_a_build_that_sells_nothing_warns_on_a_listing_that_says_it_sells_in_the_app(self) -> None:
        self.privacy_link()
        self.write_no_sale("Sign in with the demo account {{DEMO_ACCOUNT_EMAIL}}. Settings > \"Plan\" is read-only.")
        rel = "cmux-next-ios/AppStoreReview/metadata/version/1.0.0/en-US.json"
        write(self.root, rel, json.dumps({"description": "cmux Pro is a monthly subscription bought in the app."}))
        self.assertIn("metadata.iap-claim", self.lint_rules(lane="internal-submission"))
        self.assertNotIn("metadata.iap-claim", self.lint_rules(lane="appstore"))
        write(self.root, rel, json.dumps({"description": "Plans are managed on cmux.com."}))
        self.assertNotIn("metadata.iap-claim", self.lint_rules(lane="internal-submission"))

    # ---- The T3 Code audit's precautions (2026-12-05): 4.2.7, Screen Sharing, the age rating.

    def precaution_rules(self, lane: str = "appstore") -> dict[str, list[str]]:
        lint = gate.Lint(self.root, lane)
        lint.check_review_precautions()
        found: dict[str, list[str]] = {}
        for f in lint.findings:
            found.setdefault(f.rule, []).append(f.message)
        return found

    def precaution_tree(self, notes: str, release_enabled: str = "false", web_access: bool = True) -> None:
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc.txt", notes)
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc-internal.txt", notes)
        write(self.root, gate.UNFINISHED_FEATURES,
              "public enum UnfinishedFeature: String {\n    case screenSharing\n    case voice\n"
              f"    public var releaseEnabled: Bool {{ {release_enabled} }}\n}}\n")
        answers = {key: False for key in gate.AGE_RATING_KEYS}
        answers["unrestrictedWebAccess"] = web_access
        write(self.root, gate.AGE_RATING_FILE, json.dumps({"answers": answers}))
        write(self.root, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileWorkspaces/BrowserPage.swift",
              "let view = WKWebView(frame: .zero)\n")

    ANSWERED_4_2_7 = ("cmux for iPhone is a client for cmux on the user's own Macs, signed in to the same cmux account "
                      "(4.2.7), not a remote desktop, screen mirror or cloud thin client. It connects directly when it can, "
                      "else through a relay.\nSign in: {{DEMO_ACCOUNT_EMAIL}}\n")

    @_fork_case("AppReviewGateTests")
    def test_a_submission_whose_notes_do_not_answer_4_2_7_blocks(self) -> None:
        self.precaution_tree(self.ANSWERED_4_2_7)
        self.assertEqual(self.precaution_rules(), {})
        # Each part missing is named: the guideline, the same account, not a thin client, the relay.
        for cut, missing in (("(4.2.7), ", "the guideline (4.2.7)"),
                             ("signed in to the same cmux account ", "the user's own Macs, signed in to the same cmux account"),
                             ("not a remote desktop, screen mirror or cloud thin client", "not a remote desktop or cloud thin client"),
                             (", else through a relay", "how it connects: directly, or through a relay")):
            with self.subTest(missing=missing):
                self.precaution_tree(self.ANSWERED_4_2_7.replace(cut, ""))
                found = self.precaution_rules()
                self.assertEqual(list(found), ["review-notes.remote-desktop"])
                self.assertIn(missing, found["review-notes.remote-desktop"][0])
        # A maintainer comment ("##") is not what App Store Connect gets.
        self.precaution_tree("## 4.2.7: same cmux account, not a remote desktop or thin client, relay\nSign in.\n")
        self.assertIn("review-notes.remote-desktop", self.precaution_rules())
        # Only a submission lane's notes are judged.
        self.assertNotIn("review-notes.remote-desktop", self.precaution_rules(lane="internal"))

    @_fork_case("AppReviewGateTests")
    def test_screen_sharing_shown_in_a_release_build_blocks_in_every_lane(self) -> None:
        self.precaution_tree(self.ANSWERED_4_2_7, release_enabled="true")
        for lane in gate.LANES:
            with self.subTest(lane=lane):
                self.assertEqual(list(self.precaution_rules(lane)), ["appstore.screen-sharing-hidden"])
        # The gate fails closed when the one switch is gone.
        (self.root / gate.UNFINISHED_FEATURES).unlink()
        self.assertIn("appstore.screen-sharing-hidden", self.precaution_rules())

    @_fork_case("AppReviewGateTests")
    def test_the_age_rating_record_must_answer_everything_and_say_the_browser_is_unrestricted(self) -> None:
        self.precaution_tree(self.ANSWERED_4_2_7, web_access=False)
        found = self.precaution_rules()
        self.assertEqual(list(found), ["metadata.age-rating"])
        self.assertIn("unrestrictedWebAccess false", found["metadata.age-rating"][0])
        # Without a web browser, no is a true answer.
        (self.root / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileWorkspaces/BrowserPage.swift").unlink()
        self.assertEqual(self.precaution_rules(), {})
        # Every answer App Store Connect asks for is recorded.
        write(self.root, gate.AGE_RATING_FILE, json.dumps({"answers": {"unrestrictedWebAccess": True}}))
        self.assertIn("gambling", self.precaution_rules()["metadata.age-rating"][0])
        (self.root / gate.AGE_RATING_FILE).unlink()
        self.assertIn("no readable age rating record", self.precaution_rules()["metadata.age-rating"][0])
        self.assertNotIn("metadata.age-rating", self.precaution_rules(lane="internal"))

    @_fork_case("AppReviewGateTests")
    def test_a_submission_without_sign_in_steps_in_the_notes_blocks(self) -> None:
        self.privacy_link()
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc.txt", "cmux runs agents on your Mac.\n")
        self.assertIn("review-notes.sign-in", self.lint_rules())
        self.assertNotIn("review-notes.sign-in", self.lint_rules(lane="internal"))
        write(self.root, "cmux-next-ios/AppStoreReview/review-notes-asc.txt", "Sign in: {{DEMO_ACCOUNT_EMAIL}}\n")
        self.assertNotIn("review-notes.sign-in", self.lint_rules())

    @_fork_case("AppReviewGateTests")
    def test_an_entitlement_the_app_never_uses_blocks(self) -> None:
        ents = {"aps-environment": "production", "com.apple.developer.healthkit": True}
        write(self.root, "cmux-next-ios/App/Push.swift", "UIApplication.shared.registerForRemoteNotifications()\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_entitlements_used(ents, "x.entitlements")
        self.assertEqual([f.message.split()[0] for f in lint.findings if f.rule == "entitlement.unused"],
                         ["com.apple.developer.healthkit"])

    @_fork_case("AppReviewGateTests")
    def test_a_weakened_ats_warns(self) -> None:
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False, "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True}}, "p")
        self.assertNotIn("ats.exception", {f.rule for f in lint.findings})
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False,
                               "NSAppTransportSecurity": {"NSExceptionDomains": {"x.com": {"NSExceptionAllowsInsecureHTTPLoads": True}}}}, "p")
        self.assertIn("ats.exception", {f.rule for f in lint.findings})

    def common(self, entries: list[dict]) -> list[str]:
        write(self.root, gate.COMMON_REJECTIONS_FILE, json.dumps({"rejections": entries}))
        lint = gate.Lint(self.root, "appstore")
        lint.check_common_rejections()
        return sorted(f.rule for f in lint.findings)

    @_fork_case("AppReviewGateTests")
    def test_a_common_rejection_must_name_a_real_detector_a_source_and_a_known_status(self) -> None:
        src = ["https://github.com/x/y"]
        self.assertEqual(self.common([{"id": "a", "guideline": "2.1", "status": "gated", "sources": src,
                                       "detectors": ["lint:account.deletion", "uitest:testX"]}]), [])
        self.assertEqual(self.common([{"id": "a", "guideline": "2.1", "status": "gated", "sources": src,
                                       "detectors": ["lint:no.such-rule", "uitest:testGone"]}]),
                         ["common-rejections.detector-missing"] * 2)
        self.assertEqual(self.common([{"id": "a", "guideline": "2.1", "status": "gated", "sources": src}]),
                         ["common-rejections.no-detector"])
        self.assertEqual(self.common([{"id": "a", "guideline": "2.1", "status": "maybe", "sources": src}]),
                         ["common-rejections.status"])
        self.assertEqual(self.common([{"id": "a", "guideline": "2.1", "status": "follow-up"}]),
                         ["common-rejections.no-follow-up", "common-rejections.source"])


    @_fork_case("AppReviewGateTests")
    def test_an_extension_without_its_own_manifest_blocks(self) -> None:
        self.manifests([], NotificationContent=[])
        self.assertIn("privacy.manifest", self.privacy_rules())

    @_fork_case("AppReviewGateTests")
    def test_an_extensions_manifest_covers_its_own_sources(self) -> None:
        write(self.root, "cmux-next-ios/NotificationService/NotificationService.swift", "let d = UserDefaults.standard\n")
        self.manifests(["NSPrivacyAccessedAPICategoryUserDefaults"], NotificationContent=[], NotificationService=[])
        self.assertIn("privacy.required-reason", self.privacy_rules())

    @_fork_case("AppReviewGateTests")
    def test_local_network_without_bonjour_browsing_needs_no_bonjour_services(self) -> None:
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False,
                               "NSLocalNetworkUsageDescription": "Connect directly to your Mac on this network."}, "Info.plist")
        self.assertNotIn("privacy.bonjour", {f.rule for f in lint.findings})
        write(self.root, "cmux-next-ios/App/Find.swift", "let b = NWBrowser(for: .bonjour(type: \"_x._tcp\", domain: nil), using: .tcp)\n")
        lint = gate.Lint(self.root, "appstore")
        lint.check_info_plist({"ITSAppUsesNonExemptEncryption": False,
                               "NSLocalNetworkUsageDescription": "Connect directly to your Mac on this network."}, "Info.plist")
        self.assertIn("privacy.bonjour", {f.rule for f in lint.findings})

    @_fork_case("AppReviewGateTests")
    def test_vpn_entitlement_blocks_only_the_app_store_lane(self) -> None:
        ents = {"com.apple.developer.networking.networkextension": ["packet-tunnel-provider"]}
        store = gate.Lint(self.root, "appstore")
        store.check_entitlements(ents, "x")
        beta = gate.Lint(self.root, "beta")
        beta.check_entitlements(ents, "x")
        self.assertIn("entitlement.vpn", self.rules(store))
        self.assertNotIn("entitlement.vpn", self.rules(beta))

    @_fork_case("AppReviewGateTests")
    def test_vpn_extension_in_bundle_blocks(self) -> None:
        app = self.root / "Payload/CmuxMobileApp.app"
        (app / "PlugIns/CloudVPN.appex").mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "CmuxMobileApp", "ITSAppUsesNonExemptEncryption": False,
                                                         "CmuxMobileAppleSignIn": "YES"}))
        (app / "PrivacyInfo.xcprivacy").write_text("x")
        (app / "CmuxMobileApp").write_bytes(b"\x00NEPacketTunnelProvider\x00")
        (app / "PlugIns/CloudVPN.appex/Info.plist").write_bytes(plistlib.dumps(
            {"NSExtension": {"NSExtensionPointIdentifier": "com.apple.networkextension.packet-tunnel"}}))
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(app)
        self.assertTrue({"binary.vpn-extension", "api.vpn"} <= self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_report_ranks_blockers_first_and_fails(self) -> None:
        lint_json = self.root / "lint.json"
        lint_json.write_text(json.dumps({"lane": "appstore", "checked": [], "findings": [
            {"rule": "a", "guideline": "2.1", "severity": "warning", "message": "w", "where": ""},
            {"rule": "b", "guideline": "1.5", "severity": "blocker", "message": "b", "where": ""},
        ], "urls": []}))
        out = self.root / "report.md"
        code = gate.main(["report", "--lint", str(lint_json), "--asc-skipped", "--out", str(out)])
        text = out.read_text()
        self.assertEqual(code, 1)
        self.assertLess(text.index("| 1 | blocker"), text.index("| 2 | warning"))

    @_fork_case("AppReviewGateTests")
    def test_a_binary_that_hides_sign_in_with_apple_blocks(self) -> None:
        app = self.root / "Payload/CmuxMobileApp.app"
        app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "CmuxMobileApp", "ITSAppUsesNonExemptEncryption": False,
                                                         "CmuxMobileAppleSignIn": "NO"}))
        (app / "PrivacyInfo.xcprivacy").write_text("x")
        (app / "CmuxMobileApp").write_bytes(b"\x00")
        lint = gate.Lint(self.root, "appstore")
        lint.check_app_bundle(app)
        self.assertIn("binary.apple-sign-in", self.rules(lint))

    @_fork_case("AppReviewGateTests")
    def test_url_checks_never_reach_a_private_address(self) -> None:
        # A URL in the judged source is fetched only over https from a public host.
        for url in ("http://cmux.com/support", "https://127.0.0.1/x", "https://169.254.169.254/latest/meta-data/",
                    "https://10.0.0.1/", "https://[::1]/", "https://localhost/", "file:///etc/passwd"):
            result = gate.fetch(url)
            self.assertEqual(result["status"], 0, url)
            self.assertIn("not fetched", result["error"], url)

    @_fork_case("AppReviewGateTests")
    def test_a_redirect_to_a_private_address_is_refused(self) -> None:
        import unittest.mock as mock
        hops = []

        class Resp:
            def __init__(self, status, location=None):
                self.status, self.location = status, location

            def getheader(self, name):
                return self.location if name == "Location" else None

            def read(self, n):
                return b"<title>ok</title>"

        class Conn:
            def __init__(self, host, address, port, timeout):
                hops.append(host)
                self.host = host

            def request(self, *a, **k):
                pass

            def getresponse(self):
                return Resp(302, "https://127.0.0.1/admin") if self.host == "cmux.com" else Resp(200)

            def close(self):
                pass

        with mock.patch.object(gate, "PinnedHTTPSConnection", Conn), \
                mock.patch.object(gate.socket, "getaddrinfo",
                                  lambda host, *a, **k: [(0, 0, 0, "", ("104.18.0.1" if host == "cmux.com" else "127.0.0.1", 443))]):
            result = gate.fetch("https://cmux.com/support")
        self.assertEqual(hops, ["cmux.com"])
        self.assertIn("not a public address", result["error"])

    @_fork_case("AppReviewGateTests")
    def test_report_reads_asc_strict_warnings_as_blockers(self) -> None:
        asc = self.root / "asc-validate.json"
        asc.write_text(json.dumps({"issues": [
            {"severity": "warning", "blocking": True, "code": "screenshots.missing_required",
             "message": "No 6.9-inch iPhone screenshots"}]}))
        findings = gate.asc_findings(asc)
        self.assertEqual(findings[0]["severity"], "blocker")
        self.assertEqual(findings[0]["guideline"], "2.3")

    # INTERNAL build run 45090966438's asc validate --strict on cmux INTERNAL's 1.2.0,
    # the app's first App Store version: What's New empty, listed twice by asc.
    ASC_FIRST_VERSION_VALIDATE = {
        "appId": "6791408425", "versionString": "1.2.0", "strict": True,
        "remediation": {"steps": [{"order": 1, "blocking": True, "severity": "warning",
                                   "checkId": "metadata.required.whats_new", "message": "what's new is empty",
                                   "field": "whatsNew", "resourceId": "1fb582be"}]},
        "checks": [{"id": "metadata.required.whats_new", "severity": "warning", "message": "what's new is empty",
                    "field": "whatsNew", "resourceId": "1fb582be"}],
    }

    def asc_report(self, versions: object | None) -> tuple[int, str]:
        asc = self.root / "asc-validate.json"
        asc.write_text(json.dumps(self.ASC_FIRST_VERSION_VALIDATE))
        args = ["report", "--asc-validate", str(asc), "--out", str(self.root / "report.md")]
        if versions is not None:
            path = self.root / "app-store-versions.json"
            path.write_text(versions if isinstance(versions, str) else json.dumps(versions))
            args += ["--asc-versions", str(path)]
        code = gate.main(args)
        return code, (self.root / "report.md").read_text()

    @_fork_case("AppReviewGateTests")
    def test_a_first_app_store_version_is_not_asked_for_whats_new(self) -> None:
        # Apple refuses What's New on an app's first App Store version: run
        # 45102744374 failed "STATE_ERROR: Attribute 'whatsNew' cannot be
        # edited at this time" on cmux INTERNAL 1.2.0, so the gate must not
        # block on a field nobody can fill.
        code, text = self.asc_report({"data": [
            {"id": "v1", "attributes": {"versionString": "1.2.0", "appStoreState": "PREPARE_FOR_SUBMISSION"}}]})
        self.assertEqual(code, 0, text)
        self.assertIn("**YES**", text)
        self.assertIn("first App Store version", text)
        self.assertIn("45102744374", text)

    @_fork_case("AppReviewGateTests")
    def test_whats_new_still_blocks_once_a_version_has_been_on_sale(self) -> None:
        code, text = self.asc_report({"data": [
            {"id": "v1", "attributes": {"versionString": "1.2.0", "appStoreState": "PREPARE_FOR_SUBMISSION"}},
            {"id": "v0", "attributes": {"versionString": "1.1.0", "appStoreState": "READY_FOR_SALE"}}]})
        self.assertEqual(code, 1)
        self.assertIn("**NO**: 1 blocking", text)
        self.assertIn("what's new is empty", text)

    @_fork_case("AppReviewGateTests")
    def test_whats_new_blocks_when_the_version_history_is_unknown(self) -> None:
        # No version list, or one that did not parse: fail closed.
        for versions in (None, "not json", {"errors": [{"status": "401"}]}):
            code, text = self.asc_report(versions)
            self.assertEqual(code, 1, versions)
            self.assertIn("**NO**: 1 blocking", text)

    @_fork_case("AppReviewGateTests")
    def test_asc_lists_each_check_once(self) -> None:
        # asc prints a check under both remediation.steps and checks; run
        # 45090966438's report showed "what's new is empty" twice (2.1 and 2.3).
        asc = self.root / "asc-validate.json"
        asc.write_text(json.dumps(self.ASC_FIRST_VERSION_VALIDATE))
        findings = gate.asc_findings(asc)
        self.assertEqual(len(findings), 1, findings)
        self.assertEqual(findings[0]["rule"], "asc.metadata.required.whats_new")
        self.assertEqual(findings[0]["guideline"], "2.3")

    @_fork_case("AppReviewGateTests")
    def test_a_retired_subscription_is_never_a_blocker(self) -> None:
        # Readiness run 45748224089 (2026-11-26) counted the unused trial App
        # Store Connect cannot delete as two blockers (no promotional image,
        # READY_TO_SUBMIT); Go Monthly's READY_TO_SUBMIT stays one.
        asc = self.root / "asc-validate.json"
        asc.write_text(json.dumps({"remediation": {"steps": [
            {"blocking": True, "severity": "warning", "checkId": "subscriptions.images.recommended",
             "message": "trial has no subscription promotional image", "resourceId": "6822947304"},
            {"blocking": True, "severity": "warning", "checkId": "subscriptions.review_readiness.needs_attention",
             "message": "trial is READY_TO_SUBMIT", "resourceId": "6822947304"},
            {"blocking": True, "severity": "warning", "checkId": "subscriptions.review_readiness.needs_attention",
             "message": "Go Monthly is READY_TO_SUBMIT", "resourceId": "6818445194"}]}}))
        findings = gate.asc_findings(asc)
        self.assertEqual([(f["where"], f["severity"]) for f in findings],
                         [("6822947304", "info"), ("6822947304", "info"), ("6818445194", "blocker")])

    @_fork_case("AppReviewGateTests")
    def test_a_version_apple_already_has_is_not_blocked_on_its_state(self) -> None:
        # Readiness run 45615832158 (2026-11-25): asc validate on 1.0.0 in
        # WAITING_FOR_REVIEW gave "version is in non-editable state", and the
        # gate made it a blocker for the whole review.
        asc = self.root / "asc-validate.json"
        for state, severity in (("WAITING_FOR_REVIEW", "info"), ("IN_REVIEW", "info"),
                                ("PENDING_DEVELOPER_RELEASE", "info"), ("DEVELOPER_REJECTED", "blocker")):
            asc.write_text(json.dumps({"remediation": {"steps": [
                {"order": 1, "blocking": True, "severity": "error", "checkId": "version.state.editable",
                 "message": f'version is in non-editable state "{state}"', "field": "appVersionState"}]}}))
            findings = gate.asc_findings(asc)
            self.assertEqual([f["severity"] for f in findings], [severity], state)

    @_fork_case("AppReviewGateTests")
    def test_asc_advice_and_a_locked_listing_do_not_block(self) -> None:
        # Readiness run 45874464871 (2026-11-26) on 1.0.0 WAITING_FOR_REVIEW
        # ranked 28 blockers: 3 missing promotional images and 7 keyword and
        # subtitle overlaps (asc's advice, no App Review requirement) and 11
        # locales' Terms of Use links on a listing App Store Connect locks
        # during review. The subscriptions' missing review screenshots and
        # metadata stay blockers: they are editable and App Review needs them.
        def check(code: str, resource: str, message: str, severity: str = "warning") -> dict:
            return {"id": code, "severity": severity, "resourceId": resource, "message": message}

        def body(state: str) -> dict:
            return {"versionString": "1.0.0", "checks": [
                check("version.state.editable", "", f'version is in non-editable state "{state}"', "error"),
                check("subscriptions.images.recommended", "6838160761", "no subscription promotional image"),
                check("metadata.keywords.overlap_subtitle", "219cf75d", "keyword field repeats a subtitle term"),
                check("legal.subscription.terms_of_use_link", "87553b21", "description is missing a Terms of Use link"),
                check("subscriptions.diagnostics.review_screenshot_missing", "6838160761", "no App Review screenshot"),
                check("subscriptions.review_readiness.needs_attention", "6838160761", "is MISSING_METADATA"),
            ]}

        asc = self.root / "asc-validate.json"
        asc.write_text(json.dumps(body("WAITING_FOR_REVIEW")))
        severities = {f["rule"]: f["severity"] for f in gate.asc_findings(asc)}
        self.assertEqual(severities, {
            "asc.version.state.editable": "info",
            "asc.subscriptions.images.recommended": "warning",
            "asc.metadata.keywords.overlap_subtitle": "warning",
            "asc.legal.subscription.terms_of_use_link": "warning",
            "asc.subscriptions.diagnostics.review_screenshot_missing": "blocker",
            "asc.subscriptions.review_readiness.needs_attention": "blocker",
        })
        # An editable version's listing can be fixed before the submit: it blocks.
        asc.write_text(json.dumps(body("DEVELOPER_REJECTED")))
        severities = {f["rule"]: f["severity"] for f in gate.asc_findings(asc)}
        self.assertEqual(severities["asc.legal.subscription.terms_of_use_link"], "blocker")
        self.assertEqual(severities["asc.version.state.editable"], "blocker")
        self.assertEqual(severities["asc.subscriptions.images.recommended"], "warning")

    @_fork_case("AppReviewGateTests")
    def test_a_ready_to_submit_subscription_waits_for_the_next_version(self) -> None:
        # Readiness runs 46112655921 .. 46118358980 (2026-11-27/28) on 1.0.0
        # WAITING_FOR_REVIEW: the only blockers were 4 subscriptions
        # READY_TO_SUBMIT, which submit only with an app version and so cannot
        # move while one is in review. MISSING_METADATA can be fixed today.
        def body(state: str) -> dict:
            return {"checks": [
                {"id": "version.state.editable", "severity": "error",
                 "message": f'version is in non-editable state "{state}"'},
                {"id": "subscriptions.review_readiness.needs_attention", "severity": "warning",
                 "resourceId": "6838160761", "message": 'Subscription "cmux Max monthly" is READY_TO_SUBMIT'},
                {"id": "subscriptions.review_readiness.needs_attention", "severity": "warning",
                 "resourceId": "6838160813", "message": 'Subscription "cmux Plus monthly" is MISSING_METADATA'},
            ]}

        asc = self.root / "asc-validate.json"
        asc.write_text(json.dumps(body("WAITING_FOR_REVIEW")))
        findings = gate.asc_findings(asc)
        self.assertEqual([(f["where"], f["severity"]) for f in findings[1:]],
                         [("6838160761", "warning"), ("6838160813", "blocker")])
        self.assertIn("submits with the next version", findings[1]["message"])
        # An editable version can take the subscription with it: it blocks.
        asc.write_text(json.dumps(body("PREPARE_FOR_SUBMISSION")))
        self.assertEqual([f["severity"] for f in gate.asc_findings(asc)[1:]], ["blocker", "blocker"])

    @_fork_case("AppReviewGateTests")
    def test_the_asc_job_saves_the_app_store_version_history(self) -> None:
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        self.assertIn('asc versions list --app "$ASC_APP_ID" --platform IOS --paginate --output json > app-store-versions.json',
                      workflow)
        self.assertIn("--asc-versions", workflow)

    @_fork_case("AppReviewGateTests")
    def test_report_fails_closed_when_inputs_never_arrive(self) -> None:
        # Run 42799920852 said YES with no lint and no suite result in hand.
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--expect-lint", "--expect-device", "iphone",
                          "--expect-device", "ipad", "--out", str(out)])
        text = out.read_text()
        self.assertEqual(code, 1)
        self.assertIn("**NO**: 3 blocking", text)
        self.assertIn("guideline lint left no result", text)
        self.assertIn("no ipad suite result", text)

    @_fork_case("AppReviewGateTests")
    def test_a_device_job_that_left_no_result_fails_the_report(self) -> None:
        # Each device walks in its own job: a Duo job that failed, was
        # cancelled or uploaded nothing must fail the report, and only Duo's
        # own skip marker (no Duo simulator on the image) stands in for it.
        passed = {"testNodes": [{"nodeType": "Test Case", "name": "testA()", "result": "Passed"}]}
        results = []
        for family in ("iphone", "ipad"):
            path = self.root / f"{family}.json"
            path.write_text(json.dumps(passed))
            results += ["--xcresult-json", str(path)]
        expect = ["--expect-device", "iphone", "--expect-device", "ipad", "--expect-device-or-skipped", "duo"]
        out = self.root / "report.md"
        self.assertEqual(gate.main(["report", "--asc-skipped", *results, *expect, "--out", str(out)]), 1)
        self.assertIn("no duo suite result", out.read_text())
        duo_skipped = self.root / "duo.skipped.json"
        duo_skipped.write_text(json.dumps({"family": "duo", "skipped": True}))
        self.assertEqual(gate.main(["report", "--asc-skipped", *results, *expect,
                                    "--skipped", str(duo_skipped), "--out", str(out)]), 0)
        # A skip marker never excuses a device that must be walked.
        ipad_skipped = self.root / "ipad.skipped.json"
        ipad_skipped.write_text(json.dumps({"family": "ipad", "skipped": True}))
        self.assertEqual(gate.main(["report", "--asc-skipped", results[0], results[1], *expect,
                                    "--skipped", str(duo_skipped), "--skipped", str(ipad_skipped),
                                    "--out", str(out)]), 1)
        self.assertIn("no ipad suite result", out.read_text())

    @_fork_case("AppReviewGateTests")
    def test_the_report_waits_for_and_expects_every_device_job(self) -> None:
        # The devices walk side by side, one reviewer-path job each; the
        # report needs them all and fails closed on any family's missing
        # result, and each job's artifact has its own name.
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        reviewer = workflow.split("\n  reviewer-path:\n", 1)[1].split("\n  asc-validate:\n", 1)[0]
        report = workflow.split("\n  report:\n", 1)[1]
        self.assertIn("fail-fast: false", reviewer)
        self.assertIn("        family: ${{ fromJSON(needs.plan.outputs.families) }}\n", reviewer)
        self.assertIn("name: review-gate-path-${{ env.LANE }}-${{ matrix.family }}", reviewer)
        self.assertNotIn("for family in", reviewer)
        self.assertIn("needs: [plan, lint, reviewer-path, asc-validate]", report)
        self.assertIn("pattern: review-gate-*", report)
        self.assertIn("--expect-device iphone --expect-device-or-skipped duo", report)
        # iPad is a required native reviewer-path result on every run.
        self.assertIn('args+=(--expect-device ipad)', report)
        self.assertNotIn('expect-device-or-skipped ipad', report)
        self.assertIn("find in -name '*.skipped.json'", report)

    @_fork_case("AppReviewGateTests")
    def test_a_device_with_no_tests_is_never_a_pass(self) -> None:
        empty = self.root / "iphone.json"
        empty.write_text(json.dumps({"testNodes": []}))
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(empty), "--out", str(out)])
        self.assertEqual(code, 1)
        self.assertIn("ran no tests", out.read_text())

    @_fork_case("AppReviewGateTests")
    def test_a_device_whose_every_test_skipped_is_never_a_pass(self) -> None:
        skipped = self.root / "iphone.json"
        skipped.write_text(json.dumps({"testNodes": [{"nodeType": "Test Plan", "name": "p", "children": [
            {"nodeType": "Test Case", "name": "testA()", "result": "Skipped"},
            {"nodeType": "Test Case", "name": "testB()", "result": "Skipped"}]}]}))
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(skipped), "--out", str(out)])
        self.assertEqual(code, 1)
        self.assertIn("uitest.none-ran", {f["rule"] for f in gate.xcresult_findings(skipped)})

    @_fork_case("AppReviewGateTests")
    def test_a_suite_that_exited_nonzero_with_no_failed_test_blocks(self) -> None:
        # xcodebuild can crash or refuse the xctestrun after a passing test
        # lands in the result; the exit status is then the only signal.
        passed = self.root / "iphone.json"
        passed.write_text(json.dumps({"testNodes": [{"nodeType": "Test Case", "name": "testA()", "result": "Passed"}]}))
        status = self.root / "iphone.status.json"
        status.write_text(json.dumps({"family": "iphone", "exit": 65}))
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(passed),
                          "--suite-status", str(status), "--out", str(out)])
        self.assertEqual(code, 1)
        self.assertIn("xcodebuild exited 65 on iphone", out.read_text())
        status.write_text(json.dumps({"family": "iphone", "exit": 0}))
        self.assertEqual(gate.main(["report", "--asc-skipped", "--xcresult-json", str(passed),
                                    "--suite-status", str(status), "--out", str(out)]), 0)

    @_fork_case("AppReviewGateTests")
    def test_an_unreadable_result_still_writes_the_report_and_blocks(self) -> None:
        # A failed xcresult export leaves an empty file; the report must be
        # written and say so instead of dying on JSONDecodeError.
        empty = self.root / "iphone.json"
        empty.write_text("")
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(empty), "--out", str(out)])
        self.assertEqual(code, 1)
        self.assertIn("iphone.json did not parse", out.read_text())

    @_fork_case("AppReviewGateTests")
    def test_gate_notes_in_a_suite_log_become_warnings(self) -> None:
        passed = self.root / "duo.json"
        passed.write_text(json.dumps({"testNodes": [{"nodeType": "Test Case", "name": "testA()", "result": "Passed"}]}))
        log = self.root / "duo.log"
        log.write_text("Test Case started\nGATE-NOTE fold-unjudged: XCUITest cannot fold the simulator\n"
                       "GATE-NOTE fold-unjudged: XCUITest cannot fold the simulator\n")
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(passed),
                          "--suite-log", str(log), "--out", str(out)])
        text = out.read_text()
        self.assertEqual(code, 0)
        self.assertEqual(text.count("XCUITest cannot fold the simulator"), 1)

    def ratchet_inputs(self, failed: list[str]) -> tuple[Path, Path]:
        suite = self.root / "iphone.json"
        cases = [{"nodeType": "Test Case", "name": name, "result": "Failed",
                  "children": [{"nodeType": "Failure Message", "name": f"AppReviewGateUITests.swift:{i}: on screen: {i}"}]}
                 for i, name in enumerate(failed, 1)] or [{"nodeType": "Test Case", "name": "testA()", "result": "Passed"}]
        suite.write_text(json.dumps({"testNodes": [{"nodeType": "Unit test bundle", "name": "AppReviewGateUITests", "children": cases}]}))
        known = self.root / "known-blockers.json"
        known.write_text(json.dumps({"blockers": [{"key": "uitest.failed|iphone|AppReviewGateUITests/testOld()"}]}))
        return suite, known

    @_fork_case("AppReviewGateTests")
    def test_a_known_blocker_alone_passes_a_change_and_still_shows(self) -> None:
        suite, known = self.ratchet_inputs(["testOld()"])
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite),
                          "--known-blockers", str(known), "--out", str(out)])
        text = out.read_text()
        self.assertEqual(code, 0)
        self.assertIn("**NO**: 1 blocking", text)
        self.assertIn("No new blocker", text)
        # A submission reads no baseline: the same result refuses it.
        self.assertEqual(gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite), "--out", str(out)]), 1)

    @_fork_case("AppReviewGateTests")
    def test_a_new_blocker_fails_the_change_that_brought_it(self) -> None:
        suite, known = self.ratchet_inputs(["testOld()", "testNew()"])
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite),
                          "--known-blockers", str(known), "--out", str(out)])
        text = out.read_text()
        self.assertEqual(code, 1)
        self.assertIn("**1 new blocking**", text)
        self.assertIn("uitest.failed|iphone|AppReviewGateUITests/testNew()", text)
        self.assertNotIn("`uitest.failed|iphone|AppReviewGateUITests/testOld()`: ", text)

    @_fork_case("AppReviewGateTests")
    def test_a_fixed_blocker_is_named_for_removal(self) -> None:
        suite, known = self.ratchet_inputs([])
        out = self.root / "report.md"
        code = gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite),
                          "--known-blockers", str(known), "--out", str(out)])
        self.assertEqual(code, 0)
        self.assertIn("remove from", out.read_text())

    @_fork_case("AppReviewGateTests")
    def test_a_change_cannot_pin_its_own_regression(self) -> None:
        suite, known = self.ratchet_inputs(["testOld()", "testNew()"])
        proposed = self.root / "proposed.json"
        proposed.write_text(json.dumps({"blockers": [{"key": "uitest.failed|iphone|AppReviewGateUITests/testOld()"},
                                                     {"key": "uitest.failed|iphone|AppReviewGateUITests/testNew()"}]}))
        out = self.root / "report.md"
        # Its own list alone would pass it; judged on the base's, it fails twice over.
        self.assertEqual(gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite),
                                    "--known-blockers", str(proposed), "--out", str(out)]), 0)
        self.assertEqual(gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite), "--known-blockers",
                                    str(known), "--proposed-known-blockers", str(proposed), "--out", str(out)]), 1)
        self.assertIn("known-blockers.added", out.read_text())
        # Removing a fixed entry is fine.
        suite, known = self.ratchet_inputs([])
        proposed.write_text(json.dumps({"blockers": []}))
        self.assertEqual(gate.main(["report", "--asc-skipped", "--xcresult-json", str(suite), "--known-blockers",
                                    str(known), "--proposed-known-blockers", str(proposed), "--out", str(out)]), 0)

    @_fork_case("AppReviewGateTests")
    def test_the_key_ignores_line_numbers_and_screen_dumps(self) -> None:
        a = {"rule": "uitest.failed", "where": "ipad", "message": "AppReviewGateUITests/testX(): T.swift:120: on screen: a"}
        b = {"rule": "uitest.failed", "where": "ipad", "message": "AppReviewGateUITests/testX(): T.swift:131: on screen: b"}
        self.assertEqual(gate.blocker_key(a), gate.blocker_key(b))
        self.assertEqual(gate.blocker_key({"rule": "r", "where": "a/B.swift:90"}),
                         gate.blocker_key({"rule": "r", "where": "a/B.swift:91"}))

    @_fork_case("AppReviewGateTests")
    def test_missing_results_are_judged_apart_from_the_baseline(self) -> None:
        # Fail closed: a suite that never reported is new, whatever is known.
        _, known = self.ratchet_inputs([])
        out = self.root / "report.md"
        self.assertEqual(gate.main(["report", "--asc-skipped", "--known-blockers", str(known), "--out", str(out)]), 0)
        self.assertEqual(gate.main(["report", "--asc-skipped", "--expect-device", "ipad",
                                    "--known-blockers", str(known), "--out", str(out)]), 1)
        known.write_text("not json")
        self.assertEqual(gate.main(["report", "--asc-skipped", "--known-blockers", str(known), "--out", str(out)]), 1)


class RealTreeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is RealTreeTests:
            _ensure_fork_pool()

    """The checked-in history, the NEXT app's UI tests and the gate agree."""

    @_fork_case("RealTreeTests")
    def test_every_rejection_names_a_detector_that_exists_here(self) -> None:
        lint = gate.Lint(ROOT, "appstore")
        lint.check_history()
        self.assertEqual([f.message for f in lint.findings], [])

    @_fork_case("RealTreeTests")
    def test_every_common_rejection_is_mapped_to_a_detector_that_exists_here(self) -> None:
        lint = gate.Lint(ROOT, "internal-submission")
        entries = lint.check_common_rejections()
        self.assertGreaterEqual(len(entries), 30)
        self.assertEqual([f.message for f in lint.findings], [])

    @_fork_case("RealTreeTests")
    def test_the_real_app_passes_the_common_rejection_rules(self) -> None:
        # The App Group defaults reason, the background modes, UIWebView, the
        # in-app privacy link, keywords, notes and the shipping entitlements.
        for lane in gate.LANES:
            lint = gate.Lint(ROOT, lane)
            lint.check_privacy_manifests()
            lint.check_common_rejection_rules(lint.project_info())
            for rel in gate.APPSTORE_ENTITLEMENTS:
                lint.check_entitlements_used(plistlib.loads((ROOT / rel).read_bytes()), rel)
            self.assertEqual([f"{f.rule}: {f.message}" for f in lint.findings if f.severity == "blocker"], [], lane)

    @_fork_case("RealTreeTests")
    def test_the_real_app_passes_the_review_precautions(self) -> None:
        # Both submission notes answer 4.2.7, Screen Sharing is off in Release, and the recorded age
        # rating answers everything, unrestricted web access yes (the browser tab opens any website).
        for lane in gate.LANES:
            lint = gate.Lint(ROOT, lane)
            lint.check_review_precautions()
            self.assertEqual([f"{f.rule}: {f.message}" for f in lint.findings], [], lane)
        answers = json.loads((ROOT / gate.AGE_RATING_FILE).read_text())["answers"]
        self.assertIs(answers["unrestrictedWebAccess"], True)

    @_fork_case("RealTreeTests")
    def test_the_app_declares_a_specific_purpose_string_for_every_privacy_api_it_links(self) -> None:
        # Fails CI the moment the NEXT app (or a package it links) calls a
        # privacy API without its Info.plist purpose string, or a purpose
        # string reads as generic: iOS kills the app at the prompt, and App
        # Review rejects under 5.1.1 (first-user journey, permission audit).
        lint = gate.Lint(ROOT, "appstore")
        plist = lint.project_info()
        self.assertTrue(plist, "project.yml's CmuxMobileApp Info.plist properties could not be read")
        lint.check_info_plist(plist, gate.PROJECT_YML)
        privacy = [f"{f.rule}: {f.message}" for f in lint.findings if f.rule.startswith("privacy.")]
        self.assertEqual(privacy, [])

    @_fork_case("RealTreeTests")
    def test_the_workflow_runs_every_gate_test_by_its_real_name(self) -> None:
        # -only-testing names resolve only when target, class and method match.
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        tests = (ROOT / "cmux-next-ios/UITests/AppReviewGateUITests.swift").read_text()
        project = (ROOT / "cmux-next-ios/project.yml").read_text()
        for needle, text in (("CmuxMobileAppUITests:", project),
                             ("final class AppReviewGateUITests: XCTestCase", tests),
                             ("-only-testing:CmuxMobileAppUITests/AppReviewGateUITests", workflow),
                             ("-scheme CmuxMobileApp ", workflow)):
            self.assertTrue(needle in text, needle)

    @_fork_case("RealTreeTests")
    def test_the_ipad_leg_also_walks_every_screen_by_its_real_name(self) -> None:
        # 2026-12-05: the reviewer walk (light and dark, every screen) runs on the iPad leg, after the
        # gate's own suite; -only-testing resolves only a real class name.
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        walk = (ROOT / "cmux-next-ios/UITests/ReviewerWalkUITests.swift").read_text()
        self.assertIn("final class ReviewerWalkUITests: XCTestCase", walk)
        ipad = workflow.split('if [ "$family" = ipad ]; then\n            walk=(', 1)[1].split(")", 1)[0]
        self.assertIn("-only-testing:CmuxMobileAppUITests/ReviewerWalkUITests", ipad)
        self.assertIn("-only-testing:CmuxMobileAppUITests/AdaptiveWorkspaceUITests", ipad)
        self.assertNotIn("CMUX_MOBILE_APPLE_SIGN_IN=YES TARGETED_DEVICE_FAMILY=", workflow)
        self.assertIn('-only-testing:CmuxMobileAppUITests/AppReviewGateUITests ${walk[@]+"${walk[@]}"}', workflow)

    @_fork_case("RealTreeTests")
    def test_every_known_blocker_names_something_that_still_exists(self) -> None:
        # A renamed or deleted test would leave a pin nothing can match.
        known = json.loads((ROOT / gate.KNOWN_BLOCKERS_FILE).read_text())
        tests = (ROOT / "cmux-next-ios/UITests/AppReviewGateUITests.swift").read_text()
        for entry in known["blockers"]:
            rule, where, *rest = entry["key"].split("|")
            if rule == "uitest.failed":
                self.assertIn(where, ("iphone", "ipad", "duo"), entry["key"])
                name = rest[0].split("/")[-1].removesuffix("()")
                self.assertIn(f"func {name}(", tests, entry["key"])
            self.assertNotIn("agent", rule, "no agent rule is pinned")

    @_fork_case("RealTreeTests")
    def test_the_app_store_build_names_no_private_framework_path(self) -> None:
        # The binary scan's api.private-framework blocker (2.5.1) failed the
        # 1.0.0 upload's IPA check (run 44431574873): CmuxConversationUI named
        # ChatKit's PrivateFrameworks path. Packages compile into every
        # configuration, so the path lives only in the app target, compiled out
        # of every shipping build (CMUX_MOBILE_PRODUCTION: Production, TestFlight,
        # which builds the cmux INTERNAL record, TestFlightStaging and AppStore),
        # and the package is handed the bundle.
        packages = [p for p in (ROOT / "Packages/iOS").rglob("*.swift") if "PrivateFrameworks/" in p.read_text()]
        self.assertEqual(packages, [], "an iOS package names a PrivateFrameworks path")
        app = (ROOT / "cmux-next-ios/App/CmuxMobileApp.swift").read_text()
        self.assertIn("PrivateFrameworks/ChatKit.framework", app)
        depth = 0
        for line in app.splitlines():
            stripped = line.strip()
            if stripped == "#if !CMUX_MOBILE_PRODUCTION":
                depth += 1
            elif depth and stripped.startswith("#if"):
                depth += 1
            elif depth and stripped == "#endif":
                depth -= 1
            elif "PrivateFrameworks/" in line:
                self.assertGreater(depth, 0, f"outside #if !CMUX_MOBILE_PRODUCTION: {stripped}")
        project = (ROOT / gate.PROJECT_YML).read_text()
        for conditions in ("CMUX_MOBILE_PRODUCTION CMUX_MOBILE_TESTFLIGHT", "CMUX_MOBILE_PRODUCTION CMUX_MOBILE_APPSTORE"):
            self.assertIn(f"SWIFT_ACTIVE_COMPILATION_CONDITIONS: {conditions}", project)

    @_fork_case("RealTreeTests")
    def test_pushes_and_pull_requests_fail_on_a_new_blocker(self) -> None:
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        self.assertIn('--known-blockers "base/$known" --proposed-known-blockers "$known"', workflow)
        self.assertIn("ref: ${{ github.event.pull_request.base.sha }}", workflow)
        self.assertNotIn("ADVISORY", workflow)
        pull_request = workflow.split("  pull_request:", 1)[1].split("  workflow_dispatch:", 1)[0]
        self.assertIn('"cmux-next-ios/**"', pull_request)


class GateWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is GateWorkflowTests:
            _ensure_fork_pool()

    """The report's inputs and the workflow's wiring."""

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self) -> None:
        if hasattr(self, "tmp"):
            self.tmp.cleanup()

    @_fork_case("GateWorkflowTests")
    def test_the_gate_runs_no_agent_reviewer_pass(self) -> None:
        # Every check is deterministic: no model judges the build, and the
        # report takes no agent verdict (removed 2026-11-17).
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        for gone in ("Agent reviewer pass", "CLAUDE_CODE_OAUTH_TOKEN", "app_review_agent_pass",
                     "--expect-agent", "--agent-skipped", "agent-findings.json", "@anthropic-ai/claude-code"):
            self.assertNotIn(gone, workflow)
        # `agent_pass` stays declared as an ignored input (main's readiness workflow still dispatches
        # with it, and GitHub refuses an undeclared input), but nothing may read its value.
        self.assertNotIn("inputs.agent_pass", workflow)
        self.assertFalse((ROOT / "cmux-next-ios/scripts/app_review_agent_pass.py").exists())
        self.assertEqual(self.report("--expect-agent")[0], 2, "the report no longer knows the agent's flags")

    def report(self, *extra: str) -> tuple[int, str]:
        out = self.root / "report.md"
        out.unlink(missing_ok=True)
        try:
            code = gate.main(["report", "--asc-skipped", *extra, "--out", str(out)])
        except SystemExit as exit:  # a flag the report does not know
            code = exit.code
        return code, out.read_text() if out.exists() else ""

    def pick(self, exit_code: int) -> tuple[int, str, list[str]]:
        picker = self.root / "picker.py"
        picker.write_text(f"import sys\nprint('SIM-UDID')\nsys.exit({exit_code})\n")
        results = self.root / f"results-{exit_code}"
        results.mkdir()
        github_env = self.root / f"env-{exit_code}"
        github_env.write_text("")
        proc = subprocess.run(
            ["bash", "-e", str(ROOT / "cmux-next-ios/scripts/app_review_pick_step.sh"), "duo"],
            env=dict(os.environ, RESULTS=str(results), GITHUB_ENV=str(github_env), PICKER=str(picker)),
            capture_output=True, text=True)
        return proc.returncode, github_env.read_text(), sorted(p.name for p in results.iterdir())

    @_fork_case("GateWorkflowTests")
    def test_only_the_pickers_no_simulator_exit_skips_a_device(self) -> None:
        # Exit 3 is "no simulator for this family on the image": the leg
        # skips with a marker the report reads. Any other failure fails the
        # leg, so the report blocks on its missing result (#42997 review).
        self.assertEqual(self.pick(0), (0, "UDID=SIM-UDID\n", []))
        code, env, files = self.pick(3)
        self.assertEqual((code, env, files), (0, "", ["duo.skipped.json"]))
        code, env, files = self.pick(1)
        self.assertEqual((code, env, files), (1, "", []))

    @_fork_case("GateWorkflowTests")
    def test_notes_and_verify_evidence_alone_never_start_the_gate(self) -> None:
        # cmux#43251 changed only cmux-next-ios/SECURITY.md and verify/parity-mac.md under the
        # app and still walked the reviewer path on every device.

        doc = _safe_load_yaml((ROOT / ".github/workflows/ios-review-gate.yml").read_text())
        on = doc.get("on", doc.get(True))
        self.assertEqual(on["push"]["paths"], on["pull_request"]["paths"])
        for event in ("push", "pull_request"):
            patterns = on[event]["paths"]
            with self.subTest(event=event):
                for path in ("cmux-next-ios/SECURITY.md", "cmux-next-ios/verify/parity-mac.md",
                             "cmux-next-ios/verify/parity-mac/2026-11-25-find-in-terminal.md",
                             "cmux-next-ios/verify/alignment/alignscan.swift", "Packages/Shared/README.md"):
                    self.assertFalse(github_paths_match(patterns, path), path)
                for path in ("cmux-next-ios/CmuxMobileApp/App.swift", "cmux-next-ios/project.yml",
                             "cmux-next-ios/AppStoreReview/reviewer-setup.md",
                             "cmux-next-ios/AppStoreReview/known-blockers.json",
                             "Packages/Shared/CmuxTheme/Sources/X.swift", ".github/workflows/ios-review-gate.yml"):
                    self.assertTrue(github_paths_match(patterns, path), path)

    @_fork_case("GateWorkflowTests")
    def test_a_refused_package_fetch_never_ends_a_device_leg(self) -> None:
        # Run 45746201444 lost both device legs to `swift-crypto.git: ... returned error: 403`
        # inside build-for-testing, though the kept DerivedData slot held every clone.

        doc = _safe_load_yaml((ROOT / ".github/workflows/ios-review-gate.yml").read_text())
        steps = doc["jobs"]["reviewer-path"]["steps"]
        names = [step.get("name") for step in steps]
        resolve = steps[names.index("Resolve packages")]["run"]
        build = steps[names.index("Build the app and the gate for testing")]["run"]
        self.assertLess(names.index("Resolve packages"), names.index("Build the app and the gate for testing"))
        self.assertIn("-resolvePackageDependencies", resolve)
        self.assertIn("for wait_s in 0 30 90", resolve)
        self.assertIn("resolve -skipPackageUpdates", resolve)
        self.assertIn("-skipPackageUpdates", build)
        self.assertNotIn("xcodegen generate", build)

    def test_notes_and_verify_evidence_alone_never_start_the_kit_tests(self) -> None:
        # cmux#43251 changed only cmux-next-ios/SECURITY.md and verify/parity-mac.md under the
        # app and still ran CmuxMobileKit's tests, then went red on kit tests it never touched.

        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import ci_steps  # noqa: PLC0415

        doc = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-ios-kit.yml").read_text())
        on = doc.get("on", doc.get(True))
        # A feat-cmux-next pull request and the post-merge batch (suite pr-pipeline-ios, `ci/run route` over the
        # window's paths) both run the kit's tests as the ios-kit table step; the workflow's push names only itself.
        self.assertEqual(on["push"]["paths"], [".github/workflows/cmux-next-ios-kit.yml"])
        kit = ci_steps.load().steps["ios-kit"]
        matchers = {"table step": lambda path: ci_steps.routed(kit, [path])}
        for event, matches in matchers.items():
            with self.subTest(event=event):
                for path in ("cmux-next-ios/SECURITY.md", "cmux-next-ios/verify/parity-mac.md",
                             "cmux-next-ios/verify/parity-mac/2026-11-25-find-in-terminal.md",
                             "cmux-next-ios/verify/alignment/alignscan.swift",
                             "cmux-next-ios/CmuxMobileKit/README.md", "Packages/Shared/CmuxSpinner/README.md",
                             "Packages/Shared/CmuxTerminalStream/Sources/Resources/fixture.json",
                             "Packages/iOS/CmuxMobileShellModel/Sources/Resources/help.md"):
                    self.assertFalse(matches(path), path)
                for path in ("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/X.swift",
                             "cmux-next-ios/CmuxMobileKit/Package.swift", "cmux-next-ios/rust/Cargo.toml",
                             "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/Resources/notes.md",
                             "Packages/Shared/CmuxSpinner/Sources/CmuxSpinner/Resources/x.md",
                             "Packages/iOS/CmuxConversation/Sources/X.swift"):
                    self.assertTrue(matches(path), path)


def github_paths_match(patterns: list[str], path: str) -> bool:
    """GitHub's `paths` filter: the last pattern that matches PATH decides; a `!` one excludes it."""
    def regex(glob: str) -> str:
        out, i = [], 0
        while i < len(glob):
            if glob.startswith("**/", i):
                out.append("(?:.*/)?")
                i += 3
            elif glob.startswith("**", i):
                out.append(".*")
                i += 2
            elif glob[i] == "*":
                out.append("[^/]*")
                i += 1
            else:
                out.append(re.escape(glob[i]))
                i += 1
        return "".join(out)

    included = False
    for pattern in patterns:
        negated = pattern.startswith("!")
        if re.fullmatch(regex(pattern.removeprefix("!")), path):
            included = not negated
    return included


DEVICES_SCRIPT = ROOT / ".github/scripts/ios_review_gate_devices.py"
DEVICES_LIST = ROOT / ".github/ios-review-gate-devices.json"
PINS = ROOT / "scripts/ci/xcode-pins.txt"
PICKER = ROOT / "cmux-next-ios/scripts/app_review_pick_simulator.py"
PASSED = {"testNodes": [{"nodeType": "Test Case", "name": "testA()", "result": "Passed"}]}

# A stand-in `xcrun` for the macOS image's simctl: iPhone and iPad devices,
# and an iPhone Duo device type only with FAKE_SIM_DUO=1. A `simctl create` is
# logged to FAKE_SIM_CREATES, so a check that would create a simulator shows.
FAKE_XCRUN = """#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
if args[:2] == ["simctl", "create"]:
    open(os.environ["FAKE_SIM_CREATES"], "a").write(" ".join(args) + "\\n")
    print("CREATED-UDID")
    sys.exit(0)
if os.environ.get("FAKE_SIM_BROKEN") == "1":
    sys.exit(72)
types = [{"name": "iPhone 17 Pro Max", "identifier": "t.iphone"}, {"name": "iPad Pro 13-inch (M5)", "identifier": "t.ipad"}]
if os.environ.get("FAKE_SIM_DUO") == "1":
    types.append({"name": "iPhone Duo", "identifier": "t.duo"})
runtime = {"identifier": "r.ios26", "platform": "iOS", "version": "26.0", "isAvailable": True,
           "supportedDeviceTypes": [{"identifier": t["identifier"]} for t in types]}
what = args[2]
if what == "runtimes":
    print(json.dumps({"runtimes": [runtime]}))
elif what == "devices":
    print(json.dumps({"devices": {"r.ios26": [
        {"name": "iPhone 17 Pro Max", "udid": "U-IPHONE", "isAvailable": True},
        {"name": "iPad Pro 13-inch (M5)", "udid": "U-IPAD", "isAvailable": True}]}}))
elif what == "devicetypes":
    print(json.dumps({"devicetypes": types}))
else:
    sys.exit(2)
"""


class DevicePlanTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is DevicePlanTests:
            _ensure_fork_pool()

    """The plan job (Linux) decides which device legs take a Mac: a family the
    image has no simulator for leaves its skip marker from the plan and never
    queues, and every leg that does run checks the plan against its image."""

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self) -> None:
        if hasattr(self, "tmp"):
            self.tmp.cleanup()

    def script(self, *args: str, env: dict | None = None) -> subprocess.CompletedProcess:
        self.assertTrue(DEVICES_SCRIPT.is_file(), f"{DEVICES_SCRIPT.relative_to(ROOT)} decides the device legs")
        return subprocess.run([sys.executable, "-I", str(DEVICES_SCRIPT), *args], capture_output=True, text=True,
                              env=dict(os.environ, **(env or {})))

    def device_list(self) -> dict:
        self.assertTrue(DEVICES_LIST.is_file(), f"{DEVICES_LIST.relative_to(ROOT)} lists the image's simulators")
        return json.loads(DEVICES_LIST.read_text())

    def matching_pins(self, devices: dict) -> str:
        return f"# macOS  Xcode\n{devices['image']['macos']}       {devices['image']['xcode']}\n"

    def plan(self, devices: dict, pins: str, trust: str = "true") -> tuple[subprocess.CompletedProcess, dict, list]:
        devices_path = self.root / "devices.json"
        devices_path.write_text(json.dumps(devices))
        pins_path = self.root / "pins.txt"
        pins_path.write_text(pins)
        out = self.root / "planned"
        shutil.rmtree(out, ignore_errors=True)
        proc = self.script("plan", "--devices", str(devices_path), "--pins", str(pins_path), "--trust", trust,
                           "--out-dir", str(out))
        outputs = dict(line.split("=", 1) for line in proc.stdout.splitlines() if "=" in line)
        markers = sorted(p.name for p in out.iterdir()) if out.is_dir() else []
        return proc, outputs, markers

    def report(self, *args: str) -> tuple[int, str]:
        out = self.root / "report.md"
        out.unlink(missing_ok=True)
        code = gate.main(["report", "--asc-skipped", "--expect-device", "iphone", "--expect-device", "ipad",
                          "--expect-device-or-skipped", "duo", *args, "--out", str(out)])
        return code, out.read_text()

    def results(self, *families: str) -> list[str]:
        args = []
        for family in families:
            path = self.root / f"{family}.json"
            path.write_text(json.dumps(PASSED))
            args += ["--xcresult-json", str(path)]
        return args

    @_fork_case("DevicePlanTests")
    def test_the_plan_skips_duo_from_the_device_list_and_walks_the_rest(self) -> None:
        devices = self.device_list()
        proc, outputs, markers = self.plan(devices, self.matching_pins(devices))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(outputs["families"]), ["iphone", "ipad"])
        self.assertEqual(json.loads(outputs["skipped"]), ["duo"])
        self.assertTrue(json.loads(outputs["devices"])["decided"])
        self.assertEqual(markers, ["duo.skipped.json"])
        marker = json.loads((self.root / "planned/duo.skipped.json").read_text())
        self.assertEqual((marker["family"], marker["skipped"], marker["planned"]), ("duo", True, True))
        self.assertIn("iPhone Duo", marker["reason"])
        # A pin the list was not checked on, or another repository's image:
        # every family is walked and the legs' picker decides, as before.
        for pins, trust in ((f"{devices['image']['macos']}  99.9\n", "true"), (self.matching_pins(devices), "false")):
            proc, outputs, markers = self.plan(devices, pins, trust)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(json.loads(outputs["families"]), ["iphone", "ipad", "duo"])
            self.assertFalse(json.loads(outputs["devices"])["decided"])
            self.assertEqual(markers, [])

    @_fork_case("DevicePlanTests")
    def test_the_checked_in_list_matches_the_pinned_xcode(self) -> None:
        # The real list against the real pins: Duo takes no Mac today. A pin
        # bump that leaves the list behind walks every family (above) and
        # this names the list to check again.
        devices = self.device_list()
        proc, outputs, _ = self.plan(devices, PINS.read_text())
        self.assertEqual(proc.returncode, 0, proc.stderr)
        decision = json.loads(outputs["devices"])
        self.assertTrue(decision["decided"], decision.get("why"))
        self.assertEqual((decision["walk"], sorted(decision["skip"])), (["iphone", "ipad"], ["duo"]))

    @_fork_case("DevicePlanTests")
    def test_the_plans_duo_marker_stands_in_for_the_duo_leg(self) -> None:
        devices = self.device_list()
        proc, _, markers = self.plan(devices, self.matching_pins(devices))
        self.assertEqual((proc.returncode, markers), (0, ["duo.skipped.json"]), proc.stderr)
        code, text = self.report(*self.results("iphone", "ipad"), "--skipped", str(self.root / "planned/duo.skipped.json"))
        self.assertEqual(code, 0, text)
        self.assertIn("no duo suite result", self.report(*self.results("iphone", "ipad"))[1])

    @_fork_case("DevicePlanTests")
    def test_a_plan_that_drops_iphone_or_ipad_fails(self) -> None:
        for family, other in (("iphone", "ipad"), ("ipad", "iphone")):
            devices = self.device_list()
            devices["families"][family] = {"on_image": False, "reason": "not on this image"}
            proc, outputs, markers = self.plan(devices, self.matching_pins(devices))
            self.assertEqual(proc.returncode, 1, family)
            self.assertIn(f"the report requires {family}", proc.stderr)
            self.assertNotIn("families", outputs)
            self.assertEqual(markers, [])
            # A planned marker for a required family never passes the report.
            marker = self.root / f"{family}.skipped.json"
            marker.write_text(json.dumps({"family": family, "skipped": True, "planned": True, "reason": "x"}))
            duo = self.root / "duo.skipped.json"
            duo.write_text(json.dumps({"family": "duo", "skipped": True, "planned": True, "reason": "x"}))
            code, text = self.report(*self.results(other), "--skipped", str(marker), "--skipped", str(duo))
            self.assertEqual(code, 1)
            self.assertIn(f"no {family} suite result", text)

    def check(self, duo_on_image: bool, decision: dict,
              broken: bool = False) -> tuple[subprocess.CompletedProcess, Path, str]:
        bin_dir = self.root / "bin"
        bin_dir.mkdir(exist_ok=True)
        xcrun = bin_dir / "xcrun"
        xcrun.write_text(FAKE_XCRUN)
        xcrun.chmod(0o755)
        creates = self.root / "creates.log"
        creates.write_text("")
        out = self.root / "device-plan-mismatch.json"
        out.unlink(missing_ok=True)
        proc = self.script("check", "--plan", json.dumps(decision), "--picker", str(PICKER), "--out", str(out),
                           env={"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                                "FAKE_SIM_DUO": "1" if duo_on_image else "0", "FAKE_SIM_CREATES": str(creates),
                                "FAKE_SIM_BROKEN": "1" if broken else "0"})
        return proc, out, creates.read_text()

    @_fork_case("DevicePlanTests")
    def test_the_ipad_leg_takes_the_ipad_air_11_inch_app_review_rejected_on(self) -> None:
        # 2026-12-03: App Review rejected 1.0.0 on an iPad Air 11-inch (M3); the iPad leg walks that
        # iPad when the image has it, else a 13-inch one as before.
        bin_dir = self.root / "bin-air"
        bin_dir.mkdir(exist_ok=True)
        xcrun = bin_dir / "xcrun"
        xcrun.write_text(FAKE_XCRUN.replace(
            '{"name": "iPad Pro 13-inch (M5)", "udid": "U-IPAD", "isAvailable": True}]',
            '{"name": "iPad Pro 13-inch (M5)", "udid": "U-IPAD", "isAvailable": True}]'
            ' + ([{"name": "iPad Air 11-inch (M3)", "udid": "U-AIR11", "isAvailable": True}]'
            ' if os.environ.get("FAKE_SIM_AIR11") == "1" else [])'))
        xcrun.chmod(0o755)
        for air, udid in (("1", "U-AIR11"), ("0", "U-IPAD")):
            proc = subprocess.run([sys.executable, "-I", str(PICKER), "--family", "ipad", "--print-udid"],
                                  capture_output=True, text=True,
                                  env=dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", FAKE_SIM_AIR11=air,
                                           FAKE_SIM_CREATES=str(self.root / "creates-air.log")))
            self.assertEqual((proc.returncode, proc.stdout.strip()), (0, udid), proc.stderr)

    @_fork_case("DevicePlanTests")
    def test_picker_reuses_same_run_simulator_instead_of_creating_duplicates(self) -> None:
        bin_dir = self.root / "bin-reuse"
        bin_dir.mkdir(exist_ok=True)
        xcrun = bin_dir / "xcrun"
        xcrun.write_text('''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
if args[:2] == ["simctl", "create"]:
    open(os.environ["FAKE_SIM_CREATES"], "a").write(" ".join(args) + chr(10))
    print("CREATED-UDID")
    sys.exit(0)
types = [{"name": "iPhone 17 Pro Max", "identifier": "t.iphone"}]
runtime = {"identifier": "r.ios26", "platform": "iOS", "version": "26.0", "isAvailable": True,
           "supportedDeviceTypes": [{"identifier": "t.iphone"}]}
what = args[2]
if what == "runtimes":
    print(json.dumps({"runtimes": [runtime]}))
elif what == "devices":
    print(json.dumps({"devices": {"r.ios26": [
        {"name": "cmux review gate 424242 iPhone 17 Pro Max", "udid": "U-RUN-SIM", "isAvailable": True}]}}))
elif what == "devicetypes":
    print(json.dumps({"devicetypes": types}))
else:
    sys.exit(2)
''')
        xcrun.chmod(0o755)
        creates = self.root / "creates-reuse.log"
        creates.write_text("")
        base_env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", FAKE_SIM_CREATES=str(creates))
        same = subprocess.run([sys.executable, "-I", str(PICKER), "--family", "iphone", "--print-udid"],
                              capture_output=True, text=True, env=dict(base_env, GITHUB_RUN_ID="424242"))
        self.assertEqual((same.returncode, same.stdout.strip(), creates.read_text()), (0, "U-RUN-SIM", ""), same.stderr)
        other = subprocess.run([sys.executable, "-I", str(PICKER), "--family", "iphone", "--print-udid"],
                               capture_output=True, text=True, env=dict(base_env, GITHUB_RUN_ID="999999"))
        self.assertEqual((other.returncode, other.stdout.strip()), (0, "CREATED-UDID"), other.stderr)
        self.assertIn("cmux review gate 999999 iPhone 17 Pro Max", creates.read_text())

    @_fork_case("DevicePlanTests")
    def test_picker_cleanup_udid_deletes_only_review_gate_simulators(self) -> None:
        bin_dir = self.root / "bin-cleanup"
        bin_dir.mkdir(exist_ok=True)
        xcrun = bin_dir / "xcrun"
        xcrun.write_text('''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
if args[:2] in (["simctl", "shutdown"], ["simctl", "delete"]):
    open(os.environ["FAKE_SIM_ACTIONS"], "a").write(" ".join(args) + chr(10))
    sys.exit(0)
if args[:3] == ["simctl", "list", "devices"]:
    print(json.dumps({"devices": {"r.ios26": [
        {"name": "cmux review gate 424242 iPad Air 11-inch (M3)", "udid": "U-CREATED", "state": "Booted", "isAvailable": True},
        {"name": "iPhone 17 Pro Max", "udid": "U-STOCK", "state": "Booted", "isAvailable": True},
    ]}}))
    sys.exit(0)
sys.exit(2)
''')
        xcrun.chmod(0o755)
        actions = self.root / "cleanup-actions.log"
        actions.write_text("")
        env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", FAKE_SIM_ACTIONS=str(actions))
        p1 = subprocess.run([sys.executable, "-I", str(PICKER), "--cleanup-udid", "U-CREATED"],
                            capture_output=True, text=True, env=env)
        self.assertEqual(p1.returncode, 0, p1.stderr)
        p2 = subprocess.run([sys.executable, "-I", str(PICKER), "--cleanup-udid", "U-STOCK"],
                            capture_output=True, text=True, env=env)
        self.assertEqual(p2.returncode, 0, p2.stderr)
        self.assertEqual(actions.read_text().splitlines(), [
            "simctl shutdown U-CREATED",
            "simctl delete U-CREATED",
            "simctl shutdown U-STOCK",
        ])

    @_fork_case("DevicePlanTests")
    def test_picker_reap_stale_reaps_only_old_unowned_review_gate_simulators(self) -> None:
        import importlib.util  # noqa: PLC0415
        import unittest.mock  # noqa: PLC0415
        spec = importlib.util.spec_from_file_location("app_review_pick_simulator_test", PICKER)
        mod = importlib.util.module_from_spec(spec)
        assert spec.loader
        spec.loader.exec_module(mod)

        now = 1_800_000_000.0
        old_data = self.root / "old-sim/data"
        old_data.mkdir(parents=True)
        old_plist = old_data.parent / "device.plist"
        old_plist.write_text("plist")
        os.utime(old_plist, (now - 18_000, now - 18_000))

        u_old_booted = "11111111-1111-1111-1111-111111111111"
        u_old_shutdown = "22222222-2222-2222-2222-222222222222"
        u_current_run = "33333333-3333-3333-3333-333333333333"
        u_recent = "44444444-4444-4444-4444-444444444444"
        u_active_xcode = "55555555-5555-5555-5555-555555555555"
        u_stock_old = "66666666-6666-6666-6666-666666666666"

        from datetime import datetime, timezone  # noqa: PLC0415
        old_iso = datetime.fromtimestamp(now - 43_200, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        recent_iso = datetime.fromtimestamp(now - 1_800, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        fake_devices = {"devices": {"r.ios26": [
            {"name": "cmux review gate 1001 iPad Air 11-inch (M3)", "udid": u_old_booted, "state": "Booted",
             "isAvailable": True, "lastUsedAt": old_iso},
            {"name": "cmux review gate 1002 iPhone 17 Pro Max", "udid": u_old_shutdown, "state": "Shutdown",
             "isAvailable": True, "dataPath": str(old_data)},
            {"name": "cmux review gate 2000 iPad Air 11-inch (M3)", "udid": u_current_run, "state": "Booted",
             "isAvailable": True, "lastUsedAt": old_iso},
            {"name": "cmux review gate 1999 iPhone 17 Pro Max", "udid": u_recent, "state": "Booted",
             "isAvailable": True, "lastUsedAt": recent_iso},
            {"name": "cmux review gate 1003 iPhone 17 Pro Max", "udid": u_active_xcode, "state": "Booted",
             "isAvailable": True, "lastUsedAt": old_iso},
            {"name": "iPhone 17 Pro Max", "udid": u_stock_old, "state": "Booted",
             "isAvailable": True, "lastUsedAt": old_iso},
        ]}}
        ps_out = f"xcodebuild test-without-building -destination id={u_active_xcode},arch=arm64\n"
        called = []
        with unittest.mock.patch.object(mod, "simctl", return_value=fake_devices), \
                unittest.mock.patch.object(mod, "_simctl_best_effort", side_effect=lambda *a: called.append(a)):
            reaped = mod.reap_stale(stale_seconds=9000.0, current_run_id="2000", now=now, ps_output=ps_out)
        self.assertEqual(reaped, [u_old_booted, u_old_shutdown])
        self.assertEqual(called, [
            ("shutdown", u_old_booted),
            ("delete", u_old_booted),
            ("shutdown", u_old_shutdown),
            ("delete", u_old_shutdown),
        ])

    @_fork_case("DevicePlanTests")
    def test_review_gate_and_fuj_workflows_shut_down_and_clean_up_simulators(self) -> None:
        gate_doc = _safe_load_yaml((ROOT / ".github/workflows/ios-review-gate.yml").read_text())
        steps = gate_doc["jobs"]["reviewer-path"]["steps"]
        walk = next(s["run"] for s in steps if s.get("name", "").startswith("Walk the reviewer path"))
        self.assertIn("trap cleanup_sim EXIT INT TERM", walk)
        self.assertLess(walk.index("trap cleanup_sim EXIT INT TERM"), walk.index('xcrun simctl boot "$udid"'))
        cleanup = next((s for s in steps if s.get("name") == "Shut down and clean up the simulator"), None)
        self.assertIsNotNone(cleanup)
        self.assertEqual(cleanup.get("if"), "always()")
        self.assertIn("--cleanup-udid", cleanup["run"])
        self.assertIn("--reap-stale", cleanup["run"])
        self.assertIn("--reap-stale", (ROOT / "cmux-next-ios/scripts/app_review_pick_step.sh").read_text())

        fuj_doc = _safe_load_yaml((ROOT / ".github/workflows/first-user-journey-ios.yml").read_text())
        fuj_steps = fuj_doc["jobs"]["journey"]["steps"]
        fuj_walk = next(s["run"] for s in fuj_steps if s.get("name", "").startswith("Walk the journey"))
        self.assertIn("trap 'xcrun simctl shutdown", fuj_walk)
        self.assertLess(fuj_walk.index("trap 'xcrun simctl shutdown"), fuj_walk.index('xcrun simctl boot "$udid"'))
        fuj_rm = next(s for s in fuj_steps if s.get("name") == "Remove the run's simulator")
        self.assertEqual(fuj_rm.get("if"), "always()")
        self.assertIn('xcrun simctl shutdown "$SIM"', fuj_rm["run"])
        self.assertIn("--cleanup-udid", fuj_rm["run"])

    @_fork_case("DevicePlanTests")
    def test_a_leg_fails_loudly_when_the_image_disagrees_with_the_plan(self) -> None:
        skips_duo = {"decided": True, "xcode": "26.6", "walk": ["iphone", "ipad"], "skip": {"duo": "no Duo"}}
        proc, out, _ = self.check(False, skips_duo)
        self.assertEqual((proc.returncode, out.exists()), (0, False), proc.stderr)
        # The image gained the Duo the plan skipped: red, named, and nothing
        # created (the picker alone would create one).
        proc, out, creates = self.check(True, skips_duo)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("::error::the image has a duo simulator, but the plan skipped it", proc.stderr)
        self.assertEqual(json.loads(out.read_text())["mismatches"][0]["family"], "duo")
        self.assertEqual(creates, "")
        # The reverse: the plan walks Duo and the image has none.
        walks_duo = {"decided": True, "xcode": "26.6", "walk": ["iphone", "ipad", "duo"], "skip": {}}
        proc, out, _ = self.check(False, walks_duo)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("::error::the image has no duo simulator, but the plan walks it", proc.stderr)
        # A plan that decided nothing checks nothing.
        proc, out, _ = self.check(True, {"decided": False, "walk": ["iphone", "ipad", "duo"], "skip": {}})
        self.assertEqual((proc.returncode, out.exists()), (0, False))
        # A check that could not read the image is never agreement.
        proc, out, _ = self.check(False, skips_duo, broken=True)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("check could not read this image's simulators", proc.stderr)
        self.assertTrue(out.exists())
        # Nor is a plan or picker the check cannot load.
        out.unlink()
        proc = self.script("check", "--plan", "not json", "--picker", str(PICKER), "--out", str(out))
        self.assertEqual(proc.returncode, 1)
        self.assertIn("::error::the device check could not run", proc.stderr)
        self.assertTrue(out.exists())

    @_fork_case("DevicePlanTests")
    def test_the_matrix_walks_only_the_plans_families(self) -> None:
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        plan = workflow.split("\n  plan:\n", 1)[1].split("\n  lint:\n", 1)[0]
        reviewer = workflow.split("\n  reviewer-path:\n", 1)[1].split("\n  asc-validate:\n", 1)[0]
        report = workflow.split("\n  report:\n", 1)[1]
        self.assertIn("families: ${{ steps.devices.outputs.families }}", plan)
        self.assertIn("devices: ${{ steps.devices.outputs.devices }}", plan)
        self.assertIn(".github/scripts/ios_review_gate_devices.py plan", plan)
        self.assertIn("TRUST: ${{ github.repository_owner == 'manaflow-ai' }}", plan)
        # The planned skips reach the report through its review-gate-* download.
        self.assertIn("name: review-gate-planned-skips-${{ steps.plan.outputs.lane }}", plan)
        self.assertIn("${{ runner.temp }}/planned/*.skipped.json", plan)
        self.assertIn("        family: ${{ fromJSON(needs.plan.outputs.families) }}\n", reviewer)
        # Every leg checks the plan against its image; a mismatch fails the report.
        self.assertIn(".github/scripts/ios_review_gate_devices.py check", reviewer)
        self.assertIn('--out "$RESULTS/device-plan-mismatch.json"', reviewer)
        self.assertIn("            .github/scripts\n", reviewer)
        self.assertIn("find in -name 'device-plan-mismatch.json'", report)
        # The report's rules stay: iPhone and iPad are required, Duo may skip when unavailable.
        self.assertIn("--expect-device iphone --expect-device-or-skipped duo", report)
        self.assertIn('args+=(--expect-device ipad)', report)
        self.assertNotIn('expect-device-or-skipped ipad', report)


class InternalSubmissionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is InternalSubmissionTests:
            _ensure_fork_pool()

    """cmux INTERNAL (dev.cmux.app.internal) to App Review: the builder's
    `submittable` input (off for nightlies), the gate's internal-submission
    lane, the receipt it writes on a YES, and the dispatch-only submit."""

    @staticmethod
    def workflow(name: str) -> dict:
        return _safe_load_yaml((ROOT / ".github/workflows" / name).read_text())

    @staticmethod
    def triggers(doc: dict) -> dict:
        # PyYAML reads the bare key `on` as True.
        return doc.get("on", doc.get(True))

    @_fork_case("InternalSubmissionTests")
    def test_nightlies_stay_internal_only(self) -> None:
        doc = self.workflow("ios-internal-nightly.yml")
        submittable = self.triggers(doc)["workflow_dispatch"]["inputs"]["submittable"]
        self.assertEqual((submittable["type"], submittable["default"]), ("boolean", False))
        # The trigger takes `submittable` by hand only (#64433: a lane asks for an App Review build). Its push, the
        # nightly path, never has the input, so every read of it is the workflow_dispatch input, false by default.
        trigger = self.workflow("ios-internal-nightly-trigger.yml")
        trigger_input = self.triggers(trigger)["workflow_dispatch"]["inputs"]["submittable"]
        self.assertEqual((trigger_input["type"], trigger_input["default"]), ("boolean", False))
        self.assertNotIn("submittable", self.triggers(trigger)["push"] or {})
        reads = [s["env"]["SUBMITTABLE"] for job in trigger["jobs"].values() for s in job.get("steps", [])
                 if "SUBMITTABLE" in (s.get("env") or {})]
        self.assertTrue(reads)
        self.assertEqual(set(reads), {"${{ inputs.submittable == true }}"})
        upload = next(s["run"] for s in doc["jobs"]["upload"]["steps"] if s.get("id") == "upload")
        self.assertIn("reach=(--internal-only)", upload)
        self.assertIn('[ "$SUBMITTABLE" != true ] || reach=(--submittable)', upload)

    @_fork_case("InternalSubmissionTests")
    def test_the_builder_gates_the_exact_ipa_and_writes_a_receipt_only_on_yes(self) -> None:
        jobs = self.workflow("ios-internal-nightly.yml")["jobs"]
        gate_job = jobs["review-gate"]
        self.assertEqual(gate_job["uses"], "./.github/workflows/ios-review-gate.yml")
        self.assertEqual(gate_job["with"]["lane"], "internal-submission")
        self.assertEqual(gate_job["with"]["ipa_artifact_name"], "cmux-internal-submission-ipa-${{ github.run_id }}")
        self.assertIn("inputs.submittable", gate_job["if"])
        # Run 45038240860: a called workflow gets no secret its caller does not pass, so asc validate had no key.
        asc_keys = {"ASC_API_KEY_ID", "ASC_API_ISSUER_ID", "ASC_API_KEY_P8_BASE64"}
        # Run 46151995589 (2026-11-28): without the routing App key the plan's picker read the queue with the
        # spent job token, got HTTP 403 and kept Blacksmith; the key is read-only on runners, not a signing secret.
        # #63691 (2026-11-30) mints the routing and read tokens as cmux-bot first, the controller's App only when
        # cmux-bot is unset, so the gate takes both App keys; each is read-only on runners, not a signing secret.
        passed = asc_keys | {"GLAEDA_ROUTE_APP_KEY", "CMUX_BOT_APP_KEY"}
        self.assertEqual(gate_job["secrets"], {k: f"${{{{ secrets.{k} }}}}" for k in passed})
        declared = self.triggers(self.workflow("ios-review-gate.yml"))["workflow_call"]["secrets"]
        # The R2 cache keys are declared for the gate's own push/PR runs and stay empty when called.
        unpassed = {"CI_CACHE_R2_ACCESS_KEY_ID", "CI_CACHE_R2_SECRET_ACCESS_KEY", "CI_CACHE_R2_ACCOUNT_ID"}
        self.assertEqual(set(declared), passed | unpassed)
        self.assertFalse(set(gate_job["secrets"]) & unpassed)
        receipt_if = jobs["submission-receipt"]["if"]
        for need in ("needs.review-gate.result == 'success'", "needs.review-gate.outputs.blocking == '0'",
                     "needs.review-gate.outputs.sha == inputs.sha"):
            self.assertIn(need, receipt_if)

    @_fork_case("InternalSubmissionTests")
    def test_the_gate_runs_asc_validate_for_internal_submissions_on_the_builder_branch(self) -> None:
        job = self.workflow("ios-review-gate.yml")["jobs"]["asc-validate"]
        self.assertIn("needs.plan.outputs.lane == 'internal-submission' && github.ref == 'refs/heads/rc/cnx-ios-builder'", job["if"])
        self.assertIn("vars.IOS_INTERNAL_APP_ID", job["env"]["ASC_APP_ID"])
        self.assertIn("options: [appstore, internal, internal-submission]",
                      (ROOT / ".github/workflows/ios-review-gate.yml").read_text())

    @_fork_case("InternalSubmissionTests")
    def test_the_submit_workflow_runs_only_by_hand_with_a_confirm(self) -> None:
        doc = self.workflow("ios-internal-submit.yml")
        on = self.triggers(doc)
        self.assertEqual(set(on), {"push", "workflow_dispatch"}, "no schedule, no workflow_call")
        self.assertEqual(on["push"], {"branches": ["rc/cnx-ios-builder"]})
        for name, job in doc["jobs"].items():
            self.assertIn("github.event_name == 'workflow_dispatch'", job["if"], name)
            self.assertIn("github.ref == 'refs/heads/rc/cnx-ios-builder'", job["if"], name)
        submit = doc["jobs"]["submit"]["steps"][-1]["run"]
        self.assertIn('[ "$CONFIRM" != SUBMIT ] || mode=--confirm-submit', submit)
        self.assertIn("mode=--dry-run", submit)

    @_fork_case("InternalSubmissionTests")
    def test_api_submission_keeps_release_keys_on_isolated_linux(self) -> None:
        job = self.workflow("ios-internal-submit.yml")["jobs"]["submit"]
        self.assertEqual(job["runs-on"], "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}")
        self.assertEqual(job["environment"], "release")
        self.assertEqual(job["needs"], "check")
        steps = job["steps"]
        installer = next(s["run"] for s in steps if s.get("name") == "Install pinned Linux asc")
        self.assertIn("sha256sum --check --status", installer)
        self.assertLess(installer.index("sha256sum"), installer.index('"$bin/asc" --version'))
        self.assertIn("linux_$arch", installer)
        all_runs = "\n".join(s.get("run", "") for s in steps)
        self.assertNotIn("brew", all_runs)
        self.assertNotIn("select-ci-xcode", all_runs)
        self.assertIn('chmod 600 "$key_dir/AuthKey.p8"', all_runs)

    @_fork_case("InternalSubmissionTests")
    def test_the_submission_writes_cmux_internals_own_review_notes(self) -> None:
        # The INTERNAL record sells nothing: its submit writes review-notes-asc-internal.txt
        # (asc_review_package.py --config TestFlight) before it validates and submits.
        steps = self.workflow("ios-internal-submit.yml")["jobs"]["submit"]["steps"]
        self.assertIn("cmux-next-ios/AppStoreReview", steps[0]["with"]["sparse-checkout"].split())
        self.assertIn('--build-number "$BUILD_NUMBER" --config TestFlight "$mode"', steps[-1]["run"])
        script = (ROOT / "cmux-next-ios/scripts/asc_submit_review.sh").read_text()
        notes_at = script.index('asc_review_package.py" --app "$app" --config "$config" "${notes[@]}"')
        self.assertLess(notes_at, script.index("asc validate --app"))
        self.assertIn("[[ $dry_run == 0 ]] || notes+=(--dry-run)", script)
        proc = subprocess.run(["bash", str(ROOT / "cmux-next-ios/scripts/asc_submit_review.sh"), "submit", "--app", "1",
                               "--version", "1.2.0", "--build-number", "2", "--dry-run"], capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("submit needs --config AppStore or TestFlight", proc.stderr)

    @_fork_case("InternalSubmissionTests")
    def test_the_receipt_round_trips_and_refuses_another_run_or_a_blocker(self) -> None:
        nightly = self.workflow("ios-internal-nightly.yml")["jobs"]["submission-receipt"]["steps"][0]["run"]
        check = next(s["run"] for s in self.workflow("ios-internal-submit.yml")["jobs"]["check"]["steps"]
                     if s.get("id") == "receipt")
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            (tmp_path / "ipa").mkdir()
            (tmp_path / "ipa/CmuxMobileApp.ipa").write_bytes(b"ipa")
            import hashlib  # noqa: PLC0415
            ipa_sum = hashlib.sha256(b"ipa").hexdigest()
            env = dict(os.environ, RUNNER_TEMP=tmp, GITHUB_STEP_SUMMARY=str(tmp_path / "summary"), SHA="a" * 40,
                       MARKETING="1.2.0", BUILD_NUMBER="20261122120000", IPA_SHA256=ipa_sum, BLOCKING="0",
                       GITHUB_RUN_ID="123")
            self.assertEqual(subprocess.run(["bash", "-e", "-c", nightly], env=env).returncode, 0)
            receipt = tmp_path / "receipt/submission.json"

            def checked(run: str) -> tuple[int, str]:
                out = tmp_path / "out"
                out.write_text("")
                proc = subprocess.run(["bash", "-e", "-c", check], capture_output=True, text=True,
                                      env=dict(os.environ, RUNNER_TEMP=tmp, GITHUB_OUTPUT=str(out), BUILD_RUN=run))
                return proc.returncode, out.read_text()

            self.assertEqual(checked("123"), (0, f"marketing=1.2.0\nbuild_number=20261122120000\nsha={'a' * 40}\n"))
            self.assertEqual(checked("124")[0], 1, "another run's receipt")
            (tmp_path / "ipa/CmuxMobileApp.ipa").write_bytes(b"other")
            self.assertEqual(checked("123")[0], 1, "an IPA that is not the gated one")
            (tmp_path / "ipa/CmuxMobileApp.ipa").write_bytes(b"ipa")
            receipt.write_text(json.dumps(dict(json.loads(receipt.read_text()), blocking="2")))
            self.assertEqual(checked("123")[0], 1, "a gate with blockers")

    @_fork_case("InternalSubmissionTests")
    def test_scripts_refuse_an_internal_only_submission_and_a_submit_without_a_mode(self) -> None:
        proc = subprocess.run(["bash", str(ROOT / "cmux-next-ios/scripts/testflight-build.sh"), "--submittable", "--internal-only"],
                              capture_output=True, text=True)
        self.assertEqual(proc.returncode, 2)
        self.assertIn("--internal-only would keep an App Store build out of App Review", proc.stderr)
        submit = ROOT / "cmux-next-ios/scripts/asc_submit_review.sh"
        for args, message in ((["submit", "--app", "6791408425", "--version", "1.2.0", "--build-number", "1"],
                               "exactly one of --dry-run or --confirm-submit"),
                              (["submit", "--app", "6791408425", "--version", "1.2.0", "--build-number", "1",
                                "--dry-run", "--confirm-submit"], "exactly one of --dry-run or --confirm-submit"),
                              (["attach", "--app", "x", "--version", "1.2.0", "--build-number", "1"], "--app must be"),
                              (["release"], "attach or submit")):
            proc = subprocess.run(["bash", str(submit), *args], capture_output=True, text=True)
            self.assertNotEqual(proc.returncode, 0, args)
            self.assertIn(message, proc.stderr, args)


_FORK_CLASSES.update({
    "AppReviewGateTests": AppReviewGateTests,
    "RealTreeTests": RealTreeTests,
    "GateWorkflowTests": GateWorkflowTests,
    "DevicePlanTests": DevicePlanTests,
    "InternalSubmissionTests": InternalSubmissionTests,
})


if __name__ == "__main__":
    unittest.main()
