#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/cef-pak-smoke.py, cef-pak-smoke-step.sh, and CI step routing."""
from __future__ import annotations

import importlib.util
import json
import os
import plistlib
import re
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SMOKE_SCRIPT = ROOT / "scripts/cmux-next/cef-pak-smoke.py"
STEP_SCRIPT = ROOT / "scripts/cmux-next/cef-pak-smoke-step.sh"

_spec = importlib.util.spec_from_file_location("cef_pak_smoke", SMOKE_SCRIPT)
smoke = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(smoke)


class FakeProcess:
    def __init__(self, exit_on_poll: int | None = None, poll_trigger_after: int = 0, term_rc: int = 0) -> None:
        self.exit_on_poll = exit_on_poll
        self.poll_trigger_after = poll_trigger_after
        self.term_rc = term_rc
        self.polls = 0
        self.terminated = False
        self.killed = False
        self._rc: int | None = None

    def poll(self) -> int | None:
        self.polls += 1
        if self._rc is not None:
            return self._rc
        if self.exit_on_poll is not None and self.polls >= self.poll_trigger_after:
            self._rc = self.exit_on_poll
            return self._rc
        return None

    def terminate(self) -> None:
        self.terminated = True
        if self._rc is None:
            self._rc = self.term_rc

    def kill(self) -> None:
        self.killed = True
        if self._rc is None:
            self._rc = -int(signal.SIGKILL)

    def wait(self, timeout: float | None = None) -> int:
        if self._rc is None:
            self._rc = self.term_rc
        return self._rc


