#!/usr/bin/env python3
"""The iPhone app embeds exactly the app extensions its distribution builds sign, and no script deletes one.

#87474 embedded the Share extension in every configuration, then removed it from the TestFlight and
App Store ones in a post-build script. A plain build passes, but "xcodebuild archive" reads the
Info.plist of every appex the Embed phase lists, so every TestFlight archive from 2026-12-22 03:00Z
failed with "Couldn't load Info dictionary for ... CmuxMobileShareExtension.appex" (run 50959094233).
A configuration leaves an extension out with EXCLUDED_SOURCE_FILE_NAMES, which the Embed phase honors.

This resolves cmux-next-ios/project.yml's settings per configuration, without Xcode.
"""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
PROJECT_YML = ROOT / "cmux-next-ios/project.yml"
TESTFLIGHT_SCRIPT = ROOT / "cmux-next-ios/scripts/testflight-build.sh"
APP = "CmuxMobileApp"
DISTRIBUTION = ("TestFlight", "TestFlightStaging", "AppStore", "Beta")

INNERMOST = re.compile(r"\$[({]([A-Za-z0-9_]+)[)}]")
SCRIPT_KEYS = ("preBuildScripts", "postCompileScripts", "postBuildScripts")
DELETES = re.compile(r"\b(rm|mv|unlink|rmdir|trash)\b|\s-delete\b")
EMBEDDED = re.compile(r"PLUGINS_FOLDER_PATH|PlugIns|\.appex")


def settings(project: dict, target: dict, config: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for scope in (project.get("settings") or {}, target.get("settings") or {}):
        for layer in (scope.get("base") or {}, (scope.get("configs") or {}).get(config) or {}):
            for key, value in layer.items():
                old = out.get(key, "")
                out[key] = str(value).replace("$(inherited)", old)
    return out


def resolve(value: str, values: dict[str, str]) -> str:
    # Innermost first, so $(A_$(B)) becomes $(A_NO) and then A_NO's value.
    for _ in range(50):
        new = INNERMOST.sub(lambda m: values.get(m.group(1), ""), value)
        if new == value:
            return value
        value = new
    raise AssertionError(f"build setting does not resolve: {value}")


def extensions(project: dict) -> set[str]:
    """The app-extension targets the app embeds (xcodegen embeds one unless `embed: false`)."""
    targets = project["targets"]
    return {
        d["target"] for d in targets[APP]["dependencies"]
        if d.get("embed", True) and targets.get(d.get("target"), {}).get("type") == "app-extension"
    }


def embedded(project: dict, config: str) -> set[str]:
    values = settings(project, project["targets"][APP], config)
    excluded = resolve(values.get("EXCLUDED_SOURCE_FILE_NAMES", ""), values).split()
    return {name for name in extensions(project) if f"{name}.appex" not in excluded}


def signed_by_testflight_build(config: str, project_yml: str | None = None) -> set[str]:
    """The extensions testflight-build.sh signs for `config`: its own code, run on project.yml's text."""
    script = TESTFLIGHT_SCRIPT.read_text()
    assert '"${signed_appexes[@]}"' in script.split('[[ "$appexes" == ', 1)[1].splitlines()[0], \
        f"the exact app extension check is not in {TESTFLIGHT_SCRIPT}"
    setting = re.search(r"^config_setting\(\) \{.*?^\}$", script, re.S | re.M).group(0)
    block = re.search(r"^# >>> share extension.*?^# <<< share extension$", script, re.S | re.M).group(0)
    out = subprocess.run(
        ["bash", "-c", f'set -euo pipefail\nconfig=$1 project_yml=$2\n{setting}\n{block}\nprintf "%s\\n" "${{signed_appexes[@]}}"',
         "_", config, PROJECT_YML.read_text() if project_yml is None else project_yml],
        check=True, capture_output=True, text=True)
    return set(out.stdout.split())


def deleting_scripts(project: dict) -> list[str]:
    out = []
    for target_name, target in project["targets"].items():
        for key in SCRIPT_KEYS:
            for phase in target.get(key) or []:
                text = str(phase.get("script", "")).replace("\\\n", " ")
                if any(DELETES.search(line) and EMBEDDED.search(line) for line in text.splitlines()):
                    out.append(f"{target_name}: {phase.get('name')}")
    return out


class EmbeddedExtensionsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.project = yaml.safe_load(PROJECT_YML.read_text())

    def test_distribution_builds_embed_exactly_the_extensions_that_are_signed(self):
        for config in DISTRIBUTION:
            with self.subTest(config=config):
                signed = signed_by_testflight_build(config)
                self.assertTrue(signed)
                self.assertIn(config, self.project["configs"])
                self.assertEqual(
                    embedded(self.project, config), signed,
                    f"{config} embeds other extensions than testflight-build.sh signs: leave one out with "
                    "EXCLUDED_SOURCE_FILE_NAMES, or give it a profile and a check in testflight-build.sh")

    def test_the_app_store_build_ships_the_share_extension(self):
        """Aziz, 2026-12-22: "the iOS share extension doesn't work on the latest TestFlight" (com.cmux.app):
        it was merged but left out of the AppStore configuration that TestFlight builds."""
        self.assertIn("CmuxMobileShareExtension", embedded(self.project, "AppStore"))

    def test_the_signer_takes_a_commit_from_before_the_extension(self):
        # The builder branch's copy of the script signs whichever commit it is given.
        old = "settings:\n  base:\n    MARKETING_VERSION: 1.2.0\n  configs:\n    AppStore:\n      MARKETING_VERSION: 1.0.4\n"
        self.assertEqual(signed_by_testflight_build("AppStore", old),
                         {"CmuxMobileNotificationContent", "CmuxMobileNotificationService"})

    def test_dev_builds_embed_every_extension(self):
        for config in ("Debug", "Demo"):
            with self.subTest(config=config):
                self.assertIn(config, self.project["configs"])
                self.assertEqual(embedded(self.project, config), extensions(self.project))

    def test_an_extension_is_embedded_exactly_when_it_may_be_signed(self):
        for config in self.project["configs"]:
            for name in extensions(self.project):
                with self.subTest(config=config, extension=name):
                    values = settings(self.project, self.project["targets"][name], config)
                    allowed = resolve(values.get("CODE_SIGNING_ALLOWED", "YES"), values) != "NO"
                    self.assertEqual(name in embedded(self.project, config), allowed)

    def test_no_build_script_deletes_an_embedded_extension(self):
        self.assertEqual(deleting_scripts(self.project), [])

    def test_the_guard_sees_the_script_that_broke_testflight(self):
        script = ('[ "${CMUX_MOBILE_SHARE_EXTENSION}" = NO ] || exit 0\n'
                  'rm -rf "${TARGET_BUILD_DIR}/${PLUGINS_FOLDER_PATH}/CmuxMobileShareExtension.appex"\n')
        broken = {"targets": {APP: {"postBuildScripts": [{"name": "Share extension", "script": script}]}}}
        self.assertEqual(deleting_scripts(broken), [f"{APP}: Share extension"])


if __name__ == "__main__":
    unittest.main()
