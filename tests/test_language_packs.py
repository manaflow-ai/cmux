#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/language-packs.py bundle selection and pack splitting."""
from __future__ import annotations

import io
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/language-packs.py"


def make_bundle(resources: Path, name: str, langs: tuple[str, ...]) -> Path:
    bundle = resources / name
    (bundle / "Contents" / "Resources").mkdir(parents=True)
    with (bundle / "Contents" / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleIdentifier": f"test.{name}"}, f)
    for lang in langs:
        lproj = bundle / "Contents" / "Resources" / f"{lang}.lproj"
        lproj.mkdir(parents=True)
        (lproj / "Localizable.strings").write_text(f"\"hello\" = \"{name}:{lang}\";\n", encoding="utf-8")
    return bundle


def make_app(root: Path) -> Path:
    app = root / "cmux.app"
    resources = app / "Contents" / "Resources"
    resources.mkdir(parents=True)
    with (app / "Contents" / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleLocalizations": ["en", "de", "ja"]}, f)
    for name in (
        "CmuxNext_CmuxNextSettings.bundle",
        "CmuxMessagesLab_MessagesLabHome.bundle",
        "CmuxMessagesLab_MessagesLabSidebar.bundle",
        "CmuxHomeRender_CmuxHomeRender.bundle",
        "CmuxSpinner_CmuxSpinner.bundle",
        "swift-crypto_Crypto.bundle",
    ):
        make_bundle(resources, name, ("en", "de", "ja"))
    return app


class LanguagePacksTests(unittest.TestCase):
    def test_split_includes_cmux_next_messages_lab_and_home_render_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = make_app(tmp)
            out = tmp / "out"
            r = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app), str(out),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)

            res = app / "Contents" / "Resources"
            split_bundles = (
                "CmuxNext_CmuxNextSettings.bundle",
                "CmuxMessagesLab_MessagesLabHome.bundle",
                "CmuxHomeRender_CmuxHomeRender.bundle",
            )
            untouched_bundles = (
                "CmuxMessagesLab_MessagesLabSidebar.bundle",
                "CmuxSpinner_CmuxSpinner.bundle",
                "swift-crypto_Crypto.bundle",
            )
            for name in split_bundles:
                self.assertTrue((res / name / "Contents/Resources/en.lproj").is_dir(), name)
                self.assertFalse((res / name / "Contents/Resources/de.lproj").exists(), name)
                self.assertFalse((res / name / "Contents/Resources/ja.lproj").exists(), name)
            for name in untouched_bundles:
                for lang in ("en", "de", "ja"):
                    self.assertTrue((res / name / f"Contents/Resources/{lang}.lproj").is_dir(), f"{name}/{lang}")

            pin = json.loads((res / "language-packs.json").read_text(encoding="utf-8"))
            self.assertEqual(sorted(pin["packs"]), ["de", "ja"])
            for lang in ("de", "ja"):
                stage_lang = out / "stage" / lang
                for name in split_bundles:
                    self.assertTrue((stage_lang / name / f"Contents/Resources/{lang}.lproj/Localizable.strings").is_file())
                    self.assertTrue((stage_lang / name / "Contents/Info.plist").is_file())
                for name in untouched_bundles:
                    self.assertFalse((stage_lang / name).exists())


    def test_split_unpacks_deflated_web_locales_and_pane_locales(self) -> None:
        def deflate_raw(text: str) -> bytes:
            packer = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
            data = text.encode("utf-8")
            return packer.compress(data) + packer.flush()

        def read_tar_zst(archive: Path) -> dict[str, bytes]:
            zstd = shutil.which("zstd") or next(
                (c for c in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd") if Path(c).is_file()), None
            )
            if zstd:
                raw_tar = subprocess.check_output([zstd, "-d", "-q", "-c", str(archive)])
            else:
                from compression import zstd as py_zstd
                raw_tar = py_zstd.decompress(archive.read_bytes())
            members: dict[str, bytes] = {}
            with tarfile.open(fileobj=io.BytesIO(raw_tar), mode="r:*") as tar:
                for member in tar.getmembers():
                    if member.isfile():
                        extracted = tar.extractfile(member)
                        assert extracted is not None
                        members[member.name] = extracted.read()
            return members

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = make_app(tmp)
            res = app / "Contents" / "Resources"
            agent_bundle = make_bundle(res, "CmuxNext_CmuxNextAgentPane.bundle", ("en", "de", "ja"))
            pages_bundle = make_bundle(res, "CmuxNext_CmuxNextPages.bundle", ("en", "de", "ja"))

            agent_locales = agent_bundle / "Contents/Resources/agent-pane/locales"
            agent_locales.mkdir(parents=True)
            (agent_locales / "loader.js").write_text("/* loader */\n", encoding="utf-8")
            for lang in ("en", "de", "ja"):
                (agent_locales / f"{lang}.js.deflate").write_bytes(deflate_raw(f'window.__pane = "{lang}";\n'))

            home_locales = pages_bundle / "Contents/Resources/pages/home-channels/locales"
            home_pane_locales = pages_bundle / "Contents/Resources/pages/home-channels/pane-locales"
            home_locales.mkdir(parents=True)
            home_pane_locales.mkdir(parents=True)
            for lang in ("en", "de", "ja"):
                (home_locales / f"{lang}.js.deflate").write_bytes(deflate_raw(f'window.__home = "{lang}";\n'))
                (home_pane_locales / f"{lang}.js.deflate").write_bytes(deflate_raw(f'window.__homePane = "{lang}";\n'))

            # Uncompressed locale file continues to split too.
            settings_locales = pages_bundle / "Contents/Resources/pages/settings/locales"
            settings_locales.mkdir(parents=True)
            for lang in ("en", "de", "ja"):
                (settings_locales / f"{lang}.js").write_text(f'window.__settings = "{lang}";\n', encoding="utf-8")

            out = tmp / "out"
            r = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app), str(out),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)

            # English and loader stay in the app; non-English .js and .js.deflate are removed.
            self.assertTrue((agent_locales / "loader.js").is_file())
            self.assertTrue((agent_locales / "en.js.deflate").is_file())
            self.assertTrue((home_locales / "en.js.deflate").is_file())
            self.assertTrue((home_pane_locales / "en.js.deflate").is_file())
            self.assertTrue((settings_locales / "en.js").is_file())
            for lang in ("de", "ja"):
                self.assertFalse((agent_locales / f"{lang}.js.deflate").exists())
                self.assertFalse((home_locales / f"{lang}.js.deflate").exists())
                self.assertFalse((home_pane_locales / f"{lang}.js.deflate").exists())
                self.assertFalse((settings_locales / f"{lang}.js").exists())

                # Both stage and .tar.zst carry inflated <lang>.js (no .deflate suffix).
                expected = {
                    f"CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/locales/{lang}.js":
                        f'window.__pane = "{lang}";\n'.encode("utf-8"),
                    f"CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/home-channels/locales/{lang}.js":
                        f'window.__home = "{lang}";\n'.encode("utf-8"),
                    f"CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/home-channels/pane-locales/{lang}.js":
                        f'window.__homePane = "{lang}";\n'.encode("utf-8"),
                    f"CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/settings/locales/{lang}.js":
                        f'window.__settings = "{lang}";\n'.encode("utf-8"),
                }
                members = read_tar_zst(out / f"{lang}.tar.zst")
                for rel, body in expected.items():
                    self.assertEqual(members.get(rel), body, rel)
                    self.assertNotIn(rel + ".deflate", members)
                    self.assertEqual((out / "stage" / lang / rel).read_bytes(), body, rel)

    def test_split_rejects_corrupt_deflated_web_locale_without_mutating_app(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = make_app(tmp)
            res = app / "Contents" / "Resources"
            pages_bundle = make_bundle(res, "CmuxNext_CmuxNextPages.bundle", ("en", "de"))
            locales = pages_bundle / "Contents/Resources/pages/settings/locales"
            locales.mkdir(parents=True)
            corrupt = locales / "de.js.deflate"
            corrupt.write_bytes(b"\xff\xff\xff\xff")

            out = tmp / "out"
            r = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app), str(out),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("invalid raw-deflate web locale", r.stderr)
            self.assertTrue(corrupt.is_file())


    def test_zstd_cache_warm_hit_is_byte_identical_invalidates_on_change_and_self_heals(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            cache = tmp / "zstd-cache"
            env = {**os.environ, "CMUX_LANGUAGE_PACKS_CACHE": str(cache)}

            # 1. Cold run populates cache
            app1 = make_app(tmp / "r1")
            out1 = tmp / "out1"
            r1 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app1), str(out1),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn("zstd cache 0/2 hits", r1.stdout)
            entries = sorted(cache.rglob("*.tar.zst"))
            self.assertEqual(len(entries), 2)

            # 2. Warm run hits 2/2 and produces bit-for-bit identical packs & pin
            app2 = make_app(tmp / "r2")
            out2 = tmp / "out2"
            r2 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app2), str(out2),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("zstd cache 2/2 hits", r2.stdout)
            self.assertEqual((out1 / "language-packs.json").read_bytes(), (out2 / "language-packs.json").read_bytes())
            for lang in ("de", "ja"):
                self.assertEqual((out1 / f"{lang}.tar.zst").read_bytes(), (out2 / f"{lang}.tar.zst").read_bytes())

            # 3. 1-byte change in de invalidates ONLY de (1/2 hits); ja stays cached and bit-identical
            app3 = make_app(tmp / "r3")
            de_strings = (
                app3 / "Contents/Resources/CmuxNext_CmuxNextSettings.bundle/Contents/Resources/de.lproj/Localizable.strings"
            )
            de_strings.write_text(de_strings.read_text(encoding="utf-8") + '"extra" = "1";\n', encoding="utf-8")
            out3 = tmp / "out3"
            r3 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app3), str(out3),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertIn("zstd cache 1/2 hits", r3.stdout)
            self.assertEqual((out1 / "ja.tar.zst").read_bytes(), (out3 / "ja.tar.zst").read_bytes())
            self.assertNotEqual((out1 / "de.tar.zst").read_bytes(), (out3 / "de.tar.zst").read_bytes())

            # 4. Corrupt cache entry (bad zstd magic) self-heals cleanly
            for e in cache.rglob("*.tar.zst"):
                e.write_bytes(b"corrupt")
            app4 = make_app(tmp / "r4")
            out4 = tmp / "out4"
            r4 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app4), str(out4),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r4.returncode, 0, r4.stderr)
            self.assertIn("zstd cache 0/2 hits", r4.stdout)
            for lang in ("de", "ja"):
                self.assertEqual((out1 / f"{lang}.tar.zst").read_bytes(), (out4 / f"{lang}.tar.zst").read_bytes())

            # 5. CMUX_LANGUAGE_PACKS_CACHE=0 disables cache cleanly
            app5 = make_app(tmp / "r5")
            out5 = tmp / "out5"
            r5 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app5), str(out5),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                env={**os.environ, "CMUX_LANGUAGE_PACKS_CACHE": "0"},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r5.returncode, 0, r5.stderr)
            self.assertNotIn("zstd cache", r5.stdout)
            for lang in ("de", "ja"):
                self.assertEqual((out1 / f"{lang}.tar.zst").read_bytes(), (out5 / f"{lang}.tar.zst").read_bytes())

    def test_sign_cmux_bundle_overlaps_language_packs_and_tool_packs_before_wait(self) -> None:
        sign = (ROOT / "scripts/sign-cmux-bundle.sh").read_text(encoding="utf-8")
        helpers_idx = sign.index('sign-cmux-bundle-helpers.sh"')
        tp_idx = sign.index('tool-packs.py" split')
        lp_idx = sign.index('cmux_codesign_parallel_run "language-packs"')
        wait_idx = sign.index("cmux_codesign_parallel_wait")
        mv_idx = sign.index('mv "$tool_packs_stage" "$tool_packs_dest"')
        self.assertLess(helpers_idx, tp_idx, "tool-packs must run after sign-cmux-bundle-helpers.sh signs the helpers")
        self.assertLess(tp_idx, wait_idx, "tool-packs should overlap with CEF/framework signing before parallel_wait")
        self.assertLess(lp_idx, wait_idx, "language-packs should overlap with inner signing before parallel_wait")
        self.assertGreater(mv_idx, wait_idx, "tool-packs output must move under language-packs out only after wait")

    def test_sign_cmux_bundle_tool_packs_stage_runs_under_set_u_and_cleans_up(self) -> None:
        """Regression for #90858: CMUX_NEXT_TOOL_PACKS=1 must not hit WORK_DIR unbound variable,
        must stage + move into CMUX_NEXT_LANGUAGE_PACKS_OUT/tools, and must clean up on success and failure."""
        if not shutil.which("zstd"):
            self.skipTest("needs zstd CLI")

        with tempfile.TemporaryDirectory(prefix="sign-tool-packs-test-") as td:
            root = Path(td)
            scripts = root / "scripts"
            (scripts / "cmux-next").mkdir(parents=True)
            for rel in (
                "scripts/sign-cmux-bundle.sh",
                "scripts/codesign-parallel.sh",
                "scripts/reconcile-entitlements-with-profile.py",
                "scripts/cmux-next/tool-packs.py",
                "scripts/cmux-next/language-packs.py",
            ):
                dst = root / rel
                shutil.copy2(ROOT / rel, dst)

            # Minimal stubs for inner signing tools; codesign-retry.sh exits with sentinel 42 at step 5
            # (main bundle seal) so steps 0-4c execute completely on both Linux and macOS without signing certs.
            for rel, body in (
                ("scripts/cmux-next/bundle-screen-sharing-helper.sh", "#!/usr/bin/env bash\nexit 0\n"),
                ("scripts/sign-cmux-bundle-helpers.sh",
                 "#!/usr/bin/env bash\n[[ \"${FAIL_HELPERS:-}\" != 1 ]] || exit 19\nexit 0\n"),
                ("scripts/sign-cmux-tui-ssh-payloads.sh", "#!/usr/bin/env bash\nexit 0\n"),
                ("scripts/codesign-retry.sh", "#!/usr/bin/env bash\nexit 42\n"),
            ):
                p = root / rel
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)

            app_ent = root / "app.entitlements"
            app_ent.write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
                '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
                '<plist version="1.0"><dict></dict></plist>\n',
                encoding="utf-8",
            )
            helper_ent = root / "helper.entitlements"
            helper_ent.write_text(app_ent.read_text(encoding="utf-8"), encoding="utf-8")

            def make_sign_app(name: str) -> Path:
                app = root / name / "cmux NIGHTLY.app"
                b = app / "Contents" / "Resources" / "bin"
                b.mkdir(parents=True)
                (b / "cmux").write_bytes(b"multicall")
                (b / "cmux").chmod(0o755)
                (b / "cmux-mobile-host").write_bytes(b"\xcf\xfa\xed\xfe mobile host payload " * 64)
                (b / "cmux-mobile-host").chmod(0o755)
                return app

            # 1. Both parallel (jobs=4) and serial (jobs=1) stage, move into OUT/tools, and leave no temp dirs.
            for jobs in ("4", "1"):
                app = make_sign_app(f"ok-j{jobs}")
                out = root / f"packs-out-j{jobs}"
                scratch_tmp = root / f"tmp-j{jobs}"
                scratch_tmp.mkdir()
                env = {
                    **os.environ,
                    "TMPDIR": str(scratch_tmp),
                    "CMUX_HELPER_ENTITLEMENTS": str(helper_ent),
                    "CMUX_SIGNING_KEYCHAIN_TOOL": "/usr/bin/true",
                    "CMUX_CODESIGN_JOBS": jobs,
                    "CMUX_NEXT_TOOL_PACKS": "1",
                    "CMUX_NEXT_TOOL_PACKS_TOOLS": "cmux-mobile-host",
                    "CMUX_NEXT_LANGUAGE_PACKS_OUT": str(out),
                    "CMUX_TOOL_PACKS_CACHE": "0",
                }
                res = subprocess.run(
                    ["bash", str(scripts / "sign-cmux-bundle.sh"), str(app), str(app_ent), "-"],
                    env=env, capture_output=True, text=True, check=False,
                )
                self.assertEqual(res.returncode, 42, f"jobs={jobs} stdout={res.stdout}\nstderr={res.stderr}")
                self.assertNotIn("unbound variable", res.stderr)
                self.assertTrue((out / "tools" / "tool-packs.json").is_file())
                self.assertTrue((out / "tools" / "cmux-mobile-host.tar.zst").is_file())
                self.assertTrue((app / "Contents" / "Resources" / "tool-packs.json").is_file())
                self.assertTrue((app / "Contents" / "Resources" / "bin" / "cmux-mobile-host").is_symlink())
                self.assertEqual(list(scratch_tmp.iterdir()), [], f"jobs={jobs} leaked temp entries")

            # 2. Failure during inner signing cleans up the tool-packs stage root via EXIT trap.
            fail_app = make_sign_app("fail-helpers")
            fail_out = root / "packs-out-fail"
            fail_tmp = root / "tmp-fail"
            fail_tmp.mkdir()
            res_fail = subprocess.run(
                ["bash", str(scripts / "sign-cmux-bundle.sh"), str(fail_app), str(app_ent), "-"],
                env={
                    **os.environ,
                    "TMPDIR": str(fail_tmp),
                    "CMUX_HELPER_ENTITLEMENTS": str(helper_ent),
                    "CMUX_SIGNING_KEYCHAIN_TOOL": "/usr/bin/true",
                    "CMUX_CODESIGN_JOBS": "4",
                    "CMUX_NEXT_TOOL_PACKS": "1",
                    "CMUX_NEXT_TOOL_PACKS_TOOLS": "cmux-mobile-host",
                    "CMUX_NEXT_LANGUAGE_PACKS_OUT": str(fail_out),
                    "FAIL_HELPERS": "1",
                },
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(res_fail.returncode, 19, f"stdout={res_fail.stdout}\nstderr={res_fail.stderr}")
            self.assertNotIn("unbound variable", res_fail.stderr)
            self.assertEqual(list(fail_tmp.iterdir()), [], "failure path leaked temp entries")

            # 3. Already-split app logs already split and creates no stage dir.
            split_app = root / "ok-j4" / "cmux NIGHTLY.app"
            split_tmp = root / "tmp-already-split"
            split_tmp.mkdir()
            res_split = subprocess.run(
                ["bash", str(scripts / "sign-cmux-bundle.sh"), str(split_app), str(app_ent), "-"],
                env={
                    **os.environ,
                    "TMPDIR": str(split_tmp),
                    "CMUX_HELPER_ENTITLEMENTS": str(helper_ent),
                    "CMUX_SIGNING_KEYCHAIN_TOOL": "/usr/bin/true",
                    "CMUX_CODESIGN_JOBS": "4",
                    "CMUX_NEXT_TOOL_PACKS": "1",
                    "CMUX_NEXT_LANGUAGE_PACKS_OUT": str(root / "packs-out-unused"),
                },
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(res_split.returncode, 42, f"stdout={res_split.stdout}\nstderr={res_split.stderr}")
            self.assertIn("tool packs: already split", res_split.stdout)
            self.assertEqual(list(split_tmp.iterdir()), [], "already-split path leaked temp entries")


if __name__ == "__main__":
    unittest.main()
