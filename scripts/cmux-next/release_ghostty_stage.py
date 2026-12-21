"""An RC push may stage one fresh universal binary before stripping it.

The store locates candidates only. Verify the signed manifest from nightly
on this RC branch, then install the bytes it binds, never a resident program.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import time
import sys
import tempfile

REPO = "manaflow-ai/cmux"
STORE = Path("/Users/Shared/cmux-toolchain-store/ghostty-v1")
MAX = 128 << 20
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
    if os.environ["GITHUB_REPOSITORY"] != REPO or ref not in ("refs/heads/feat-cmux-next",) and not ref.startswith("refs/heads/rc/"):
        raise ValueError("requires feat-cmux-next or an upstream RC branch")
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


def key(expected):
    return digest(json.dumps(expected, sort_keys=True).encode())


def prepare(expected):
    workflow = f"{REPO}/.github/workflows/nightly.yml@" + os.environ["GITHUB_REF"]
    if os.environ["GITHUB_WORKFLOW_REF"] != workflow:
        raise ValueError("unexpected producer")
    STAGE.mkdir()
    data = SOURCE.read_bytes()
    BINARY.write_bytes(data)
    check_slices(BINARY)
    MANIFEST.write_text(json.dumps(dict(inputs=expected, sha256=digest(data), producer="nightly",
                                        source=os.environ["GITHUB_SHA"]), sort_keys=True))


def restore(expected, wire=None, destination=DEST):
    # The worker and the workflow independently verify the very same snapshot.
    if wire is None:
        wire = envelope()
    raw, proof, data = wire.split(b"\n", 2)
    if len(raw) > 16384 or len(proof) > 1 << 20 or not data or len(wire) > MAX:
        raise ValueError("invalid seed size")
    info = json.loads(raw)
    signer = info["producer"]
    if (signer != "nightly" or info["inputs"] != expected
            or not re.fullmatch("[0-9a-f]{40}", info["source"])
            or digest(data) != info["sha256"]):
        raise ValueError("incompatible helper")
    with tempfile.TemporaryDirectory() as tmp:
        manifest = Path(tmp) / "manifest.json"
        manifest.write_bytes(raw)
        bundle = Path(tmp) / "proof.json"
        bundle.write_bytes(proof)
        command("gh", "attestation", "verify", str(manifest), "--bundle", str(bundle),
                "--repo", REPO, "--signer-workflow", f"{REPO}/.github/workflows/{signer}.yml",
                "--source-ref", os.environ["GITHUB_REF"], "--source-digest", info["source"])
        destination.parent.mkdir(exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=destination.parent) as staged:
            staged.write(data)
            staged.flush()
            check_slices(staged.name)
            os.link(staged.name, destination)
        print(f"Verified universal helper from RC commit {info['source']}")


def envelope():
    # A single compact JSON bundle, never an archive with path-bearing members.
    proof = json.dumps(json.loads(BUNDLE.read_bytes()), separators=(",", ":")).encode()
    return MANIFEST.read_bytes() + b"\n" + proof + b"\n" + BINARY.read_bytes()


def request(mode, expected, wire=b""):
    # Only a data mailbox. No runner-side store client, credentials or execution
    # of shared code. Old workers and separate, read-only job accounts miss.
    with tempfile.TemporaryDirectory(dir=STORE) as tmp:
        path = Path(tmp) / "request"
        path.write_bytes(key(expected).encode() + b"\n" + wire)
        path.chmod(0o444)
        os.replace(path, STORE / mode)


def offer(expected):
    info = json.loads(MANIFEST.read_bytes())
    if info["inputs"] != expected or info["sha256"] != digest(BINARY.read_bytes()):
        raise ValueError("producer inputs changed")
    request("offer", expected, envelope())


def pull(expected, destination=DEST):
    path = STORE / key(expected)
    deadline = time.monotonic() + 25
    previous = None
    requested = False
    while True:
        try:
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
            with os.fdopen(os.open(path, flags), "rb") as f:
                info = os.fstat(f.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size > MAX:
                    raise ValueError("unsafe seed")
                if previous != (info.st_ino, info.st_mtime_ns):
                    previous = (info.st_ino, info.st_mtime_ns)
                    restore(expected, f.read(MAX + 1), destination)
                    return
        except (FileNotFoundError, KeyError, TypeError, ValueError, subprocess.SubprocessError):
            pass
        if not requested:
            request("pull", expected)
            requested = True
        if time.monotonic() >= deadline:
            raise ValueError("no compatible verified host seed")
        time.sleep(1)


def main(mode):
    if mode == "nightly":
        # Preserve the original nightly cache when this host cannot participate.
        try:
            if not STORE.is_dir() or not os.access(STORE, os.W_OK):
                return 2
            expected = inputs()
        except (KeyError, ValueError, OSError, subprocess.SubprocessError):
            return 2
        try:
            pull(expected, SOURCE)
        except (ValueError, OSError, subprocess.SubprocessError):
            return 1
        return 0
    expected = inputs()
    if mode == "prepare":
        prepare(expected)
    elif mode == "offer":
        offer(expected)
    elif mode == "restore":
        # A host without the shared store (or a read-only job account) is a plain miss: the next
        # step builds the helper. Raising here put "exit code 1" on a green job (run 49737796534:
        # FileNotFoundError creating a temp dir in the missing store).
        if not STORE.is_dir() or not os.access(STORE, os.W_OK):
            print(f"no toolchain store at {STORE} on this host: the next step builds the helper")
            return 0
        pull(expected)
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            print("hit=true", file=out)
    else:
        raise ValueError(mode)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
