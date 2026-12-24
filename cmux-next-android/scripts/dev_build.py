"""Build and verify cmux Android debug APKs, keeping each tag's outputs isolated."""
from __future__ import annotations

import contextlib
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

import dev_ffi
from dev_device import Problem, command, tool_environment
from dev_target import LAUNCHERS, NAMESPACE, package_for, verify_manifest

ANDROID = Path(__file__).resolve().parents[1]
ROOT = ANDROID.parent
OUTPUT = ANDROID / ".generated" / "review"
RUNNER = "androidx.test.runner.AndroidJUnitRunner"


def toolchain() -> tuple[Path, Path]:
    home = Path.home()
    sdk = os.getenv("ANDROID_HOME") or os.getenv("ANDROID_SDK_ROOT")
    sdk_roots = [Path(sdk)] if sdk else [
        home / "Library/Android/sdk", home / "Android/Sdk", Path("/opt/homebrew/share/android-commandlinetools"),
        Path("/usr/local/share/android-commandlinetools"), Path("/opt/android-sdk"),
    ]
    platform = next((root.resolve() for root in sdk_roots if (root / "platform-tools/adb").is_file()), None)
    if not platform:
        raise Problem("Set ANDROID_HOME to the Android SDK root containing platform-tools/adb.")
    os.environ["ANDROID_HOME"] = os.environ["ANDROID_SDK_ROOT"] = str(platform)
    java = os.getenv("JAVA_HOME")
    candidates = [Path(java)] if java else [
        Path("/opt/homebrew/opt/openjdk@17"), Path("/usr/local/opt/openjdk@17"),
        Path("/Applications/Android Studio.app/Contents/jbr/Contents/Home"),
        *Path("/Library/Java/JavaVirtualMachines").glob("*17*/Contents/Home"),
        *Path("/usr/lib/jvm").glob("*17*"), Path(shutil.which("javac") or "/nonexistent").resolve().parent.parent,
    ]
    jdk = next((p for p in candidates if (p / "bin/javac").is_file()), None)
    if jdk:
        os.environ["JAVA_HOME"] = str(jdk)
    return platform, platform / "build-tools" / "35.0.0"


def check_tools(sdk: Path, build_tools: Path):
    if not all(p.is_file() for p in (sdk / "platforms/android-35/android.jar",
                                     build_tools / "aapt", build_tools / "apksigner")):
        raise Problem('Install SDK packages "platforms;android-35", "build-tools;35.0.0" and "platform-tools".')
    javac = Path(os.environ.get("JAVA_HOME", "")) / "bin/javac"
    version = command([str(javac), "-version"], "JDK 17 check")
    if not re.match(rb"javac (?:17|21)\b", version):
        raise Problem("Set JAVA_HOME to JDK 17 or JDK 21.")


def native_inputs(*, restore=False) -> dict:
    try:
        output = dev_ffi.local(ROOT, ANDROID / ".generated")
        key = dev_ffi.source_key(ROOT)
        cache = Path.home() / ".cache/cmux-android/ffi"
        if cache.exists() and (cache.is_symlink() or cache.stat().st_uid != os.geteuid()
                               or cache.stat().st_mode & 0o022):
            raise Problem("Use a private, locally owned Android FFI cache.")
        entry = cache / key
        if restore and entry.exists():
            dev_ffi.restore(ROOT, output, cache.resolve(), key)
        inputs = dev_ffi.inventory(ROOT, output, key)
        if entry.exists() and dev_ffi.verify(ROOT, entry, key) != inputs:
            raise Problem("Generated Android FFI does not match the cache entry. See FFI.md.")
        return {"key": key, "digest": inputs["digest"], "source": "cache" if entry.exists() else "local"}
    except (ValueError, OSError, KeyError, TypeError, RuntimeError, AttributeError) as exc:
        if isinstance(exc, Problem):
            raise
        raise Problem("Missing or invalid shared FFI. See cmux-next-android/FFI.md or run ffi restore.") from None


def inspect_apk(tools: Path, apk: Path, package: str, *, test=False) -> dict:
    """Never deploy a stale Gradle output for another tag or a release build."""
    if not apk.is_file() or apk.is_symlink():
        raise Problem("Missing regular debug APK. Rebuild before installing.")
    cert = command([tools / "apksigner", "verify", "--print-certs", apk], "APK signature check", timeout=120)
    signers = re.findall(rb"^Signer #\d+ certificate SHA-256 digest: ([0-9a-f]{64})$", cert, re.M)
    if len(signers) != 1:
        raise Problem("Expected exactly one signing certificate.")
    badging = command([tools / "aapt", "dump", "badging", apk], "APK identity check").decode(errors="replace")
    actual = re.search(r"^package: name='([^']+)'", badging, re.M)
    expected = package + ".test" if test else package
    if not actual or actual[1] != expected or "application-debuggable" not in badging.splitlines():
        raise Problem("APK is not a debuggable build of the requested package.")
    if test:
        manifest = command([tools / "aapt", "dump", "xmltree", apk, "AndroidManifest.xml"],
                           "instrumentation manifest check").decode(errors="replace")
        if (not re.search(r'android:targetPackage\([^)]+\)="' + re.escape(package) + '"', manifest)
                or not re.search(r'android:name\([^)]+\)="' + re.escape(RUNNER) + '"', manifest)):
            raise Problem("Test APK targets an unexpected app or test runner.")
    else:
        native = re.search(r"^native-code: (.*)$", badging, re.M)
        launchers = re.findall(r"^launchable-activity: name='([^']+)'", badging, re.M)
        if (not set(launchers) <= LAUNCHERS or not native
                or set(re.findall(r"'([^']+)'", native[1])) != {"arm64-v8a", "x86_64"}):
            raise Problem("Missing cmux launcher or one of the supported Android architectures.")
        if not launchers:
            # aapt badging omits activity-alias launchers. Check the packaged
            # manifest with the same security and launcher rules as the CI job.
            analyzer = tools.parents[1] / "cmdline-tools/latest/bin/apkanalyzer"
            if not analyzer.is_file():
                analyzer = Path(shutil.which("apkanalyzer") or analyzer)
            manifest = command([analyzer, "manifest", "print", apk], "launcher alias check", timeout=90)
            try:
                if ET.fromstring(manifest).get("package") != expected:
                    raise ValueError()
                verify_manifest(manifest.decode(), release=False)
            except (ValueError, ET.ParseError, UnicodeError):
                raise Problem("Unexpected Android security settings or launcher aliases.") from None
    return {"package": expected, "sha256": dev_ffi.file_hash(apk), "certificate": signers[0].decode()}


