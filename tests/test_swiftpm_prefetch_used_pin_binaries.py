#!/usr/bin/env python3
"""Remote pin binary prefetch must only fetch binary targets reachable from referenced products.

Multi-variant binary packages such as sentry-cocoa declare 7+ `.binaryTarget`
archives (e.g. Sentry, Sentry-Dynamic, Sentry-Dynamic-WithARM64e,
Sentry-WithoutUIKitOrAppKit*, SentryObjC-*) in one Package.swift even when the
package graph only imports Sentry / Sentry-Dynamic. Prefetching unused variants
bloats the artifact store LRU and causes unnecessary download stalls.
"""
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))
import swiftpm_prefetch_binary_artifacts as prefetch  # by name (tests/test_script_module_loads.py)


def _cs(digit: str) -> str:
    return digit * 64


class SwiftpmPrefetchUsedPinBinariesTest(unittest.TestCase):
    def _make_sentry_pin_dump(self) -> dict:
        return {
            "name": "Sentry",
            "products": [
                {"name": "Sentry", "targets": ["SentryWrapper"]},
                {"name": "Sentry-Dynamic", "targets": ["Sentry-Dynamic"]},
                {"name": "Sentry-Dynamic-WithARM64e", "targets": ["Sentry-Dynamic-WithARM64e"]},
                {"name": "Sentry-WithoutUIKitOrAppKit", "targets": ["Sentry-WithoutUIKitOrAppKit"]},
                {"name": "SentryObjC-Static", "targets": ["SentryObjC-Static"]},
            ],
            "targets": [
                {"name": "SentryWrapper", "type": "regular", "dependencies": [{"target": ["Sentry", None]}]},
                {"name": "Sentry", "type": "binary", "url": "https://example.invalid/Sentry.xcframework.zip", "checksum": _cs("1")},
                {"name": "Sentry-Dynamic", "type": "binary", "url": "https://example.invalid/Sentry-Dynamic.xcframework.zip", "checksum": _cs("2")},
                {"name": "Sentry-Dynamic-WithARM64e", "type": "binary", "url": "https://example.invalid/Sentry-Dynamic-WithARM64e.xcframework.zip", "checksum": _cs("3")},
                {"name": "Sentry-WithoutUIKitOrAppKit", "type": "binary", "url": "https://example.invalid/Sentry-WithoutUIKitOrAppKit.xcframework.zip", "checksum": _cs("4")},
                {"name": "SentryObjC-Static", "type": "binary", "url": "https://example.invalid/SentryObjC-Static.xcframework.zip", "checksum": _cs("5")},
            ],
        }

    def _write_resolved(self, pkg: Path, pins: list[tuple[str, str]]) -> None:
        (pkg / "Package.resolved").write_text(json.dumps({
            "version": 2,
            "pins": [
                {"identity": prefetch._pin_identity(loc), "kind": "remoteSourceControl", "location": loc, "state": {"revision": rev}}
                for loc, rev in pins
            ],
        }))

    def test_filters_unused_sentry_variants_while_keeping_referenced_products(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "App"
            shared = root / "Shared"
            store = root / "store"
            app.mkdir()
            shared.mkdir()
            sentry_loc = "https://github.com/getsentry/sentry-cocoa.git"
            sentry_rev = "a" * 40
            self._write_resolved(app, [(sentry_loc, sentry_rev)])

            app_dump = {
                "dependencies": [
                    {"fileSystem": [{"path": str(shared)}]},
                    {"sourceControl": [{"identity": "sentry-cocoa", "location": {"remote": [{"urlString": sentry_loc}]}}]},
                ],
                "targets": [
                    {
                        "name": "AppTarget",
                        "type": "regular",
                        "dependencies": [
                            {"product": ["Sentry-Dynamic", "sentry-cocoa", None, None]},
                        ],
                    },
                    {
                        "name": "LocalFFI",
                        "type": "binary",
                        "url": "https://example.invalid/CCmuxAppFFI.xcframework.zip",
                        "checksum": _cs("f"),
                    },
                ],
            }
            shared_dump = {
                "dependencies": [
                    {"sourceControl": [{"identity": "sentry-cocoa", "location": {"remote": [{"urlString": sentry_loc}]}}]},
                ],
                "targets": [
                    {
                        "name": "SharedTelemetry",
                        "type": "regular",
                        "dependencies": [
                            {"product": ["Sentry", "sentry-cocoa", None, {"platformNames": ["ios"]}]},
                            {"product": ["Sentry-Dynamic", "sentry-cocoa", None, {"platformNames": ["macos"]}]},
                        ],
                    }
                ],
            }
            sentry_dump = self._make_sentry_pin_dump()

            def fake_dump(path: Path, swift: str = "swift", env=None):
                p = Path(path).resolve()
                if p == app.resolve():
                    return app_dump
                if p == shared.resolve():
                    return shared_dump
                return sentry_dump

            with mock.patch.object(prefetch, "dump_package", side_effect=fake_dump),                     mock.patch.object(prefetch, "pin_manifests", return_value=None):
                got = prefetch.graph_artifacts(app, store)

            urls = {url for url, _ in got}
            self.assertEqual(urls, {
                "https://example.invalid/CCmuxAppFFI.xcframework.zip",
                "https://example.invalid/Sentry.xcframework.zip",
                "https://example.invalid/Sentry-Dynamic.xcframework.zip",
            })
            # Single-product macOS-only package reuses the exact same pin cache entry and gets only Sentry-Dynamic.
            app_only_dump = dict(app_dump, dependencies=[
                {"sourceControl": [{"identity": "sentry-cocoa", "location": {"remote": [{"urlString": sentry_loc}]}}]},
            ])
            with mock.patch.object(prefetch, "dump_package", side_effect=lambda p, *a, **k: app_only_dump if Path(p).resolve() == app.resolve() else (_ for _ in ()).throw(AssertionError("pin cache must be reused"))),                     mock.patch.object(prefetch, "pin_manifests", side_effect=AssertionError("pin cache must be reused")):
                got_only = prefetch.graph_artifacts(app, store)
            self.assertEqual({url for url, _ in got_only}, {
                "https://example.invalid/CCmuxAppFFI.xcframework.zip",
                "https://example.invalid/Sentry-Dynamic.xcframework.zip",
            })

    def test_transitive_remote_pin_product_and_byname_are_preserved(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "App"
            store = root / "store"
            app.mkdir()
            sentry_loc = "https://github.com/getsentry/sentry-cocoa.git"
            wrapper_loc = "https://github.com/example/telemetry-wrapper.git"
            self._write_resolved(app, [(sentry_loc, "a" * 40), (wrapper_loc, "b" * 40)])

            app_dump = {
                "dependencies": [],
                "targets": [{"name": "App", "type": "regular", "dependencies": [{"byName": ["WrapperLib", None]}]}],
            }
            wrapper_dump = {
                "products": [{"name": "WrapperLib", "targets": ["WrapperLib"]}],
                "targets": [{
                    "name": "WrapperLib",
                    "type": "regular",
                    "dependencies": [{"product": ["Sentry-Dynamic", "sentry-cocoa", None, None]}],
                }],
            }
            sentry_dump = self._make_sentry_pin_dump()

            def fake_pin_manifests(loc: str, rev: str, into: Path) -> None:
                (into / "loc.txt").write_text(loc)

            def fake_dump(path: Path, swift: str = "swift", env=None):
                loc_file = Path(path) / "loc.txt"
                if loc_file.is_file():
                    return sentry_dump if "sentry" in loc_file.read_text() else wrapper_dump
                return app_dump

            with mock.patch.object(prefetch, "dump_package", side_effect=fake_dump),                     mock.patch.object(prefetch, "pin_manifests", side_effect=fake_pin_manifests):
                got = prefetch.graph_artifacts(app, store)

            self.assertEqual({url for url, _ in got}, {"https://example.invalid/Sentry-Dynamic.xcframework.zip"})

    def test_unknown_product_or_opaque_dep_falls_back_to_all_pin_binaries(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "App"
            store = root / "store"
            app.mkdir()
            sentry_loc = "https://github.com/getsentry/sentry-cocoa.git"
            self._write_resolved(app, [(sentry_loc, "a" * 40)])
            sentry_dump = self._make_sentry_pin_dump()

            # Case 1: requested product not in pin's product map -> conservative fallback to all 5 zips
            unknown_prod_dump = {
                "dependencies": [],
                "targets": [{"name": "App", "type": "regular", "dependencies": [{"product": ["NonExistent", "sentry-cocoa", None, None]}]}],
            }
            with mock.patch.object(prefetch, "dump_package", side_effect=lambda p, *a, **k: unknown_prod_dump if Path(p).resolve() == app.resolve() else sentry_dump),                     mock.patch.object(prefetch, "pin_manifests", return_value=None):
                got = prefetch.graph_artifacts(app, store)
            self.assertEqual(len(got), 5)

            # Case 2: opaque dependency shape -> conservative fallback to all 5 zips
            opaque_dump = {
                "dependencies": [],
                "targets": [{"name": "App", "type": "regular", "dependencies": [{"product": ["Sentry-Dynamic", "sentry-cocoa", None, None]}, {"futureKind": "x"}]}],
            }
            with mock.patch.object(prefetch, "dump_package", side_effect=lambda p, *a, **k: opaque_dump if Path(p).resolve() == app.resolve() else sentry_dump),                     mock.patch.object(prefetch, "pin_manifests", return_value=None):
                got_opaque = prefetch.graph_artifacts(app, store)
            self.assertEqual(len(got_opaque), 5)

    def test_platform_conditional_dependencies_filtered_by_root_platforms(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "App"
            shared = root / "Shared"
            store = root / "store"
            app.mkdir()
            shared.mkdir()
            sentry_loc = "https://github.com/getsentry/sentry-cocoa.git"
            self._write_resolved(app, [(sentry_loc, "a" * 40)])

            shared_dump = {
                "platforms": [
                    {"platformName": "ios", "version": "17.0"},
                    {"platformName": "macos", "version": "14.0"},
                ],
                "dependencies": [
                    {"sourceControl": [{"identity": "sentry-cocoa", "location": {"remote": [{"urlString": sentry_loc}]}}]},
                ],
                "targets": [
                    {
                        "name": "CmuxSentryReporting",
                        "type": "regular",
                        "dependencies": [
                            {"product": ["Sentry", "sentry-cocoa", None, {"platformNames": ["ios"]}]},
                            {"product": ["Sentry-Dynamic", "sentry-cocoa", None, {"platformNames": ["macos"]}]},
                        ],
                    }
                ],
            }
            sentry_dump = self._make_sentry_pin_dump()

            def run_for_platforms(root_platforms, env=None):
                app_dump = {
                    "dependencies": [
                        {"fileSystem": [{"path": str(shared)}]},
                        {"sourceControl": [{"identity": "sentry-cocoa", "location": {"remote": [{"urlString": sentry_loc}]}}]},
                    ],
                    "targets": [
                        {
                            "name": "AppTarget",
                            "type": "regular",
                            "dependencies": [
                                {"product": ["CmuxSentryReporting", "CmuxSentryTelemetry", None, None]},
                            ],
                        }
                    ],
                }
                if root_platforms is not None:
                    app_dump["platforms"] = root_platforms

                def fake_dump(path: Path, swift: str = "swift", env=None):
                    p = Path(path).resolve()
                    if p == app.resolve():
                        return app_dump
                    if p == shared.resolve():
                        return shared_dump
                    return sentry_dump

                with mock.patch.object(prefetch, "dump_package", side_effect=fake_dump), \
                        mock.patch.object(prefetch, "pin_manifests", return_value=None):
                    return {url for url, _ in prefetch.graph_artifacts(app, store, env=env)}

            # macOS-only root (CmuxNext): drops iOS-only Sentry.xcframework.zip, keeps Sentry-Dynamic.
            self.assertEqual(
                run_for_platforms([{"platformName": "macos", "version": "14.0"}]),
                {"https://example.invalid/Sentry-Dynamic.xcframework.zip"},
            )
            # iOS-only root: drops macOS-only Sentry-Dynamic.xcframework.zip, keeps Sentry.
            self.assertEqual(
                run_for_platforms([{"platformName": "ios", "version": "17.0"}]),
                {"https://example.invalid/Sentry.xcframework.zip"},
            )
            # Multi-platform root (CmuxMobileKit: iOS + macOS): keeps both.
            self.assertEqual(
                run_for_platforms([
                    {"platformName": "ios", "version": "18.0"},
                    {"platformName": "macos", "version": "15.0"},
                ]),
                {
                    "https://example.invalid/Sentry.xcframework.zip",
                    "https://example.invalid/Sentry-Dynamic.xcframework.zip",
                },
            )
            # Linux build (CMUX_SWIFTPM_TARGET_LINUX=1): drops both Apple-only Sentry archives.
            self.assertEqual(
                run_for_platforms([{"platformName": "macos", "version": "14.0"}], env={"CMUX_SWIFTPM_TARGET_LINUX": "1"}),
                set(),
            )
            # Missing platforms declaration: conservative fallback keeps both.
            self.assertEqual(
                run_for_platforms(None),
                {
                    "https://example.invalid/Sentry.xcframework.zip",
                    "https://example.invalid/Sentry-Dynamic.xcframework.zip",
                },
            )


if __name__ == "__main__":
    unittest.main()
