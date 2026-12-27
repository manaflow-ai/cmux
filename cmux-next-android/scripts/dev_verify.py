"""Emulator-only Android review checks. Do not copy system logs or application state."""
from __future__ import annotations

from collections import Counter
from collections.abc import Callable
import hashlib
import os
from pathlib import Path
import re
import struct
import tempfile
import time
import xml.etree.ElementTree as ET

from dev_build import ANDROID, RUNNER
from dev_device import Problem, Target, verify_window
import dev_layouts
from dev_target import NAMESPACE


def screenshot(device: Target, package: str, path: Path) -> dict:
    if path.suffix.lower() != ".png" or path.exists() or path.is_symlink():
        raise Problem("Choose a new .png path for --shot.")
    device.check()
    if not verify_window(device, package):
        raise Problem("The selected cmux app must be visible on the emulator.")
    data = device.invoke("exec-out", "screencap", "-p", timeout=60)
    if (len(data) < 45 or not data.startswith(b"\x89PNG\r\n\x1a\n")
            or data[-12:] != b"\x00\x00\x00\x00IEND\xaeB\x60\x82" or not verify_window(device, package)):
        raise Problem("No valid display image for this cmux window.")
    width, height = struct.unpack(">II", data[16:24])
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.open("xb") as out:
        out.write(data)
    return {"path": str(path.resolve()), "width": width, "height": height}


def test_classes(names: list[str]) -> str:
    directory = ANDROID / "app/src/androidTest/java/dev/cmux/android"
    available = {p.stem for p in directory.glob("*Test.kt")} - {"SceneCaptureTest", "LocalMacLinkDeviceTest"}
    if not names:
        names = sorted(available)
    values = []
    for name in names:
        cls, _, method = name.partition("#")
        if (not re.fullmatch(r"[A-Za-z0-9_]+(?:#[A-Za-z0-9_]+)?", name)
                or cls not in available):
            raise Problem("Unknown device test. Use Kotlin test class names, optionally followed by #method.")
        if method and not re.search(r"\bfun\s+" + re.escape(method) + r"\s*\(", (directory / f"{cls}.kt").read_text()):
            raise Problem("Unknown device test method.")
        values.append(NAMESPACE + "." + name)
    return ",".join(values)


def validate_junit_path(path: Path | None) -> None:
    if path is not None and (not re.fullmatch(r"TEST-[A-Za-z0-9._-]+\.xml", path.name)
                             or path.exists() or path.is_symlink()):
        raise Problem("Choose a new TEST-*.xml file for --junit.")


_TEST_DECL_RE = re.compile(r"(?m)^\s*@Test\s+fun\s+([A-Za-z0-9_]+)\s*\(")
_INSTR_ERR_RE = re.compile(r"(?m)^INSTRUMENTATION_RESULT: (?:shortMsg|longMsg)=")
_INSTR_OK_RE = re.compile(r"(?m)^OK \(([0-9]+) tests?\)\s*$")
_INSTR_FAIL_RE = re.compile(r"(?m)^Tests run: ([0-9]+),\s*Failures: ([0-9]+)\s*$")
_INSTR_CODE_RE = re.compile(r"(?m)^INSTRUMENTATION_STATUS_CODE: (-?\d+)\s*$")
_STATUS_PREFIX = "INSTRUMENTATION_STATUS: "
_STATUS_KEYS = frozenset({"class", "test", "numtests"})


def _expected(selection: str) -> set[tuple[str, str]]:
    """Use only names declared in the selected checkout. Never echo names from device output."""
    directory = ANDROID / "app/src/androidTest/java/dev/cmux/android"
    expected = set()
    owner_methods: dict[str, set[str]] = {}
    for selector in selection.split(","):
        owner, _, method = selector.partition("#")
        methods = owner_methods.get(owner)
        if methods is None:
            source = (directory / (owner.split(".")[-1] + ".kt")).read_text()
            methods = set(_TEST_DECL_RE.findall(source))
            owner_methods[owner] = methods
        if not methods or (method and method not in methods):
            raise Problem("The selected device test has no matching @Test declaration.")
        expected.update((owner, name) for name in ([method] if method else methods))
    return expected


