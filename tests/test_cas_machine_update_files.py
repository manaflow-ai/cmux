#!/usr/bin/env python3
"""scripts/cas/machine_update_files.py against a local folder (--channel-dir): every machine binary of
a commit gets its .zst and a patch from the build the cloud-machine channel names, each of which decodes
back to the binary; a target the channel lacks, a binary the channel already names, and an old binary of
another sha256 get no patch; a file already published is left alone; and nothing fails without a channel."""
import base64
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts/cas/machine_update_files.py")
X = "x86_64-unknown-linux-musl"
ARM = "aarch64-unknown-linux-musl"


def sha(b):
    return hashlib.sha256(b).hexdigest()


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def channel(t, targets):
    payload = {"channel": "cloud-machine", "commit": "old", "targets": targets}
    write(os.path.join(t, "cdn/channels/cloud-machine.json"),
          json.dumps({"schema": 1, "payload": base64.b64encode(json.dumps(payload).encode()).decode(),
                      "signatures": []}).encode())


def run(t):
    out = os.path.join(t, "out")
    shutil.rmtree(out, ignore_errors=True)
    p = subprocess.run([sys.executable, SCRIPT, "--assets-dir", os.path.join(t, "assets"), "--commit", "new",
                        "--channel-dir", os.path.join(t, "cdn"), "--out-dir", out],
                       check=True, capture_output=True, text=True)
    return sorted(os.listdir(out)), p.stdout


def decode(packed, old=None):
    extra = [f"--patch-from={old}"] if old else []
    return subprocess.run(["zstd", "-q", "-d", "--long=31", *extra, "-c", packed], check=True,
                          capture_output=True).stdout


def main():
    if shutil.which("zstd") is None:
        print("skip: no zstd")
        return
    with tempfile.TemporaryDirectory() as t:
        rng = random.Random(7)
        old = bytes(rng.getrandbits(8) for _ in range(300_000))
        new = old[:1000] + b"changed" + old[1000:]
        hook = b"hook" * 5000
        url = "https://files.cmux.com/cmux-tui/old/machine/"
        write(os.path.join(t, "assets", f"cmux-tui-{X}"), new)
        write(os.path.join(t, "assets", f"cmux-tui-hook-{X}"), hook)
        write(os.path.join(t, "assets", f"cmux-tui-{ARM}"), new + b"arm")
        # Not machine binaries: a checksum file and the shipped gnu name.
        write(os.path.join(t, "assets", f"cmux-tui-{X}.sha256"), b"x")
        write(os.path.join(t, "assets", "cmux-tui-x86_64-unknown-linux-gnu"), new)
        write(os.path.join(t, "cdn/old/machine", f"cmux-tui-{X}"), old)
        write(os.path.join(t, "cdn/old/machine", f"cmux-tui-{ARM}"), old)
        channel(t, {
            # x86_64: an older cmux-tui, and the very hook this commit has. aarch64: a sha256 the old file is not.
            X: {"cmux-tui": {"url": f"{url}cmux-tui-{X}", "sha256": sha(old), "size": len(old)},
                "cmux-tui-hook": {"url": f"{url}cmux-tui-hook-{X}", "sha256": sha(hook), "size": len(hook)}},
            ARM: {"cmux-tui": {"url": f"{url}cmux-tui-{ARM}", "sha256": "0" * 64, "size": len(old)}},
        })
        files, stdout = run(t)
        patch = f"cmux-tui-{X}.from-{sha(old)}.zst"
        assert files == sorted([f"cmux-tui-{X}.zst", f"cmux-tui-hook-{X}.zst", f"cmux-tui-{ARM}.zst", patch]), files
        assert "is not the channel's" in stdout, stdout
        out = os.path.join(t, "out")
        assert decode(os.path.join(out, f"cmux-tui-{X}.zst")) == new
        assert decode(os.path.join(out, f"cmux-tui-hook-{X}.zst")) == hook
        assert decode(os.path.join(out, patch), os.path.join(t, "cdn/old/machine", f"cmux-tui-{X}")) == new
        # Random bytes do not compress, but a patch against a near-identical build is tiny.
        assert os.path.getsize(os.path.join(out, patch)) < len(new) // 20
        report = json.loads(stdout[stdout.index("{"):])
        assert report["prefix"] == "new/machine" and len(report["files"]) == 4, report

        # A second point of the same commit: what is published is left alone.
        for name in (f"cmux-tui-{X}.zst", patch):
            write(os.path.join(t, "cdn/new/machine", name), b"there")
        files, stdout = run(t)
        assert files == sorted([f"cmux-tui-hook-{X}.zst", f"cmux-tui-{ARM}.zst"]), files
        assert stdout.count("left alone") == 2, stdout

        # No channel to read: the compressed binaries only, and still exit 0.
        shutil.rmtree(os.path.join(t, "cdn/new"))
        os.remove(os.path.join(t, "cdn/channels/cloud-machine.json"))
        files, stdout = run(t)
        assert files == sorted([f"cmux-tui-{X}.zst", f"cmux-tui-hook-{X}.zst", f"cmux-tui-{ARM}.zst"]), files
        assert "no patches" in stdout, stdout
    print("ok")


if __name__ == "__main__":
    main()
