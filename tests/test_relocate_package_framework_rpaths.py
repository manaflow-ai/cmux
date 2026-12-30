#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import unittest.mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/relocate_package_framework_rpaths.py"
SPEC = importlib.util.spec_from_file_location("relocate", SCRIPT)
relocate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(relocate)

PRODUCER = "/tmp/cmux-ci-2/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks"


class StaleRpaths(unittest.TestCase):
    def test_producer_roots_are_stale_for_another_products_directory(self):
        own = "/Users/cmux/_work/_temp/dd-shard-1-layers/Build/Products/Debug/PackageFrameworks"
        entries = [
            "/usr/lib/swift",
            PRODUCER,
            "/private/tmp/cmux-ci/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks",
            "/tmp/cmux-ci-12/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks/",
            "@executable_path/../Frameworks",
            "/private/tmp/cmux-app-host-package-frameworks",
        ]
        self.assertEqual(relocate.stale_rpaths(entries, own), sorted(entries[1:4]))

    def test_a_product_restored_where_it_was_compiled_keeps_its_rpath(self):
        own = "/private/tmp/cmux-ci/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks"
        entries = ["/tmp/cmux-ci/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks"]
        with unittest.mock.patch.object(relocate.os.path, "realpath", lambda p: p.replace("/private/tmp", "/tmp")):
            self.assertEqual(relocate.stale_rpaths(entries, own), [])

    def test_other_absolute_paths_are_left_alone(self):
        entries = ["/tmp/cmux-ci-x/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks",
                   "/tmp/cmux-ci/derived-data/Build/Products/Debug/PackageFrameworks"]
        self.assertEqual(relocate.stale_rpaths(entries, "/elsewhere/PackageFrameworks"), [])


class Layout(unittest.TestCase):
    def test_only_a_frameworks_real_version_is_loadable(self):
        fw = Path("/p/PackageFrameworks/X_PackageProduct.framework")
        self.assertTrue(relocate.loadable(fw / "Versions/A/X_PackageProduct"))
        self.assertFalse(relocate.loadable(fw / "X_PackageProduct"))
        self.assertFalse(relocate.loadable(fw / "Versions/Current/X_PackageProduct"))
        self.assertTrue(relocate.loadable(Path("/p/cmux DEV.app/Contents/Resources/bin/cmux")))

    def test_signing_target_is_the_bundle_for_its_main_executable(self):
        with tempfile.TemporaryDirectory() as work:
            app = Path(work) / "cmux DEV.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(
                b'<?xml version="1.0"?><plist version="1.0"><dict>'
                b"<key>CFBundleExecutable</key><string>cmux DEV</string></dict></plist>")
            self.assertEqual(relocate.signing_target(app / "Contents/MacOS/cmux DEV"), app)
            self.assertEqual(relocate.signing_target(app / "Contents/MacOS/cmux DEV.debug.dylib"),
                             app / "Contents/MacOS/cmux DEV.debug.dylib")
            fw = Path(work) / "X.framework/Versions/A/X"
            self.assertEqual(relocate.signing_target(fw), fw.parent)

    def test_main_parallelizes_install_name_tool_and_codesign_by_depth(self):
        with tempfile.TemporaryDirectory() as work:
            products = Path(work) / "Build/Products/Debug"
            app = products / "Demo.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(
                b'<?xml version="1.0"?><plist version="1.0"><dict>'
                b"<key>CFBundleExecutable</key><string>OtherMain</string></dict></plist>")
            b1 = app / "Contents/MacOS/helper1"
            b2 = app / "Contents/MacOS/helper2"
            b1.write_bytes(b"fake1")
            b2.write_bytes(b"fake2")

            install_barrier = threading.Barrier(2, timeout=5.0)
            inner_sign_barrier = threading.Barrier(2, timeout=5.0)
            events: list[tuple[str, str]] = []
            lock = threading.Lock()

            def fake_run(cmd):
                if cmd[0] == "install_name_tool":
                    install_barrier.wait()
                    with lock:
                        events.append(("install", Path(cmd[-1]).name))
                elif cmd[0] == "codesign":
                    target = Path(cmd[-1])
                    if target.name in ("helper1", "helper2"):
                        inner_sign_barrier.wait()
                    with lock:
                        events.append(("codesign", target.name))
                else:
                    raise AssertionError(cmd)

            with unittest.mock.patch.object(
                    relocate,
                    "rpaths",
                    side_effect=lambda p: [PRODUCER] if p.name in ("helper1", "helper2") else [],
            ), \
                    unittest.mock.patch.object(relocate, "run", side_effect=fake_run), \
                    unittest.mock.patch("builtins.print"):
                rc = relocate.main(["relocate_package_framework_rpaths.py", str(products)])

            self.assertEqual(rc, 0)
            signed_order = [name for kind, name in events if kind == "codesign"]
            self.assertEqual(len(signed_order), 3)
            self.assertEqual(set(signed_order[:2]), {"helper1", "helper2"})
            self.assertEqual(signed_order[2], "Demo.app")


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("clang") and shutil.which("codesign"),
                     "needs clang, install_name_tool and codesign")
