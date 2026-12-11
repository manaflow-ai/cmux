#!/usr/bin/env python3
"""The app-linked crate license gate (plans/cmux-next/remote-desktop-c7.md 3):
x264, cmux-rd-host and OpenH264 source never enter an app-linked crate graph,
and every crate in it carries an allowed license or is one of the ten named
first-party GPL crates. Runs on synthetic `cargo metadata` output, no cargo."""

import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "check_app_crate_licenses", ROOT / "scripts/cmux-next/check_app_crate_licenses.py"
)
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)


def metadata(packages, edges, root="cmux-app-ffi", features=None):
    """packages: {name: license}; edges: {name: [(dep, kind)]} with kind None (normal) or "build"/"dev";
    features: {name: [resolved features]}."""
    features = features or {}
    pkgs = [{"id": n, "name": n, "license": lic, "features": {}} for n, lic in packages.items()]
    nodes = [
        {
            "id": n,
            "features": features.get(n, []),
            "deps": [{"pkg": d, "dep_kinds": [{"kind": k}]} for d, k in edges.get(n, [])],
        }
        for n in packages
    ]
    return {"packages": pkgs, "resolve": {"root": root, "nodes": nodes}}


class AppCrateLicenseGate(unittest.TestCase):
    def test_a_clean_graph_passes(self):
        m = metadata(
            {"cmux-app-ffi": "GPL-3.0-or-later", "cmux-rd-ffi": "GPL-3.0-or-later", "serde": "MIT OR Apache-2.0"},
            {"cmux-app-ffi": [("cmux-rd-ffi", None)], "cmux-rd-ffi": [("serde", None)]},
        )
        self.assertEqual(gate.check(m, "cmux-app-ffi"), [])

    def test_x264_and_the_host_crate_are_refused(self):
        m = metadata(
            {"cmux-app-ffi": "GPL-3.0-or-later", "cmux-rd-host": "GPL-3.0-or-later", "x264-sys": "GPL-2.0"},
            {"cmux-app-ffi": [("cmux-rd-host", None)], "cmux-rd-host": [("x264-sys", None)]},
        )
        problems = "\n".join(gate.check(m, "cmux-app-ffi"))
        self.assertIn("cmux-rd-host", problems)
        self.assertIn("x264-sys", problems)

    def test_openh264_built_from_source_is_refused(self):
        m = metadata(
            {"cmux-app-ffi": "GPL-3.0-or-later", "openh264-sys2": "BSD-2-Clause"},
            {"cmux-app-ffi": [("openh264-sys2", None)]},
            features={"openh264-sys2": ["source"]},
        )
        self.assertTrue(any("openh264" in p for p in gate.check(m, "cmux-app-ffi")))

    def test_openh264_loading_ciscos_library_at_runtime_is_allowed(self):
        m = metadata(
            {"cmux-app-ffi": "GPL-3.0-or-later", "openh264-sys2": "BSD-2-Clause"},
            {"cmux-app-ffi": [("openh264-sys2", None)]},
            features={"openh264-sys2": ["libloading"]},
        )
        self.assertEqual(gate.check(m, "cmux-app-ffi"), [])

    def test_an_unlisted_gpl_crate_is_refused_but_build_and_dev_deps_are_ignored(self):
        m = metadata(
            {"cmux-app-ffi": "GPL-3.0-or-later", "gpl-thing": "GPL-3.0", "cc": "MIT OR Apache-2.0", "proptest": "GPL-3.0"},
            {"cmux-app-ffi": [("gpl-thing", None), ("cc", "build"), ("proptest", "dev")]},
        )
        problems = gate.check(m, "cmux-app-ffi")
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("gpl-thing", problems[0])

    def test_license_expressions(self):
        self.assertTrue(gate.license_allowed("MIT OR Apache-2.0"))
        self.assertTrue(gate.license_allowed("Apache-2.0 WITH LLVM-exception"))
        self.assertTrue(gate.license_allowed("(MIT OR Apache-2.0) AND Unicode-3.0"))
        self.assertTrue(gate.license_allowed("MIT/Apache-2.0"))
        self.assertFalse(gate.license_allowed("GPL-3.0-or-later"))
        self.assertFalse(gate.license_allowed("MIT AND GPL-2.0"))
        self.assertFalse(gate.license_allowed(None))

    def test_first_party_gpl_crates_are_named_exactly(self):
        self.assertEqual(
            sorted(gate.FIRST_PARTY_GPL),
            sorted(
                [
                    "cmux-rd-ffi",
                    "cmux-app-ffi",
                    "cmux-rd-core",
                    "cmux-rd-proto",
                    "cmux-layout-reducer",
                    "cmux-layout-reducer-ffi",
                    # 83755ce18d22 (cmux-focus-core over the app FFI) named these three in the gate.
                    "cmux-focus-core",
                    "cmux-imessage",
                    "cmux-tasks-core",
                    # The bookmark reducer the app links for its optimistic view (V-11).
                    "cmux-bookmarks-core",
                    # The Cloud start's harness login decision (cmux-cloud-start-core).
                    "cmux-cloud-start-core",
                    # Which hidden browser tabs freeze, are discarded or are kept (cmux-tab-discard).
                    "cmux-tab-discard",
                    # The browser pane's link placement and window rules (cmux-browser-rules).
                    "cmux-browser-rules",
                    # The closed tabs feed rules (cmux-app-closed-tabs).
                    "cmux-app-closed-tabs",
                    # The new workspace rules (cmux-app-workspace-creation).
                    "cmux-app-workspace-creation",
                    # NEXT Cloud's configuration rules (cmux-cloud-config).
                    "cmux-cloud-config",
                    # The launch's Cloud environment read, through cmux-daemon-launch-core (CMUX-571).
                    "cmux-cloud-environment",
                    # The dev build space header rule, through cmux-cloud-environment.
                    "cmux-build-space",
                    # Which imported Chrome cookie domains changed (cmux-cookie-sync).
                    "cmux-cookie-sync",
                    # A browser profile root's on-disk lifecycle: lock, stamp, plan, snapshots (cmux-browser-profile).
                    "cmux-browser-profile",
                    # The key style and keyboard layout matcher (cmux-keymap, schemas/keymap).
                    "cmux-keymap",
                    # The control connection rules (cmux-daemon-conn-core).
                    "cmux-daemon-conn-core",
                    # The daemon launch rules and the install-key proof they use (cmux-daemon-launch-core).
                    "cmux-daemon-launch-core",
                    # The staged-update pre-warm record (cmux-update-prewarm-core).
                    "cmux-update-prewarm-core",
                    # The app health model (cmux-health-core).
                    "cmux-health-core",
                    # A bare launch's held message box: held sends, the draft hand-off, the quit save (cmux-launch-draft).
                    "cmux-launch-draft",
                    # Each window's last frame for the launch's first frame (cmux-launch-image).
                    "cmux-launch-image",
                    # When a hover card's live pane thumbnail is captured again (cmux-pane-pictures).
                    "cmux-pane-pictures",
                    # The design system's rules (cmux-design-core).
                    "cmux-design-core",
                    # The agent chat transcript's markdown parser (cmux-chat-markdown).
                    "cmux-chat-markdown",
                    # The remote chat wire (cmux-acpmux-remote-wire).
                    "cmux-acpmux-remote-wire",
                    # The screen stream's protocol and policy (cmux-screen-stream).
                    "cmux-screen-stream",
                    "cmux-local-auth",
                    "cmux-palette-ranker",
                    "cmux-remote-browser",
                    # The Screenshots pane's rules (cmux-screenshots).
                    "cmux-screenshots",
                    # The app's daemon client: the cmux SDK and its C ABI.
                    "cmux-sdk",
                    "cmux-sdk-ffi",
                    # The leftover Chromium code-sign clone sweep (cmux-sign-clone-sweep).
                    "cmux-sign-clone-sweep",
                    # Predictive local echo for remote terminals (cmux-terminal-prediction).
                    "cmux-terminal-prediction",
                    # The browser's address bar resolver, BrowserURLResolver step A (cmux-url-input, #57119).
                    "cmux-url-input",
                    # The window handlers' rules (cmux-window-rules).
                    "cmux-window-rules",
                ]
            ),
        )

    def test_the_remote_browser_is_checked_by_default(self):
        self.assertIn("cmux-remote-browser", [root for _, root in gate.DEFAULT_ROOTS])
        self.assertIn("cmux-app-ffi", [root for _, root in gate.DEFAULT_ROOTS])


if __name__ == "__main__":
    unittest.main()
