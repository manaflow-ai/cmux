"""An RC push may stage one fresh universal binary before stripping it.

The cache locates candidates only. Verify the signed manifest from nightly.yml
on this RC branch, then install the bytes it binds, never a resident program.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

REPO = "manaflow-ai/cmux"
SOURCE = Path("nightly-helper/ghostty")
DEST = Path("ghostty-cli-helper/ghostty")
STAGE = Path("rc-ghostty-stage")
MANIFEST = STAGE / "manifest.json"
BINARY = STAGE / "ghostty"
BUNDLE = STAGE / "proof.json"


def command(*args):
    return subprocess.check_output(args, text=True, timeout=20).strip()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def inputs():
    ref = os.environ["GITHUB_REF"]
    if os.environ["GITHUB_REPOSITORY"] != REPO or not ref.startswith("refs/heads/rc/"):
        raise ValueError("requires an upstream RC branch")
    link = command("git", "rev-parse", "HEAD:ghostty")
    if (command("git", "rev-parse", "HEAD") != os.environ["GITHUB_SHA"]
            or command("git", "-C", "ghostty", "rev-parse", "HEAD") != link
            or command("git", "-C", "ghostty", "status", "--porcelain")):
        raise ValueError("wrong checkout or dirty Ghostty tree")
    zig = Path(os.environ["CMUX_ZIG"])
    # install-zig-ci.sh may export a wrapper. Its hash identifies the wrapper
    # alone, so only accept a direct 64-bit Mach-O compiler (symlinks resolve).
    compiler = zig.read_bytes()
    if not compiler.startswith(bytes.fromhex("cffaedfe")):
        raise ValueError("no direct native Zig compiler")
    version = command(str(zig), "version")
    if (not version or version != command("bash", "scripts/ghostty-zig-version.sh")
            or os.environ.get("ZIG_REQUIRED", version) != version):
        raise ValueError("unexpected Zig pin")
    # Hash the recipe itself so changes to any flag or effective target invalidate the key.
    files = ("scripts/cmux-next/release_ghostty_stage.py",
             "scripts/build-ghostty-cli-helper.sh", "scripts/ghostty-zig-version.sh",
             "scripts/install-zig-ci.sh", "scripts/cmux-next/zig-fetch-all.sh")
    return dict(schema=1, ref=ref, ghostty=link, zig=version, zig_sha256=digest(compiler),
                recipe={path: digest(Path(path).read_bytes()) for path in files},
                archs="arm64 x86_64", flags="--universal", format="unstripped",
                sdk=command("xcrun", "--sdk", "macosx", "--show-sdk-version"),
                sdk_build=command("xcrun", "--sdk", "macosx", "--show-sdk-build-version"),
                xcode=command("xcodebuild", "-version"), host=command("uname", "-m"),
                macos=command("sw_vers", "-buildVersion"))


def check_slices(path):
    if sorted(command("lipo", "-archs", str(path)).split()) != ["arm64", "x86_64"]:
        raise ValueError("expected precisely the two universal slices")


def prepare(expected):
    STAGE.mkdir()
    data = SOURCE.read_bytes()
    BINARY.write_bytes(data)
    check_slices(BINARY)
    MANIFEST.write_text(json.dumps(dict(inputs=expected, sha256=digest(data),
                                        source=os.environ["GITHUB_SHA"]), sort_keys=True))


def restore(expected):
    # Snapshot the signed data and verify that exact copy before publishing the binary.
    with tempfile.TemporaryDirectory() as tmp:
        manifest = Path(tmp) / "manifest.json"
        manifest.write_bytes(MANIFEST.read_bytes())
        info = json.loads(manifest.read_bytes())
        if info["inputs"] != expected or not re.fullmatch("[0-9a-f]{40}", info["source"]):
            raise ValueError("incompatible helper inputs")
        command("gh", "attestation", "verify", str(manifest), "--bundle", str(BUNDLE),
                "--repo", REPO, "--signer-workflow", REPO + "/.github/workflows/nightly.yml",
                "--source-ref", os.environ["GITHUB_REF"], "--source-digest", info["source"])
        data = BINARY.read_bytes()
        if digest(data) != info["sha256"]:
            raise ValueError("helper digest mismatch")
        DEST.parent.mkdir(exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=DEST.parent) as staged:
            staged.write(data)
            staged.flush()
            check_slices(staged.name)
            os.link(staged.name, DEST)
        print(f"Verified universal helper from RC commit {info['source']}")


def main(mode):
    expected = inputs()
    if mode == "prepare":
        prepare(expected)
    if mode == "restore":
        restore(expected)
        output = "hit=true"
    else:
        output = "key=rc-ghostty-unstripped-v1-" + digest(json.dumps(expected, sort_keys=True).encode())
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        print(output, file=out)


if __name__ == "__main__":
    main(sys.argv[1])
