#!/usr/bin/env python3
"""The iPhone app's one billing gate (BillingGate.billingEnabled) holds in the source.

v1 of the cmux-next iPhone app ships with no billing (Aziz, 2026-12-03: "hide everything IAP
related for now"). The Swift gate and its UI test (BillingHiddenUITests) prove the screens; this
proves what a screen cannot show:

  - StoreKit is never touched at launch: the only live StoreKit client is built in
    CmuxMobileAuthModel.makeBillingModel behind the gate, the root builds the model only with
    billing on, and Apple's manage sheet is behind the gate too.
  - Every BillingEntryPoint case reaches the plans only through a surface that reads the gated
    model (RootView's offeredBilling), or through no control at all.
  - No link the app opens (CmuxLink, OpenedURL) names plans, billing or a purchase.
  - The release default is off, and the DEV switch is in the catalog switch.sh reads.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "cmux-next-ios"
KIT = APP / "CmuxMobileKit/Sources"
BILLING = ROOT / "Packages/iOS/CmuxMobileBilling/Sources"
GATE = KIT / "CmuxMobileModel/BillingGate.swift"
SWITCH = KIT / "CmuxMobileModel/DevSwitches/DevSwitch+BillingEnabled.swift"
CATALOG = KIT / "CmuxMobileModel/DevSwitches/DevSwitchCatalog.swift"
AUTH = KIT / "CmuxMobileAuth/CmuxMobileAuthModel.swift"
ROOT_VIEW = KIT / "CmuxMobileShell/RootView.swift"
SHELL_VIEW = KIT / "CmuxMobileShell/ShellView.swift"
MANAGE = KIT / "CmuxMobileSettings/ManageSubscriptions.swift"
ENTRY_POINT = BILLING / "CmuxMobileBilling/BillingEntryPoint.swift"
# Sources the app links that may name StoreKit APIs: the billing package (reached only through a
# BillingModel the gate never builds while off) and the gated manage-subscription helper.
STOREKIT_ALLOWED = (BILLING, MANAGE)
STOREKIT_API = re.compile(r"^\s*import StoreKit\b|\bProduct\.products\(|\bTransaction\.(updates|unfinished|currentEntitlements|all)\b"
                          r"|\bAppStore\.(sync|showManageSubscriptions)\(|\bLiveStoreKitClient\(", re.M)


def swift_files(*bases: Path):
    for base in bases:
        for path in base.rglob("*.swift"):
            if "Tests" in path.parts or any(p.endswith("Tests") for p in path.parts):
                continue
            yield path


def function_body(text: str, signature: str) -> str:
    start = text.index(signature)
    depth, i = 0, text.index("{", start)
    for j in range(i, len(text)):
        depth += {"{": 1, "}": -1}.get(text[j], 0)
        if depth == 0:
            return text[i:j + 1]
    raise AssertionError(f"unbalanced body for {signature}")


class BillingGateSourceTests(unittest.TestCase):
    def test_v1_ships_with_billing_off(self) -> None:
        text = GATE.read_text()
        self.assertRegex(text, r"public static let billingEnabled = false\b")
        # Release builds read only the constant; the switch only under DEBUG.
        self.assertRegex(text, r"#if DEBUG\s+public static let readsDevSwitch = true\s+#else\s+public static let readsDevSwitch = false")

    def test_the_dev_switch_is_in_the_catalog_off_by_default(self) -> None:
        self.assertRegex(CATALOG.read_text(), r"(?m)^\s*\.billingEnabled,$", "DevSwitches.all lists billing.enabled")
        match = re.search(r'static let billingEnabled = DevSwitch\(\s*"billing\.enabled",\s*title:\s*"[^"]*",\s*default:\s*"([^"]*)",\s*\[(.*?)\]\s*\)',
                          SWITCH.read_text(), re.S)
        self.assertIsNotNone(match, "billing.enabled is declared in the form switch.sh reads")
        self.assertEqual(match.group(1), "off")
        self.assertEqual(sorted(re.findall(r'"(\w+)"\s*:', match.group(2))), ["off", "on"])

    def test_storekit_is_named_only_behind_the_gate(self) -> None:
        stray = []
        for path in swift_files(APP / "App", KIT, ROOT / "Packages/iOS/CmuxConversation/Sources"):
            if any(path.is_relative_to(allowed) for allowed in STOREKIT_ALLOWED):
                continue
            code = "\n".join(line for line in path.read_text(errors="ignore").splitlines() if not line.lstrip().startswith("//"))
            for match in STOREKIT_API.finditer(code):
                if path == AUTH and match.group(0) == "LiveStoreKitClient(":
                    continue  # makeBillingModel, checked below
                stray.append(f"{path.relative_to(ROOT)}: {match.group(0).strip()}")
        self.assertEqual(stray, [], "a StoreKit call outside the gated billing code")

    def test_the_live_storekit_client_is_built_only_with_billing_on(self) -> None:
        auth = AUTH.read_text()
        self.assertEqual(auth.count("LiveStoreKitClient("), 1, "one live StoreKit client, in makeBillingModel")
        body = function_body(auth, "public func makeBillingModel(")
        self.assertIn("LiveStoreKitClient(", body)
        self.assertRegex(body, r"^\s*\{\s*guard billingEnabled,", "the gate is makeBillingModel's first check")
        self.assertIn("billingEnabled: Bool = BillingGate.isEnabled()", auth)

    def test_the_root_builds_billing_only_with_billing_on(self) -> None:
        root = ROOT_VIEW.read_text()
        self.assertEqual(len(re.findall(r"\bmakeBillingModel\(", root)), 1)
        sync = function_body(root, "private func syncBilling(")
        gate_at = sync.index("guard billingOn else { return }")
        self.assertLess(gate_at, sync.index("makeBillingModel("))
        self.assertLess(gate_at, sync.index("BillingDemo()"))
        self.assertLess(gate_at, sync.index("retryUndeliveredTransactions()"))
        self.assertLess(gate_at, sync.index(".start()"))
        # The model is built in syncBilling alone.
        self.assertEqual(len(re.findall(r"(?<!let )\bbilling = ", root)), 2, "syncBilling's two assignments only")

    def test_the_manage_sheet_is_behind_the_gate(self) -> None:
        body = function_body(MANAGE.read_text(), "func openAppStoreSubscriptionManagement(")
        self.assertLess(body.index("guard billingEnabled else"), body.index("AppStore.showManageSubscriptions"))

    def test_every_entry_point_reads_the_gated_model(self) -> None:
        cases = re.findall(r"^\s*case (\w+)", ENTRY_POINT.read_text(), re.M)
        self.assertEqual(sorted(cases), ["cloudUpgrade", "onboarding", "settings"],
                         "a new BillingEntryPoint: route it through the gated model and add it here")
        root = ROOT_VIEW.read_text()
        app_sources = {p: p.read_text(errors="ignore") for p in swift_files(APP / "App", KIT)}
        # Every surface in the app gets the model from RootView's gated property.
        self.assertIn("private var offeredBilling: BillingModel? { BillingGate.offered(billing, enabled: billingOn) }", root)
        for surface in (".environment(offeredBilling)", "guard let billing = offeredBilling else { return nil }",
                        "sellsPlans: offeredBilling != nil"):
            self.assertIn(surface, root)
        # ShellView (its own file) re-injects what it read from the environment (already the gated model).
        shell_view = SHELL_VIEW.read_text()
        self.assertIn("@Environment(BillingModel.self) private var billing: BillingModel?", shell_view)
        ungated = [m.group(0) for m in re.finditer(r"\.environment\(billing\)", root + shell_view)]
        # ShellView's and setupPlanPage's (whose `billing` is `let billing = offeredBilling`).
        self.assertEqual(len(ungated), shell_view.count(".environment(billing)") + 1, "the root injects only offeredBilling")
        uses = {case: [] for case in cases}
        for path, text in app_sources.items():
            for case in cases:
                if re.search(rf"entryPoint:\s*\.{case}\b", text):
                    uses[case].append(path.relative_to(ROOT).as_posix())
        # settings: Settings > Plan (MobileSettingsPlanSection, drawn only with a model) and the
        # DEBUG rig sheet, which reads ShellView's environment model.
        for path in uses["settings"]:
            self.assertTrue(path.endswith("CmuxMobileShell/BillingDemo.swift"), path)
        # onboarding: setup's plans page, built only from offeredBilling (setupPlanPage).
        self.assertEqual([p for p in uses["onboarding"] if not p.endswith("CmuxMobileShell/OnboardingPlansPage.swift")], [])
        self.assertIn("OnboardingPlansPage(next: next).environment(billing)", function_body(root, "private var setupPlanPage:"))
        # cloudUpgrade: no control in the app opens it.
        self.assertEqual(uses["cloudUpgrade"], [])
        settings = (KIT / "CmuxMobileSettings/SettingsScreen.swift").read_text()
        self.assertIn("MobileSettingsPlanSection()", settings)
        section = (BILLING / "CmuxMobileBillingUI/MobileSettingsPlanSection.swift").read_text()
        self.assertIn("if let billing {", section, "Settings > Plan draws nothing without a model")

    def test_no_link_opens_plans(self) -> None:
        words = re.compile(r"\b(plans?|billing|pricing|subscri\w*|purchase\w*|upgrade|paywall)\b", re.I)
        for path in (KIT / "CmuxMobileModel/CmuxLink.swift", KIT / "CmuxMobileShell/OpenedURL.swift"):
            text = path.read_text()
            cases = re.findall(r"^\s*case (\w+)", text, re.M)
            self.assertEqual([c for c in cases if words.search(c)], [], f"{path.name} has a billing route")
            literals = re.findall(r'"([a-z]+)"', text)
            self.assertEqual([lit for lit in literals if words.fullmatch(lit)], [], f"{path.name} parses a billing path")


if __name__ == "__main__":
    unittest.main()