class RoundTrip(unittest.TestCase):
    def test_relative_rpath_fits_where_a_long_absolute_one_does_not(self):
        with tempfile.TemporaryDirectory(prefix="relocate-rpaths-") as work:
            # A deep, long products directory like a runner's _work/_temp one.
            products = Path(work) / ("runner-temp-" + "x" * 90) / "Build/Products/Debug"
            nested = products / "cmux DEV.app/Contents/Resources/bin"
            nested.mkdir(parents=True)
            source = Path(work) / "main.c"
            source.write_text("int main(void) { return 0; }\n")
            binary = nested / "cmux"
            subprocess.run(["clang", str(source), "-o", str(binary), "-Wl,-rpath," + PRODUCER], check=True)
            subprocess.run([sys.executable, str(SCRIPT), str(products)], check=True, capture_output=True, stdin=subprocess.DEVNULL)
            self.assertEqual(relocate.rpaths(binary), ["@loader_path/../../../../PackageFrameworks"])
            subprocess.run([str(binary)], check=True)

    def test_both_producer_spellings_leave_one_rpath(self):
        with tempfile.TemporaryDirectory(prefix="relocate-rpaths-") as work:
            products = Path(work) / "Build/Products/Debug"
            products.mkdir(parents=True)
            source = Path(work) / "main.c"
            source.write_text("int main(void) { return 0; }\n")
            binary = products / "tool"
            subprocess.run(["clang", str(source), "-o", str(binary), "-Wl,-rpath," + PRODUCER,
                            "-Wl,-rpath,/private" + PRODUCER], check=True)
            subprocess.run([sys.executable, str(SCRIPT), str(products)], check=True, capture_output=True, stdin=subprocess.DEVNULL)
            self.assertEqual(relocate.rpaths(binary), ["@loader_path/PackageFrameworks"])
            subprocess.run(["codesign", "--verify", "--strict", str(binary)], check=True)

    def test_relocates_signs_and_is_idempotent(self):
        with tempfile.TemporaryDirectory(prefix="relocate-rpaths-") as work:
            products = Path(work) / "Build/Products/Debug"
            (products / "PackageFrameworks").mkdir(parents=True)
            source = Path(work) / "main.c"
            source.write_text("int main(void) { return 0; }\n")
            binary = products / "tool"
            subprocess.run(["clang", str(source), "-o", str(binary), "-Wl,-rpath," + PRODUCER,
                            "-Wl,-rpath,@executable_path/../Frameworks"], check=True)
            subprocess.run(["codesign", "-f", "-s", "-", str(binary)], check=True, capture_output=True)
            copy = products / "PackageFrameworks/X.framework/X"
            copy.parent.mkdir(parents=True)
            shutil.copy2(binary, copy)

            first = subprocess.run([sys.executable, str(SCRIPT), str(products)], check=True,
                                   capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertIn("pointed 1 Mach-O file(s)", first.stdout)
            self.assertEqual(relocate.rpaths(binary),
                             ["@loader_path/PackageFrameworks", "@executable_path/../Frameworks"])
            self.assertEqual(relocate.rpaths(copy)[0], PRODUCER)
            subprocess.run(["codesign", "--verify", "--strict", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

            second = subprocess.run([sys.executable, str(SCRIPT), str(products)], check=True,
                                    capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertIn("nothing to rewrite", second.stdout)



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_RELOCATE_PACKAGE_FRAMEWORK_RPATHS_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
