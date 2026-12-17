"""Retain an unmodified Release product. The receipt is evidence, not authorization.

Stable must independently verify the successful Actions run, job, immutable
artifact digest and approved workflow/source revisions before trusting any
field. Compare all compile inputs, including the exact Xcode command.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def compile_spec(archs):
    command = [
        "xcodebuild", "-skipPackagePluginValidation", "-scheme", "cmux", "-configuration", "Release",
        "-derivedDataPath", "build-universal", "-destination", "generic/platform=macOS",
        "-clonedSourcePackagesDirPath", ".spm-cache", "-showBuildTimingSummary",
        f"ARCHS={archs}", "ONLY_ACTIVE_ARCH=NO", "COMPILATION_CACHE_ENABLE_CACHING=NO",
        "CODE_SIGNING_ALLOWED=NO", "build",
    ]
    settings = {"CMUX_NEXT_TUI_MODE": "deferred", "CMUX_SKIP_ZIG_BUILD": "1"}
    return {"argv": command, "settings": settings}


def toolchain():
    return {
        "xcode": output("xcodebuild", "-version"),
        "sdk": output("xcrun", "--sdk", "macosx", "--show-sdk-build-version"),
        "swift": output("xcrun", "swiftc", "--version"),
        "clang": output("xcrun", "clang", "--version"),
        "rust": output("rustc", "-Vv"),
        "go": output("go", "version"),
    }


def compile_product(app, archs):
    """Run the Stable Release command with project defaults for icons and Swift flags."""
    if archs not in ("arm64", "arm64 x86_64") or app.exists() or app.is_symlink():
        raise ValueError("expected a clean Release destination and supported slices")
    spec = compile_spec(archs)
    env = os.environ.copy()
    for key in ("CHANNEL_ICON_NAME", "SWIFT_IMPORT_FLAGS", "OTHER_SWIFT_FLAGS", "XCODE_XCCONFIG_FILE",
                "ASSETCATALOG_COMPILER_APPICON_NAME", "SWIFT_OPTIMIZATION_LEVEL"):
        env.pop(key, None)
    subprocess.run(["python3", "-I", "scripts/cmux-next/check_app_ffi_ops.py", "--check-modified"], check=True)
    subprocess.run(spec["argv"], env={**env, **spec["settings"]}, check=True)
    return spec


def source_inputs():
    # Warm checkout relays the CI overlay onto the selected commit. Bind the
    # actual patch as well as its revision, and refuse edits elsewhere.
    subprocess.run(["git", "diff", "--quiet", "HEAD", "--", ".", ":(exclude)scripts/ci"], check=True)
    overlay = subprocess.check_output(["git", "diff", "--binary", "HEAD", "--", "scripts/ci"])
    revision = os.environ.get("CI_INFRA_SHA") or os.environ.get("CI_INFRA_RUN_REF", "")
    if (overlay or revision) and not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("unidentified CI overlay")
    return {"revision": revision, "patch_sha256": hashlib.sha256(overlay).hexdigest()}


def record(app, archs):
    env = os.environ
    sha = env["GITHUB_SHA"]
    ref = env["GITHUB_REF"]
    track = env["BUILD_TRACK"]
    if not (
        env["GITHUB_REPOSITORY"] == "manaflow-ai/cmux"
        and env["GITHUB_EVENT_NAME"] == "workflow_dispatch"
        and env["GITHUB_JOB"] == "build-nightly-app"
        and env["STABLE_COMPILE"] == "true"
        and ((track == "nightly-next" and ref == "refs/heads/nightly-next")
             or (track == "rc" and ref.startswith("refs/heads/rc/")))
        and re.fullmatch("[0-9a-f]{40}", sha)
        and sha == env["GITHUB_WORKFLOW_SHA"] == output("git", "rev-parse", "HEAD")
        and env["GITHUB_WORKFLOW_REF"] == f"manaflow-ai/cmux/.github/workflows/nightly.yml@{ref}"
    ):
        raise ValueError("unexpected producer")
    # A tip-pin repair or browser-source rewrite changes the compiler inputs.
    overlay = source_inputs()
    compile_inputs = compile_product(app, archs)
    if overlay != source_inputs():
        raise ValueError("CI overlay changed during compilation")
    compile_inputs["overlay"] = overlay
    executable = app / "Contents/MacOS/cmux"
    if (app.is_symlink() or executable.is_symlink() or not executable.is_file()
            or (app / "Contents/_CodeSignature").exists()
            or (app / "Contents/embedded.provisionprofile").exists()):
        raise ValueError("expected an unsigned app")
    actual = sorted(output("lipo", "-archs", executable).split())
    if actual not in [["arm64"], ["arm64", "x86_64"]] or actual != sorted(archs.split()):
        raise ValueError("unexpected executable slices")
    subprocess.run(["bash", "scripts/cmux-next/check-no-bench-hooks.sh", app], check=True)
    subprocess.run(["bash", "scripts/cmux-next/require-cef-archs.sh", app, archs], check=True)
    directory = Path(tempfile.mkdtemp(dir=env["RUNNER_TEMP"], prefix="compiled-"))
    archive = directory / "cmux.app.tar"
    with tarfile.open(archive, "w") as bundle:
        bundle.add(app, arcname="cmux.app")
    manifest = {
        "schema": 1,
        "source_sha": sha,
        "source_tree": output("git", "rev-parse", "HEAD^{tree}"),
        "producer": {key.lower(): env["GITHUB_" + key] for key in (
            "REPOSITORY", "REPOSITORY_ID", "REF", "EVENT_NAME", "WORKFLOW_REF",
            "WORKFLOW_SHA", "RUN_ID", "RUN_ATTEMPT", "JOB",
        )},
        "track": track,
        "architectures": actual,
        "compile": compile_inputs,
        "toolchain": toolchain(),
        "executable_sha256": digest(executable),
        "archive": {"name": archive.name, "sha256": digest(archive), "size": archive.stat().st_size},
    }
    manifest["compile_sha256"] = hashlib.sha256(json.dumps(
        {key: manifest[key] for key in ("source_sha", "source_tree", "architectures", "compile", "toolchain")},
        sort_keys=True, separators=(",", ":"),
    ).encode()).hexdigest()
    (directory / "manifest.json").write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n")
    return directory


if __name__ == "__main__":
    product = record(Path("build-universal/Build/Products/Release/cmux.app"),
                     os.environ["NIGHTLY_COMPILE_ARCHS"])
    with open(os.environ["GITHUB_OUTPUT"], "a") as outputs:
        print(f"compiled_product={product}", file=outputs)