def _summary(output: str, ran: int, failed: int) -> bool:
    lines = output.strip().splitlines()
    end = "INSTRUMENTATION_CODE: -1"
    if (not lines or lines[-1] != end or [s for s in lines if s.startswith("INSTRUMENTATION_CODE:")] != [end]
            or "INSTRUMENTATION_FAILED" in output or "INSTRUMENTATION_ABORTED" in output
            or _INSTR_ERR_RE.search(output)):
        return False
    ok = _INSTR_OK_RE.findall(output)
    failures = _INSTR_FAIL_RE.findall(output)
    if failed:
        return not ok and "FAILURES!!!" in lines and failures == [(str(ran), str(failed))]
    return not failures and "FAILURES!!!" not in output and ok == [str(ran)]


def instrument_result(output: str) -> dict:
    """adb returns zero even when the instrumentation runner reports an assertion or crash."""
    codes = Counter(_INSTR_CODE_RE.findall(output))
    if (set(codes) - {"0", "1", "-3", "-4"} or not codes["0"]
            or not _summary(output, codes["0"] + codes["-4"], 0)):
        raise Problem("Android instrumentation failed or was incomplete.")
    return {"passed": codes["0"], "skipped": codes["-3"] + codes["-4"]}


_RESULTS = {"0": "passed", "-1": "error", "-2": "failure", "-3": "ignored", "-4": "assumption"}


def _outcomes(output: str, expected: set[tuple[str, str]]) -> dict[tuple[str, str], str]:
    """Pair the raw AndroidJUnitRunner start and finish bundles for each selected method."""
    results = {}
    active = None
    fields = {}
    prefix_len = len(_STATUS_PREFIX)
    for line in output.splitlines():
        if line.startswith(_STATUS_PREFIX):
            key_name, sep, value = line[prefix_len:].partition("=")
            if sep and key_name in _STATUS_KEYS:
                if key_name in fields:
                    break
                fields[key_name] = value
                continue
        if line.startswith("INSTRUMENTATION_STATUS_CODE:"):
            code = line.partition(":")[2].strip()
            key = fields.get("class"), fields.get("test")
            if (key not in expected or key in results or
                    fields.get("numtests", str(len(expected))) != str(len(expected))):
                break
            fields.clear()
            if code == "1" and active is None:
                active = key
            elif code in _RESULTS and (key == active or (code == "-3" and active is None)):
                results[key] = _RESULTS[code]
                active = None
            else:
                break
    else:
        counts = Counter(results.values())
        if (not fields and active is None and results.keys() == expected
                and _summary(output, len(results) - counts["ignored"], counts["failure"] + counts["error"])):
            return results
    # Partial, contradictory or duplicated output must not produce any passing proof.
    return {key: results[key] if results.get(key) in {"failure", "error", "ignored", "assumption"}
            else "incomplete" for key in expected}


def _write_junit(path: Path, outcomes: dict, elapsed: float, metadata: dict) -> str:
    counts = Counter(outcomes.values())
    root = ET.Element("testsuite", name=NAMESPACE + ".instrumentation", tests=str(len(outcomes)),
                      failures=str(counts["failure"]), errors=str(counts["error"] + counts["incomplete"]),
                      skipped=str(counts["ignored"] + counts["assumption"]), time=f"{elapsed:.3f}")
    properties = ET.SubElement(root, "properties")
    for key, value in metadata.items():
        ET.SubElement(properties, "property", name=key, value=value)
    for (owner, method), result in sorted(outcomes.items()):
        case = ET.SubElement(root, "testcase", classname=owner, name=method)
        if result in ("ignored", "assumption"):
            ET.SubElement(case, "skipped", message=result)
        elif result != "passed":
            ET.SubElement(case, "failure" if result == "failure" else "error", message=result)
    ET.indent(root)
    payload = ET.tostring(root, encoding="utf-8", xml_declaration=True) + b"\n"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent) as staging:
        staging.write(payload)
        staging.flush()
        # Atomic and exclusive. A second run cannot replace an earlier receipt.
        try:
            os.link(staging.name, path)
        except FileExistsError:
            raise Problem("The JUnit destination already exists.") from None
    return hashlib.sha256(payload).hexdigest()


class InstrumentationFailure(Problem):
    """One completed batch failed. Its independent peers can still be tested."""