def junit_counts(directory: Path) -> dict:
    counts = dict.fromkeys(("tests", "skipped", "failures", "errors"), 0)
    try:
        for result in directory.glob("TEST-*.xml"):
            suite = ET.parse(result).getroot()
            for key in counts:
                counts[key] += int(suite.attrib[key])
    except (ValueError, KeyError, ET.ParseError):
        raise Problem("Could not verify JVM test results.") from None
    if not counts["tests"] or counts["failures"] or counts["errors"]:
        raise Problem("No passing JVM test suite. Check the Gradle results.")
    return counts


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def write_record(path: Path, record: dict):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as out:
        json.dump(record, out, indent=2, sort_keys=True)
        out.write("\n")
    os.replace(out.name, path)


def latest(tag: str | None) -> Path:
    return OUTPUT / package_for(tag) / "latest.json"


@contextlib.contextmanager
def build_lock():
    OUTPUT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (OUTPUT / "gradle.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def assemble(tag: str | None, *, tests: bool, unit: bool) -> dict:
    package = package_for(tag)
    sdk, tools = toolchain()
    check_tools(sdk, tools)
    with build_lock():
        ffi = native_inputs(restore=True)
        inputs = ["git", "-C", ROOT, "--no-optional-locks", "-c", "core.fsmonitor=false"]
        head = command([*inputs, "rev-parse", "HEAD"], "Git revision").decode().strip()
        dirty = bool(command([*inputs, "status", "--porcelain", "--untracked-files=normal", "--",
                              "cmux-next-android"], "Git status", timeout=120))
        directory = latest(tag).parent
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        folder = Path(tempfile.mkdtemp(prefix="build-", dir=directory))
        log = folder / "gradle.log"
        args = ["./gradlew", "--console=plain", "--no-watch-fs", "--max-workers", "2"]
        if tag:
            args.append("-PcmuxTag=" + tag)
        args.append(":app:verifySharedRustFfi")
        if unit:
            args.append(":app:testDebugUnitTest")
        args.append(":app:assembleDebug")
        if tests:
            args.append(":app:assembleDebugAndroidTest")
        print(f"Building {package}. Private Gradle log at {log}", flush=True)
        with log.open("xb") as stream:
            result = subprocess.run(args, cwd=ANDROID, env=tool_environment(), stdout=stream, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL)
        if result.returncode:
            raise Problem(f"Gradle failed. Check {log} locally. No app was installed.")
        record = {"head": head, "androidDirty": dirty, "tag": tag, "ffi": ffi, "at": utc_now()}
        if unit:
            record["jvm"] = junit_counts(ANDROID / "app/build/test-results/testDebugUnitTest")
        for kind, source in (("app", "debug/app-debug.apk"), ("test", "androidTest/debug/app-debug-androidTest.apk")):
            if kind == "test" and not tests:
                continue
            apk = folder / (kind + ".apk")
            shutil.copyfile(ANDROID / "app/build/outputs/apk" / source, apk)
            record[kind] = dict(inspect_apk(tools, apk, package, test=kind == "test"), path=str(apk))
            if record[kind]["certificate"] != record["app"]["certificate"]:
                raise Problem("App and instrumentation signing certificates differ.")
        write_record(folder / "build.json", record)
        write_record(latest(tag), record)
        return record


def previous(tag: str | None, *, tests=False) -> dict:
    path = latest(tag)
    if not path.is_file():
        raise Problem("No build receipt for this tag. Build it before using --reuse.")
    record = json.loads(path.read_bytes())
    _, tools = toolchain()
    for kind in ("app", "test") if tests else ("app",):
        if kind not in record:
            raise Problem("Build with --with-tests to include the instrumentation APK.")
        apk = Path(record[kind]["path"])
        if not apk.resolve().is_relative_to(path.parent.resolve()):
            raise Problem("Archived build belongs to a different worktree or tag.")
        verified = inspect_apk(tools, apk, package_for(tag), test=kind == "test")
        if (verified != {k: record[kind][k] for k in verified}
                or record["app"]["certificate"] != verified["certificate"] or record["tag"] != tag):
            raise Problem("Build receipt mismatch. Rebuild the requested tag.")
    return record
