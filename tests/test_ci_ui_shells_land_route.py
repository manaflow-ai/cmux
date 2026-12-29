"""A landing head that changes a UI host or the gallery builds them before the merge (cmux#77487).

Leo, 2026-12-09: "you guys absolutely need to be rushing to fix compile breaks man and compile breaking logic needs to
be part of fast-guards absolutely". cmux-next-ui-shells.yml was the only compile of Prototypes/UiLayerHost, and the
router left it to the hourly full tier on every landing head: cmux#77487 changed Sources/UiGallery and no check
compiled it before the merge ("ui shells build" skipped; the merged compile gate reads only Packages/macOS).
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import pr_router  # noqa: E402

NAME = "cmux-next-ui-shells.yml"
SHOOT_SCRIPT = ROOT / "scripts" / "ci" / "ui-shell-shoot.sh"

OLD_MANIFEST = """
let package = Package(
    products: [
        .executable(name: "cmux-ui-layer", targets: ["UiLayerHost"]),
        .executable(name: "cmux-ui-layer-watch", targets: ["UiLayerSourceWatcher"]),
        .executable(name: "cmux-ui-gallery", targets: ["UiGallery"]),
    ],
    targets: [
        .executableTarget(name: "UiLayerHost", dependencies: ["UiShellShootKit"], path: "Sources/UiLayerHost"),
        .executableTarget(name: "UiGallery", dependencies: ["UiShellShootKit"], path: "Sources/UiGallery"),
        .executableTarget(name: "UiLayerSourceWatcher", path: "Sources/UiLayerSourceWatcher"),
    ]
)
"""

NEW_MANIFEST = OLD_MANIFEST.replace(
    '        .executable(name: "cmux-ui-gallery", targets: ["UiGallery"]),\n',
    '        .executable(name: "cmux-ui-gallery", targets: ["UiGallery"]),\n'
    '        .executable(name: "cmux-ui-palette", targets: ["UiPaletteHost"]),\n'
    '        .executable(name: "cmux-ui-terminal", targets: ["UiTerminalHost"]),\n',
).replace(
    '        .executableTarget(name: "UiLayerSourceWatcher", path: "Sources/UiLayerSourceWatcher"),\n',
    '        .executableTarget(name: "UiLayerSourceWatcher", path: "Sources/UiLayerSourceWatcher"),\n'
    '        .executableTarget(name: "UiPaletteHost", dependencies: ["UiShellShootKit"], path: "Sources/UiPaletteHost"),\n'
    '        .executableTarget(name: "UiTerminalHost", dependencies: ["UiShellShootKit"], path: "Sources/UiTerminalHost"),\n',
)


class UiShellsLandRoute(unittest.TestCase):
    def setUp(self) -> None:
        self.callees = pr_router.load_manifest()
        repo = {"full_name": "manaflow-ai/cmux"}
        self.pr = {"draft": False, "head": {"repo": repo}, "base": {"ref": "feat-cmux-next", "repo": repo},
                   "labels": [{"name": "ready-to-land"}]}

    def route(self, path: str) -> tuple[bool, str]:
        event = {"action": "labeled", "label": {"name": "ready-to-land"}, "pull_request": self.pr}
        tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        self.assertTrue(pr_router.head_tier.land_affected(tier))
        start, why = pr_router.route(event, self.callees, [path], decided=tier)
        return NAME in start, why[NAME]

    def test_a_landing_head_that_changes_the_gallery_or_a_host_builds_them(self) -> None:
        for path in ("Prototypes/UiLayerHost/Sources/UiGallery/UiGalleryTour.swift",
                     "Prototypes/UiLayerHost/Package.swift", "scripts/ci/ui-shell-shoot.sh"):
            with self.subTest(path=path):
                starts, why = self.route(path)
                self.assertTrue(starts, why)

    def test_a_cmux_next_source_alone_keeps_its_hourly_build(self) -> None:
        # Every CmuxNext source reaches the hosts; the fast gates and merged compile gate compile those already, and a
        # 20 min fleet build on each of their landings would slow every land.
        starts, why = self.route("Packages/macOS/CmuxNext/Sources/CmuxNext/App.swift")
        self.assertFalse(starts, why)

    def test_land_affected_true_and_globs(self) -> None:
        self.assertTrue(pr_router.land_affected_hit({"land_affected": True}, ["x"]))
        self.assertFalse(pr_router.land_affected_hit({}, ["x"]))
        self.assertTrue(pr_router.land_affected_hit({"land_affected": ["a/**"]}, None))
        self.assertFalse(pr_router.land_affected_hit({"land_affected": ["a/**"]}, ["b/c"]))

    def test_build_all_builds_the_gallery(self) -> None:
        text = (ROOT / "scripts" / "ci" / "ui-shell-shoot.sh").read_text()
        self.assertIn('if [ "$mode" = products ]; then', text)
        self.assertNotIn("products+=(cmux-ui-gallery)", text)

    def run_shoot(
        self,
        manifest: str,
        *args: str,
        emit_products: tuple[str, ...] = (),
        extra_env: dict[str, str] | None = None,
    ) -> tuple[list[str], list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / "scripts" / "ci" / "ui-shell-shoot.sh"
            script.parent.mkdir(parents=True)
            shutil.copy2(SHOOT_SCRIPT, script)
            package = root / "Prototypes" / "UiLayerHost"
            package.mkdir(parents=True)
            (package / "Package.swift").write_text(textwrap.dedent(manifest), encoding="utf-8")

            fake_bin = root / "fake-bin"
            fake_bin.mkdir()
            swift_log = root / "swift.log"
            fake_swift = fake_bin / "swift"
            emit_lines = "".join(
                f'mkdir -p "$FAKE_BIN"; printf "#!/bin/sh\\n" > "$FAKE_BIN/{p}"; chmod +x "$FAKE_BIN/{p}"\n'
                for p in emit_products
            )
            fake_swift.write_text(
                "#!/bin/sh\n"
                'if printf "%s" "$*" | grep -q -- "--show-bin-path"; then\n'
                '  printf "%s\\n" "$FAKE_BIN"\n'
                "else\n"
                '  printf "%s\\n" "$*" >> "$SWIFT_LOG"\n'
                '  if ! printf "%s" "$*" | grep -q -- "--product "; then\n'
                f"{emit_lines}"
                '    :\n'
                '  fi\n'
                "fi\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}:{env['PATH']}"
            env["FAKE_BIN"] = str(root / "fake-products")
            env["SWIFT_LOG"] = str(swift_log)
            if extra_env:
                env.update(extra_env)
            result = subprocess.run(
                [str(script), *args], cwd=root, env=env, text=True, capture_output=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            output = result.stdout.splitlines()
            log = swift_log.read_text(encoding="utf-8").splitlines() if swift_log.exists() else []
            return output, log

    def test_product_discovery_works_with_old_and_new_manifests(self) -> None:
        old, _ = self.run_shoot(OLD_MANIFEST, "--list-products")
        new, _ = self.run_shoot(NEW_MANIFEST, "--list-products")
        self.assertEqual(old, ["cmux-ui-layer", "cmux-ui-gallery"])
        self.assertEqual(new, ["cmux-ui-layer", "cmux-ui-gallery", "cmux-ui-palette", "cmux-ui-terminal"])

    def test_build_all_uses_single_package_build_with_debug_info_none(self) -> None:
        all_prods = ("cmux-ui-layer", "cmux-ui-gallery", "cmux-ui-palette", "cmux-ui-terminal")
        _, builds = self.run_shoot(
            NEW_MANIFEST, "--build-all", emit_products=all_prods, extra_env={"CMUX_CI_CPU_BUDGET": "6"}
        )
        self.assertEqual(len(builds), 1, f"expected 1 package build, got {builds}")
        self.assertNotIn("--product", builds[0])
        self.assertIn("-debug-info-format none", builds[0])
        self.assertIn("--jobs 6", builds[0])

    def test_build_all_falls_back_only_for_missing_products(self) -> None:
        _, builds = self.run_shoot(
            NEW_MANIFEST, "--build-all", emit_products=("cmux-ui-layer", "cmux-ui-gallery", "cmux-ui-palette")
        )
        self.assertEqual(len(builds), 2, f"expected 1 package build + 1 missing-product fallback, got {builds}")
        self.assertNotIn("--product", builds[0])
        self.assertTrue(builds[1].endswith("--product cmux-ui-terminal"), builds[1])

    def test_build_all_legacy_per_product_opt_out_builds_each_product_once(self) -> None:
        _, builds = self.run_shoot(
            NEW_MANIFEST, "--build-all", extra_env={"CMUX_UI_SHOOT_SINGLE_BUILD": "0"}
        )
        self.assertEqual(
            [line.rsplit("--product ", 1)[1] for line in builds],
            ["cmux-ui-layer", "cmux-ui-gallery", "cmux-ui-palette", "cmux-ui-terminal"],
        )


if __name__ == "__main__":
    unittest.main()