def run_tests(device: Target, package: str, names: list[str], *, junit: Path | None = None,
              app_sha256: str | None = None, test_sha256: str | None = None,
              layout: dev_layouts.Layout | None = None, batch: int = 0,
              verify_batch: Callable[[], None] | None = None) -> dict:
    if not device.emulator:
        raise Problem("Use a dedicated emulator for instrumentation.")
    validate_junit_path(junit)
    selection = test_classes(names)
    expected = _expected(selection)
    metadata = {}
    for key, digest in (("app.sha256", app_sha256), ("test.sha256", test_sha256)):
        if digest is not None:
            if not re.fullmatch(r"[a-f0-9]{64}", digest):
                raise Problem("Invalid APK digest for the device test report.")
            metadata[key] = digest
    info = device.check()
    if type(info.get("api")) is int and 28 <= info["api"] <= 999:
        metadata["android.api"] = str(info["api"])
    if info.get("abi") in ("arm64-v8a", "x86_64"):
        metadata["android.abi"] = info["abi"]
    if layout is not None:
        if layout not in (dev_layouts.PHONE, dev_layouts.TABLET) or not verify_batch or batch < 1:
            raise Problem("Expected a verified layout batch.")
        metadata.update({"android.layout": layout.name, "android.size": layout.size,
                         "android.density": layout.density, "android.batch": str(batch)})
    user = device.current_user()
    if verify_batch:
        verify_batch()
    start = time.monotonic()
    try:
        output = device.shell("am", "instrument", "--user", user, "-w", "-r", "-e", "class",
                              selection, f"{package}.test/{RUNNER}", timeout=7200)
    except Problem:
        output = ""
    elapsed = time.monotonic() - start
    if verify_batch:
        try:
            verify_batch()
        except Problem:
            if junit:
                _write_junit(junit, {key: "incomplete" for key in expected}, elapsed, metadata)
            raise
    outcomes = _outcomes(output, expected)
    digest = _write_junit(junit, outcomes, elapsed, metadata) if junit else None
    bad = [f"{owner.split('.')[-1]}#{method}" for (owner, method), outcome in sorted(outcomes.items())
           if outcome in ("failure", "error", "incomplete")]
    if bad:
        raise InstrumentationFailure("Android instrumentation failed or was incomplete. Check " + ", ".join(bad[:6]))
    if layout and any(outcome != "passed" for outcome in outcomes.values()):
        raise InstrumentationFailure("Android layout batch contained skipped methods.")
    result = dict(instrument_result(output), elapsedSeconds=round(elapsed, 1))
    if digest:
        result["junitSha256"] = digest
    return result


def run_layout_tests(device: Target, package: str, *, results_dir: Path, app_sha256: str, test_sha256: str) -> dict:
    """Run each ordinary method on its supported layout once, without retrying or suppressing skips."""
    if not device.emulator:
        raise Problem("Use a dedicated emulator for layout tests.")
    dev_layouts.validate_results_dir(results_dir)
    expected = _expected(test_classes([]))
    batches = dev_layouts.plan(expected)
    user = device.current_user()
    dev_layouts.check_apks(device, user, package, app_sha256, test_sha256)
    results_dir.mkdir(mode=0o700, parents=True, exist_ok=False)
    start = time.monotonic()
    reports, failures = [], []
    for layout in (dev_layouts.PHONE, dev_layouts.TABLET):
        def verify_batch(layout=layout):
            dev_layouts.check_apks(device, user, package, app_sha256, test_sha256)
            dev_layouts.check_layout(device, user, layout)

        with dev_layouts.configured(device, user, layout):
            for target, index, selectors in batches:
                if target != layout:
                    continue
                file = results_dir / f"TEST-{layout.name}-{index:03}.xml"
                try:
                    report = run_tests(device, package, selectors, junit=file, app_sha256=app_sha256,
                                       test_sha256=test_sha256, layout=layout, batch=index, verify_batch=verify_batch)
                    if report["skipped"] or report["passed"] != len(selectors):
                        raise InstrumentationFailure("Android layout test count mismatch or skipped methods.")
                except InstrumentationFailure as exc:
                    failures.append(f"{file.name} {exc}")
                    continue
                reports.append(dict(report, layout=layout.name, report=file.name))
    passed = sum(row["passed"] for row in reports)
    if failures or passed != len(expected):
        raise Problem("Android layouts did not pass. " + " ".join(failures[:6]))
    return {"passed": passed, "skipped": 0, "elapsedSeconds": round(time.monotonic() - start, 1), "batches": reports}