def _make_fake_app(tmp: Path, bundle_id: str = "com.cmuxterm.app.debug.smoke") -> Path:
    app = tmp / "cmux DEV smoke.app"
    macos = app / "Contents" / "MacOS"
    cli_dir = app / "Contents" / "Resources" / "bin"
    macos.mkdir(parents=True)
    cli_dir.mkdir(parents=True)
    with (app / "Contents" / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleIdentifier": bundle_id, "CFBundleExecutable": "cmux"}, f)
    binary = macos / "cmux"
    binary.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    binary.chmod(0o755)
    cli = cli_dir / "cmux"
    cli.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    cli.chmod(0o755)
    return app


class FixtureServerTest(unittest.TestCase):
    def test_serves_article_product_jsonld_healthz_and_404(self) -> None:
        with smoke.FixtureServer() as server:
            self.assertTrue(server.base_url.startswith("http://127.0.0.1:"))

            # Long <article> fixture for ReadAnythingOmniboxController -> IDR_WEB_DISTILLER_TRIGGERING_JS.
            with urllib.request.urlopen(server.base_url + "/article.html", timeout=5) as resp:
                self.assertEqual(resp.status, 200)
                self.assertIn("text/html", resp.headers.get("Content-Type", ""))
                article_html = resp.read().decode("utf-8")
            self.assertIn("<article>", article_html)
            self.assertGreater(len(article_html), 2500, "article fixture should be long enough to trigger readability")

            # Product JSON-LD fixture for ShoppingService -> IDR_QUERY_SHOPPING_META_JS.
            with urllib.request.urlopen(server.base_url + "/product.html", timeout=5) as resp:
                self.assertEqual(resp.status, 200)
                product_html = resp.read().decode("utf-8")
            match = re.search(r'<script[^>]+type="application/ld\+json"[^>]*>(.*?)</script>', product_html, re.S)
            self.assertIsNotNone(match, "product fixture must contain application/ld+json script")
            ld = json.loads(match.group(1))
            self.assertEqual(ld["@type"], "Product")
            self.assertEqual(ld["offers"]["@type"], "Offer")
            self.assertEqual(ld["offers"]["priceCurrency"], "USD")
            self.assertIn('property="og:type" content="product"', product_html)

            with urllib.request.urlopen(server.base_url + "/healthz", timeout=5) as resp:
                self.assertEqual(resp.status, 200)
                self.assertEqual(resp.read().strip(), b"ok")

            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(server.base_url + "/missing", timeout=5)
            self.assertEqual(ctx.exception.code, 404)

            self.assertEqual(server.requests, ["/article.html", "/product.html", "/healthz", "/missing"])

    def test_matrix_contains_required_triggers_and_kept_internal_pages(self) -> None:
        by_name = {page["name"]: page for page in smoke.SMOKE_PAGES}
        self.assertIn("article", by_name)
        self.assertIn("product-jsonld", by_name)
        urls = {page.get("url") for page in smoke.SMOKE_PAGES}
        self.assertIn("chrome://settings/", urls)
        self.assertIn("chrome://downloads/", urls)
        self.assertGreaterEqual(smoke.MIN_DWELL_SECONDS, 5.0)


class LogAndCrashAssertionTest(unittest.TestCase):
    def test_clean_cef_log_passes(self) -> None:
        clean = (
            "[1229/100001.100000:WARNING:viz_main_impl.cc(166)] VizNullHypothesis is disabled\n"
            "[1229/100002.200000:ERROR:network_service_instance_impl.cc(612)] Network service note\n"
        )
        res = smoke.analyze_log_text(clean)
        self.assertTrue(res["ok"])
        self.assertEqual(res["fatal_count"], 0)

    def test_fatal_and_check_failed_lines_fail(self) -> None:
        samples = [
            "[1228/102211.123456:FATAL:reader_mode_service_factory.cc(84)] Check failed: !script.empty().",
            "[1228/102211.123456:ERROR:resource_bundle.cc(901)] Unable to load bitmap image with id 20900",
            "[1228/102211.123456:ERROR:v8_initializer.cc(750)] Failed to reserve virtual memory for CodeRange",
            "Received signal 5 <unknown> 000000000000",
            "Child process terminated with SIGSEGV",
        ]
        for line in samples:
            with self.subTest(line=line):
                res = smoke.analyze_log_text(line)
                self.assertFalse(res["ok"])
                self.assertEqual(res["fatal_count"], 1)

    def test_classify_exit_code_catches_crash_signals_and_accepts_clean_exit(self) -> None:
        self.assertTrue(smoke.classify_exit_code(0)["clean"])
        self.assertFalse(smoke.classify_exit_code(0)["crashed"])

        for sig_name in ("SIGTRAP", "SIGSEGV", "SIGABRT", "SIGBUS"):
            sig_num = int(getattr(signal, sig_name))
            with self.subTest(sig=sig_name, mode="negative"):
                info = smoke.classify_exit_code(-sig_num)
                self.assertTrue(info["crashed"])
                self.assertFalse(info["clean"])
                self.assertEqual(info["signal"], sig_name)
            with self.subTest(sig=sig_name, mode="shell_128"):
                info = smoke.classify_exit_code(128 + sig_num)
                self.assertTrue(info["crashed"])
                self.assertFalse(info["clean"])
                self.assertEqual(info["signal"], sig_name)

        sigterm = -int(signal.SIGTERM)
        self.assertTrue(smoke.classify_exit_code(sigterm, expected_termination=True)["clean"])
        self.assertFalse(smoke.classify_exit_code(sigterm, expected_termination=False)["clean"])
        self.assertFalse(smoke.classify_exit_code(1)["clean"])

    def test_find_new_crash_reports_filters_by_prefix_and_mtime(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            diag = Path(tmp)
            now = time.time()
            old_file = diag / "cmux-2026-01-01.ips"
            old_file.write_text("old", encoding="utf-8")
            os.utime(old_file, (now - 3600, now - 3600))

            other_app = diag / "Safari-2026-12-29.ips"
            other_app.write_text("other", encoding="utf-8")

            helper_crash = diag / "cmux Helper (Renderer)-2026-12-29.ips"
            helper_crash.write_text("crash", encoding="utf-8")

            found = smoke.find_new_crash_reports(diag, ("cmux", "cmux Helper"), since_epoch=now - 5.0)
            self.assertEqual(found, [str(helper_crash)])


class CLIModeAndLiveMockTest(unittest.TestCase):
    def test_cli_list_matrix_and_check_log_and_dwell_validation(self) -> None:
        listed = subprocess.run([sys.executable, "-I", str(SMOKE_SCRIPT), "--list-matrix"],
                                capture_output=True, text=True, check=False)
        self.assertEqual(listed.returncode, 0, listed.stderr)
        payload = json.loads(listed.stdout)
        self.assertGreaterEqual(payload["min_dwell_seconds"], 5.0)
        names = {p["name"] for p in payload["pages"]}
        self.assertTrue({"article", "product-jsonld", "chrome-settings", "chrome-downloads"} <= names)

        with tempfile.TemporaryDirectory() as tmp:
            clean_log = Path(tmp) / "clean.log"
            fatal_log = Path(tmp) / "fatal.log"
            clean_log.write_text("[1229/100000:WARNING:test.cc(1)] ok\n", encoding="utf-8")
            fatal_log.write_text("[1229/100001:FATAL:reader_mode_service_factory.cc(84)] Check failed: !script.empty()\n",
                                 encoding="utf-8")

            r_clean = subprocess.run([sys.executable, "-I", str(SMOKE_SCRIPT), "--check-log", str(clean_log)],
                                     capture_output=True, text=True, check=False)
            self.assertEqual(r_clean.returncode, 0, r_clean.stdout)

            r_fatal = subprocess.run([sys.executable, "-I", str(SMOKE_SCRIPT), "--check-log", str(fatal_log)],
                                     capture_output=True, text=True, check=False)
            self.assertEqual(r_fatal.returncode, 1, r_fatal.stdout)

            # Reject dwell < 5.0 seconds.
            r_short = subprocess.run(
                [sys.executable, "-I", str(SMOKE_SCRIPT), "--app", tmp, "--dwell-seconds", "2.0"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r_short.returncode, smoke.EXIT_USAGE)
            self.assertIn("5.0", r_short.stderr)

    def test_mocked_live_smoke_pass_and_sigtrap_and_fatal_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            app = _make_fake_app(tmp_path)
            diag = tmp_path / "DiagnosticReports"
            diag.mkdir()

            def run_case(proc: FakeProcess, extra_cef_log: str | None = None) -> tuple[int, dict]:
                clock = [0.0]

                def fake_sleep(dt: float) -> None:
                    clock[0] += dt

                def fake_popen(cmd, env=None, stdout=None, stderr=None, stdin=None):
                    if extra_cef_log is not None and env:
                        log_path = Path(env["HOME"]) / "Library/Application Support/com.cmuxterm.app.debug.smoke/Chromium/cef.log"
                        log_path.parent.mkdir(parents=True, exist_ok=True)
                        log_path.write_text(extra_cef_log, encoding="utf-8")
                    return proc

                def fake_rpc(sock: str, method: str, params=None):
                    if method == "debug.windows":
                        return {"windows": [{"id": "w1"}]}
                    if method == "browser.page.eval":
                        return {"value": "complete"}
                    return {"ok": True}

                def fake_cli(args, env, timeout_s):
                    return 0, "ok"

                return smoke.run_live_smoke(
                    app_path=str(app),
                    tag="unit",
                    out_dir=str(tmp_path / f"out-{id(proc)}"),
                    dwell_seconds=5.0,
                    diagnostic_reports_dir=str(diag),
                    popen_fn=fake_popen,
                    rpc_fn=fake_rpc,
                    cli_fn=fake_cli,
                    sleep_fn=fake_sleep,
                    monotonic_fn=lambda: clock[0],
                    platform_name="darwin",
                )

            # 1. Clean pass
            code, report = run_case(FakeProcess(term_rc=0), extra_cef_log="[1229/100000:WARNING:x.cc(1)] clean\n")
            self.assertEqual(code, smoke.EXIT_OK, report)
            self.assertTrue(report["ok"])
            self.assertEqual(len(report["pages"]), len(smoke.SMOKE_PAGES))
            self.assertTrue(all(report["checks"].values()))

            # 2. Mid-dwell SIGTRAP crash (reproduces #90404)
            code, report = run_case(FakeProcess(exit_on_poll=-int(signal.SIGTRAP), poll_trigger_after=4))
            self.assertEqual(code, smoke.EXIT_FAIL, report)
            self.assertFalse(report["ok"])
            self.assertFalse(report["checks"]["zero_crash_signals"])
            self.assertEqual(report["early_exit"]["signal"], "SIGTRAP")

            # 3. Clean exit but FATAL line in cef.log
            code, report = run_case(
                FakeProcess(term_rc=0),
                extra_cef_log="[1228/102211.000000:FATAL:reader_mode_service_factory.cc(84)] Check failed: !script.empty()\n",
            )
            self.assertEqual(code, smoke.EXIT_FAIL, report)
            self.assertFalse(report["ok"])
            self.assertFalse(report["checks"]["zero_fatal_cef_log_lines"])
            self.assertEqual(report["log_analysis"]["fatal_count"], 1)


class CIRoutingAndStepScriptTest(unittest.TestCase):
    def test_step_script_is_bash32_valid_and_has_no_here_strings(self) -> None:
        self.assertTrue(STEP_SCRIPT.is_file())
        parsed = subprocess.run(["/bin/bash", "-n", str(STEP_SCRIPT)], capture_output=True, text=True, check=False)
        self.assertEqual(parsed.returncode, 0, parsed.stderr)
        text = STEP_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("<<<", text, "shell-no-here-strings guard forbids <<< in scripts")

    def test_ci_step_table_routes_all_cef_pak_flag_shim_paths(self) -> None:
        if sys.version_info < (3, 11):
            # scripts/ci/ci_steps.py requires stdlib tomllib (Python 3.11+); verify TOML files exist on 3.9.
            self.assertTrue((ROOT / "ci/steps.d/cef-pak-drop-ratchet.toml").is_file())
            self.assertTrue((ROOT / "ci/steps.d/cef-pak-smoke.toml").is_file())
            return
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import ci_steps  # noqa: E402

        table = ci_steps.load(ROOT / "ci/steps.toml")
        self.assertIn("cef-pak-drop-ratchet", table.steps)
        self.assertIn("cef-pak-smoke", table.steps)

        ratchet = table.steps["cef-pak-drop-ratchet"]
        self.assertEqual(ratchet.job, "linux")
        self.assertTrue(ratchet.land_gate)
        self.assertFalse(ratchet.reads_diff)

        named_smoke = table.steps["cef-pak-smoke"]
        self.assertEqual(named_smoke.job, "mac")
        self.assertEqual(named_smoke.klass, "named")

        cef_paths = (
            "scripts/cmux-next/cef-pak-drop.py",
            "scripts/cmux-next/embed-cef.sh",
            "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/CEFSwitches.swift",
            "Packages/macOS/CmuxNext/CEFShim/src/shim_browser.mm",
            "scripts/cmux-next/cef-manifest.json",
            "scripts/cmux-next/cef-pak-smoke.py",
            "scripts/cmux-next/cef-pak-smoke-step.sh",
        )
        for path in cef_paths:
            with self.subTest(path=path):
                pr_routed = ci_steps.route(table, [path], pr_scope=True, tier="pr").get("linux", [])
                self.assertIn("cef-pak-drop-ratchet", pr_routed)
                self.assertIn("cef-pak-drop-ratchet", ci_steps.nightly_gate_steps(table, [path], ["linux"]))
                self.assertTrue(ci_steps.routed(named_smoke, [path]))

        for unrelated in ("docs/README.md", "web/src/app.ts"):
            with self.subTest(unrelated=unrelated):
                pr_routed = ci_steps.route(table, [unrelated], pr_scope=True, tier="pr").get("linux", [])
                self.assertNotIn("cef-pak-drop-ratchet", pr_routed)
                self.assertFalse(ci_steps.routed(named_smoke, [unrelated]))



def _make_pak_bytes(resources: list[tuple[int, bytes]], aliases: list[tuple[int, int]] = ()) -> bytes:
    """Build a minimal valid Chromium DataPack v5 binary."""
    offset = 12 + 6 * (len(resources) + 1) + 4 * len(aliases)
    out = bytearray(struct.pack("<IB3xHH", 5, 1, len(resources), len(aliases)))
    for rid, data in resources:
        out += struct.pack("<HI", rid, offset)
        offset += len(data)
    out += struct.pack("<HI", 0, offset)
    for rid, idx in aliases:
        out += struct.pack("<HH", rid, idx)
    for _, data in resources:
        out += data
    return bytes(out)


def _make_macho_with_grit_names(named_rows: list[tuple[int, str]]) -> bytes:
    """Build a minimal thin 64-bit Mach-O binary containing __TEXT.__cstring and __DATA.__const GRIT table."""
    cstring_addr = 0x10000
    cstring_blob = bytearray()
    label_addrs: dict[str, int] = {}
    for _, label in named_rows:
        if label not in label_addrs:
            label_addrs[label] = cstring_addr + len(cstring_blob)
            cstring_blob.extend(label.encode("ascii") + b"\x00")
    while len(cstring_blob) % 8:
        cstring_blob.append(0)

    data_blob = bytearray()
    for rid, label in named_rows:
        # Simulate chained-fixup high bits (bit 63 == 0, low 36 bits == vmaddr).
        ptr = (1 << 50) | label_addrs[label]
        data_blob.extend(struct.pack("<IIQ", rid, 0, ptr))

    # Header (32) + 2 LC_SEGMENT_64 commands (each 72 + 80 = 152 bytes) = 336 bytes.
    seg_cmd_size = 72 + 80
    header_and_cmds = 32 + 2 * seg_cmd_size
    cstring_off = header_and_cmds
    data_off = cstring_off + len(cstring_blob)

    def _seg_cmd(segname: bytes, sectname: bytes, addr: int, size: int, offset: int) -> bytes:
        seg = struct.pack(
            "<II16sQQQQIIII",
            0x19,  # LC_SEGMENT_64
            seg_cmd_size,
            segname.ljust(16, b"\x00"),
            addr,
            size,
            offset,
            size,
            0,
            0,
            1,
            0,
        )
        sect = struct.pack(
            "<16s16sQQIIIIIIII",
            sectname.ljust(16, b"\x00"),
            segname.ljust(16, b"\x00"),
            addr,
            size,
            offset,
            3,
            0,
            0,
            0,
            0,
            0,
            0,
        )
        return seg + sect

    header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, 2, 2 * seg_cmd_size, 0, 0)
    text_cmd = _seg_cmd(b"__TEXT", b"__cstring", cstring_addr, len(cstring_blob), cstring_off)
    data_cmd = _seg_cmd(b"__DATA", b"__const", 0x20000, len(data_blob), data_off)
    return header + text_cmd + data_cmd + bytes(cstring_blob) + bytes(data_blob)


def _make_fake_cef_app(
    tmp: Path,
    *,
    resources: list[tuple[int, bytes]],
    extra_pak_resources: list[tuple[int, bytes]] | None = None,
    macho_rows: list[tuple[int, str]],
    aliases: list[tuple[int, int]] = (),
    include_resources_pak: bool = True,
    corrupt_pak: bool = False,
) -> Path:
    app = _make_fake_app(tmp, bundle_id="com.cmuxterm.app.nightly")
    fw_a = app / "Contents" / "Frameworks" / "Chromium Embedded Framework.framework" / "Versions" / "A"
    res_dir = fw_a / "Resources"
    res_dir.mkdir(parents=True)
    if include_resources_pak:
        pak_bytes = b"not-a-valid-pak" if corrupt_pak else _make_pak_bytes(resources, aliases=aliases)
        (res_dir / "resources.pak").write_bytes(pak_bytes)
    if extra_pak_resources is not None:
        (res_dir / "chrome_100_percent.pak").write_bytes(_make_pak_bytes(extra_pak_resources))
    (fw_a / "Chromium Embedded Framework").write_bytes(_make_macho_with_grit_names(macho_rows))
    (app / "Contents" / "Frameworks" / "cmux Helper.app" / "Contents").mkdir(parents=True)
    return app


class AppBundleCanaryTest(unittest.TestCase):
    PROTECTED_ROWS = [
        (39075, "IDR_QUERY_SHOPPING_META_JS"),
        (39132, "IDR_EXTRACT_PAGE_FEATURES_JS"),
        (39134, "IDR_LONG_PAGE_SERIALIZED_MODEL"),
        (39136, "IDR_WEB_DISTILLER_TRIGGERING_JS"),
        (23172, "IDR_PDF_PLUGIN_HTML"),
        (50001, "IDR_TRACING_ABOUT_TRACING_HTML"),  # not protected; may be absent
    ]

    def test_verify_app_bundle_paks_passes_when_all_keep_native_resources_present(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            app = _make_fake_cef_app(
                Path(td),
                resources=[
                    (39075, b"function queryShoppingMeta(){}"),
                    (39132, b"function extractFeatures(){}"),
                    (39134, b"serialized-model-payload"),
                    (39136, b"function triggerDistiller(){}"),
                ],
                extra_pak_resources=[(23172, b"<html>pdf</html>")],
                macho_rows=self.PROTECTED_ROWS,
            )
            result = smoke.verify_app_bundle_paks(app)
            self.assertTrue(result["ok"], result)
            self.assertEqual(result["protected_expected_count"], 5)
            self.assertEqual(result["protected_present_count"], 5)
            self.assertEqual(result["missing_protected"], [])
            self.assertEqual(result["empty_protected"], [])
            self.assertIn("resources.pak", result["paks_checked"])
            self.assertIn("chrome_100_percent.pak", result["paks_checked"])
            self.assertIn("cmux Helper.app", result["helpers"])

    def test_verify_app_bundle_paks_fast_fails_when_distiller_js_dropped(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            app = _make_fake_cef_app(
                Path(td),
                resources=[
                    (39075, b"function queryShoppingMeta(){}"),
                    (39132, b"function extractFeatures(){}"),
                    (39134, b"serialized-model-payload"),
                    # 39136 IDR_WEB_DISTILLER_TRIGGERING_JS intentionally dropped!
                ],
                extra_pak_resources=[(23172, b"<html>pdf</html>")],
                macho_rows=self.PROTECTED_ROWS,
            )
            result = smoke.verify_app_bundle_paks(app)
            self.assertFalse(result["ok"])
            self.assertEqual(
                result["missing_protected"],
                [{"id": 39136, "name": "IDR_WEB_DISTILLER_TRIGGERING_JS"}],
            )
            # Full canary must fast-fail WITHOUT invoking popen_fn!
            launched = []
            code, report = smoke.run_app_bundle_canary(
                str(app),
                popen_fn=lambda *a, **kw: launched.append((a, kw)),
                platform_name="darwin",
            )
            self.assertEqual(code, smoke.EXIT_FAIL)
            self.assertFalse(report["ok"])
            self.assertFalse(report["checks"]["keep_native_resources_present"])
            self.assertEqual(launched, [], "canary must fail fast before launching the app")

    def test_verify_app_bundle_paks_fails_on_empty_protected_payload_or_missing_or_corrupt_pak(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            # 1. Empty payload for protected ID
            app_empty = _make_fake_cef_app(
                tmp / "empty",
                resources=[
                    (39075, b"ok"),
                    (39132, b"ok"),
                    (39134, b"ok"),
                    (39136, b""),
                ],
                extra_pak_resources=[(23172, b"ok")],
                macho_rows=self.PROTECTED_ROWS,
            )
            res_empty = smoke.verify_app_bundle_paks(app_empty)
            self.assertFalse(res_empty["ok"])
            self.assertEqual(res_empty["empty_protected"], [{"id": 39136, "name": "IDR_WEB_DISTILLER_TRIGGERING_JS"}])

            # 2. Missing resources.pak
            app_missing = _make_fake_cef_app(
                tmp / "missing",
                resources=[],
                macho_rows=self.PROTECTED_ROWS,
                include_resources_pak=False,
            )
            res_missing = smoke.verify_app_bundle_paks(app_missing)
            self.assertFalse(res_missing["ok"])
            self.assertIn("missing CEF resources.pak", res_missing["error"])

            # 3. Corrupt resources.pak
            app_corrupt = _make_fake_cef_app(
                tmp / "corrupt",
                resources=[],
                macho_rows=self.PROTECTED_ROWS,
                corrupt_pak=True,
            )
            res_corrupt = smoke.verify_app_bundle_paks(app_corrupt)
            self.assertFalse(res_corrupt["ok"])
            self.assertIn("failed to parse resources.pak", res_corrupt["error"])

    def test_verify_app_bundle_paks_supplements_with_cef_header(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = _make_fake_cef_app(
                tmp / "app",
                resources=[(39136, b"triggerDistiller()")],
                macho_rows=[(39136, "IDR_WEB_DISTILLER_TRIGGERING_JS")],
            )
            hdr = tmp / "cef_pack_resources.h"
            hdr.write_text("#define IDR_QUERY_SHOPPING_META_JS 39075\n", encoding="utf-8")
            result = smoke.verify_app_bundle_paks(app, cef_header=hdr)
            self.assertFalse(result["ok"])
            self.assertEqual(result["missing_protected"], [{"id": 39075, "name": "IDR_QUERY_SHOPPING_META_JS"}])

    def test_cli_app_bundle_pak_only_passes_and_fails_and_writes_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            good_app = _make_fake_cef_app(
                tmp / "good",
                resources=[
                    (39075, b"shop"),
                    (39132, b"feat"),
                    (39134, b"model"),
                    (39136, b"distill"),
                ],
                extra_pak_resources=[(23172, b"pdf")],
                macho_rows=self.PROTECTED_ROWS,
            )
            json_out = tmp / "canary.json"
            done = subprocess.run(
                [sys.executable, "-I", str(SMOKE_SCRIPT), "--app-bundle", str(good_app), "--pak-only", "--json", str(json_out)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
            payload = json.loads(json_out.read_text(encoding="utf-8"))
            self.assertTrue(payload["ok"])
            self.assertEqual(payload["mode"], "app-bundle-pak-only")
            self.assertTrue(payload["checks"]["keep_native_resources_present"])

            bad_app = _make_fake_cef_app(
                tmp / "bad",
                resources=[(39075, b"shop")],
                macho_rows=self.PROTECTED_ROWS,
            )
            done_bad = subprocess.run(
                [sys.executable, "-I", str(SMOKE_SCRIPT), "--app-bundle", str(bad_app), "--pak-only"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done_bad.returncode, 1, done_bad.stderr + done_bad.stdout)
            bad_payload = json.loads(done_bad.stdout)
            self.assertFalse(bad_payload["ok"])
            self.assertFalse(bad_payload["checks"]["keep_native_resources_present"])

    def test_run_app_bundle_canary_runs_pak_check_then_full_live_smoke_matrix(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = _make_fake_cef_app(
                tmp / "bundle",
                resources=[
                    (39075, b"shop"),
                    (39132, b"feat"),
                    (39134, b"model"),
                    (39136, b"distill"),
                ],
                extra_pak_resources=[(23172, b"pdf")],
                macho_rows=self.PROTECTED_ROWS,
            )
            diag_dir = tmp / "diag"
            diag_dir.mkdir()
            clock = [100.0]

            def fake_sleep(dt: float) -> None:
                clock[0] += dt

            def fake_rpc(_sock: str, method: str, params: dict | None = None) -> dict:
                if method == "debug.windows":
                    return {"windows": [{"id": "w1"}]}
                if method == "browser.page.eval":
                    return {"value": "complete"}
                return {"ok": True}

            def fake_cli(args: list[str], _env: dict, _timeout: float) -> tuple[int, str]:
                if args[:2] == ["browser", "wait"]:
                    return 0, "ok"
                return 0, "complete"

            code, report = smoke.run_app_bundle_canary(
                str(app),
                tag="nightlycanary",
                out_dir=str(tmp / "out"),
                dwell_seconds=5.0,
                diagnostic_reports_dir=str(diag_dir),
                popen_fn=lambda *a, **kw: FakeProcess(term_rc=0),
                rpc_fn=fake_rpc,
                cli_fn=fake_cli,
                sleep_fn=fake_sleep,
                monotonic_fn=lambda: clock[0],
                platform_name="darwin",
            )
            self.assertEqual(code, smoke.EXIT_OK, report)
            self.assertTrue(report["ok"])
            self.assertEqual(report["mode"], "app-bundle")
            self.assertTrue(report["checks"]["keep_native_resources_present"])
            self.assertTrue(report["checks"]["pages_loaded_and_survived_dwell"])
            self.assertEqual(len(report["pages"]), len(smoke.SMOKE_PAGES))

            # Mid-dwell SIGTRAP must still fail the canary even when pak_check passed.
            clock[0] = 100.0
            code_crash, report_crash = smoke.run_app_bundle_canary(
                str(app),
                tag="nightlycrash",
                out_dir=str(tmp / "out-crash"),
                dwell_seconds=5.0,
                diagnostic_reports_dir=str(diag_dir),
                popen_fn=lambda *a, **kw: FakeProcess(exit_on_poll=-int(signal.SIGTRAP), poll_trigger_after=4),
                rpc_fn=fake_rpc,
                cli_fn=fake_cli,
                sleep_fn=fake_sleep,
                monotonic_fn=lambda: clock[0],
                platform_name="darwin",
            )
            self.assertEqual(code_crash, smoke.EXIT_FAIL, report_crash)
            self.assertFalse(report_crash["ok"])
            self.assertTrue(report_crash["checks"]["keep_native_resources_present"])
            self.assertFalse(report_crash["checks"]["zero_crash_signals"])

if __name__ == "__main__":
    unittest.main()
