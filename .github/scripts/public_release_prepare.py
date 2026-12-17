"""Bind a manual Release build to its intended public tag before signing."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

REPO = "manaflow-ai/cmux"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
APP = Path("build-universal/Build/Products/Release/cmux.app/Contents/Info.plist")


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def get(path):
    return json.loads(subprocess.check_output(["gh", "api", "--method", "GET", f"repos/{REPO}/{path}"],
                                              timeout=30))


def ls_remote_tag(tag):
    out = subprocess.check_output(
        ["git", "ls-remote", f"https://github.com/{REPO}.git", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"],
        text=True,
        timeout=30,
    )
    refs = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and re.fullmatch("[0-9a-f]{40}", parts[0]):
            refs[parts[1]] = parts[0]
    return refs


def validate(env, read=get, ls_remote=None):
    tag, sha, draft = env.get("PREPARE_TAG", ""), env.get("PREPARE_SHA", ""), env.get("PREPARE_DRAFT", "")
    ref = env["GITHUB_REF"]
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_EVENT_NAME"] == "workflow_dispatch"
            and env["GITHUB_REF_PROTECTED"] == "true"
            and (ref in ("refs/heads/main", "refs/heads/feat-cmux-next") or ref.startswith("refs/heads/rc/"))
            and env["GITHUB_WORKFLOW_REF"] == f"{REPO}/.github/workflows/release.yml@{ref}",
            "expected a protected release preparation")
    require(re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", tag) and re.fullmatch("[0-9a-f]{40}", sha)
            and sha == env["GITHUB_SHA"] == env["GITHUB_WORKFLOW_SHA"], "wrong version or source pin")
    if ls_remote is not None or read is get:
        remote_refs = (ls_remote or ls_remote_tag)(tag)
        require(isinstance(remote_refs, dict), "cannot read release tags")
        peeled = remote_refs.get(f"refs/tags/{tag}^{{}}")
        direct = remote_refs.get(f"refs/tags/{tag}")
        target = peeled or direct
        if target is not None:
            require(re.fullmatch("[0-9a-f]{40}", target) and target == sha, "tag already points elsewhere")
    else:
        refs = read("git/matching-refs/tags/" + tag)
        require(isinstance(refs, list), "cannot read release tags")
        for entry in refs:
            if entry["ref"] != "refs/tags/" + tag:
                continue
            obj = entry["object"]
            if obj["type"] == "tag":
                require(re.fullmatch("[0-9a-f]{40}", obj["sha"]), "invalid tag object")
                obj = read("git/tags/" + obj["sha"])["object"]
            require(obj["type"] == "commit" and obj["sha"] == sha, "tag already points elsewhere")
    if draft:
        require(re.fullmatch("[1-9][0-9]{0,18}", draft), "invalid draft ID")
        release = read("releases/" + draft)
        require(release["id"] == int(draft) and release["draft"] is True and release["tag_name"] == tag
                and release["target_commitish"] == sha, "draft must target the exact release commit")
    return tag


def fingerprint(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size, "invalid release asset")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return {"size": path.stat().st_size, "digest": "sha256:" + digest.hexdigest()}


def receipt(env, info, folder, primary, tag):
    arch = env["RELEASE_VARIANT"]
    require(arch in {"arm64", "x86_64", "universal"} and not env.get("CMUX_TUI_ARM64_ONLY"),
            "wrong release architecture")
    dmg = "cmux-macos" + ("" if arch == "universal" else "-" + arch) + ".dmg"
    base = f"https://github.com/{REPO}/releases/download/{tag}"
    manifest = json.loads(info["CMUXRemoteDaemonManifestJSON"])
    require(info["CFBundleIdentifier"] == "com.cmuxterm.app"
            and info["SUFeedURL"] == f"https://github.com/{REPO}/releases/latest/download/appcast.xml"
            and tag == "v" + info["CFBundleShortVersionString"]
            and manifest["releaseTag"] == tag and manifest["releaseURL"] == base, "wrong signed identity")
    build = str(info["CFBundleVersion"])
    feed = (folder / f"appcast-{arch}.xml").read_text()
    item, = ET.fromstring(feed).iter("item")
    enclosure, = item.iter("enclosure")
    require(item.findtext(SPARKLE + "version") == build and enclosure.get("url") == base + "/" + dmg
            and enclosure.get("length") == str((folder / dmg).stat().st_size)
            and enclosure.get(SPARKLE + "edSignature"), "wrong signed enclosure")
    files = [folder / dmg]
    if primary:
        daemon = folder / "remote-daemon-assets"
        require(json.loads((daemon / "cmuxd-remote-manifest.json").read_bytes()) == manifest,
                "different embedded daemon manifest")
        files.extend(sorted(daemon.glob("cmuxd-remote-*")))
        files.extend(sorted(folder.glob("com.manaflow.cmux.*")))
        files.extend(folder / name for name in ("cmux-example.mobileconfig", "ddm-legacy-profile-declaration.json",
                                                "managed-preferences.md"))
    return dict(tag=tag, source=env["GITHUB_SHA"], run=env["GITHUB_RUN_ID"], attempt=env["GITHUB_RUN_ATTEMPT"],
                build=build, arch=arch, draft=env.get("PREPARE_DRAFT", ""), feed=feed,
                manifest=hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest(),
                assets={file.name: fingerprint(file) for file in files},
                artifact_id=env["PACKAGE_ID"], artifact_digest=env["PACKAGE_DIGEST"]), files


def main(env):
    tag = validate(env)
    if sys.argv[1] == "check":
        return
    require(sys.argv[1] == "record" and re.fullmatch("[1-9][0-9]*", env["PACKAGE_ID"])
            and re.fullmatch("(?:sha256:)?[0-9a-f]{64}", env["PACKAGE_DIGEST"]), "invalid package pin")
    info = plistlib.loads(APP.read_bytes())
    record, files = receipt(env, info, Path("release-handoff"),
                            env["PRIMARY"] == env["RELEASE_VARIANT"], tag)
    # Check the actual DMG against the public key in the signed app before any draft upload.
    signature = ET.fromstring(record["feed"]).find("./channel/item/enclosure").attrib[SPARKLE + "edSignature"]
    subprocess.run(["swift", "-", str(files[0]), info["SUPublicEDKey"], signature], input="""
import CryptoKit
import Foundation
let args = CommandLine.arguments
guard let raw = Data(base64Encoded: args[2]) else { exit(1) }
let key = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
let bytes = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
guard let sig = Data(base64Encoded: args[3]), key.isValidSignature(sig, for: bytes) else { exit(1) }
""", text=True, check=True, timeout=120, env={k: v for k, v in env.items() if k not in ("GH_TOKEN", "GH_APP_TOKEN")})
    record["verified_at"] = int(time.time())
    start = time.monotonic()
    if record["draft"]:
        validate(env)
        command = [sys.executable, "-I", "scripts/ci/publish-release-assets.py", "--repo", REPO,
                   "--release-id", record["draft"]]
        for file in files:
            command.extend(["--immutable", str(file)])
        subprocess.run(command, check=True)
    record["stage_seconds"] = round(time.monotonic() - start, 3)
    print("Private staging seconds", record["stage_seconds"])
    Path("release-receipt.json").write_text(json.dumps(record) + "\n")


if __name__ == "__main__":
    main(os.environ)
