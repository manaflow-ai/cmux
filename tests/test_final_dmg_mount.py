"""scripts/ci/nightly-steps/final-dmg-mount.sh: the final DMG attached once per job, read by every check after it.

Run 47706480801: the bundle size budget attached the final DMG beside the launch smoke's attach of it, and hdiutil
refused the second ("attach failed - Resource busy"). Every check now reads the one mount; each check still runs.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MOUNT = ROOT / "scripts" / "ci" / "nightly-steps" / "final-dmg-mount.sh"
VERIFY = ROOT / "scripts" / "ci" / "verify-dmg-artifact.sh"

# A fake hdiutil: attach records the image at its mountpoint (and puts an app there), info -plist reports it,
# detach forgets it. Every call is logged.
FAKE_HDIUTIL = textwrap.dedent('''\
    #!/usr/bin/env python3
    import os, plistlib, sys
    state, log = os.environ["FAKE_STATE"], os.environ["FAKE_LOG"]
    open(log, "a").write(" ".join(sys.argv[1:]) + "\\n")
    mounts = dict(l.rstrip("\\n").split("\\t") for l in open(state)) if os.path.exists(state) else {}
    def save():
        open(state, "w").write("".join(f"{m}\\t{i}\\n" for m, i in mounts.items()))
    cmd = sys.argv[1]
    if cmd == "info":
        images = [{"image-path": i, "system-entities": [{"mount-point": m}]} for m, i in mounts.items()]
        sys.stdout.buffer.write(plistlib.dumps({"images": images}))
    elif cmd == "attach":
        mnt = sys.argv[sys.argv.index("-mountpoint") + 1]
        if mnt in mounts:
            print("hdiutil: attach failed - Resource busy", file=sys.stderr); sys.exit(1)
        os.makedirs(os.path.join(mnt, "cmux NIGHTLY.app", "Contents"), exist_ok=True)
        mounts[mnt] = sys.argv[2]; save()
    elif cmd == "detach":
        mnt = sys.argv[-1]
        mounts.pop(mnt, None); save()
        import shutil; shutil.rmtree(os.path.join(mnt, "cmux NIGHTLY.app"), ignore_errors=True)
    ''')


class FinalDmgMountTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="final-dmg-mount-")).resolve()
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.tmp)])
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        hdiutil = self.bin / "hdiutil"
        hdiutil.write_text(FAKE_HDIUTIL)
        hdiutil.chmod(0o755)
        self.log = self.tmp / "hdiutil.log"
        self.dmg = self.tmp / "final-dmg" / "cmux-nightly-arm64.dmg"
        self.dmg.parent.mkdir()
        self.dmg.write_bytes(b"signed dmg bytes")
        (self.tmp / "runner").mkdir()
        self.env = {"PATH": os.environ["PATH"], "RUNNER_TEMP": str(self.tmp / "runner"),
                    "CMUX_HDIUTIL_TOOL": str(hdiutil), "FAKE_STATE": str(self.tmp / "state"),
                    "FAKE_LOG": str(self.log)}

    def mount(self, *args: str, env: dict | None = None) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(MOUNT), *args], env=env or self.env, capture_output=True, text=True,
                              timeout=60)

    def calls(self, verb: str) -> list[str]:
        return [l for l in self.log.read_text().splitlines() if l.split()[0] == verb] if self.log.exists() else []

    def attached_env(self) -> dict:
        out = self.mount("attach", str(self.dmg))
        self.assertEqual(out.returncode, 0, out.stderr)
        env = dict(self.env)
        env.update(line.split("=", 1) for line in out.stdout.splitlines())
        return env

    def test_one_attach_serves_every_reader(self) -> None:
        env = self.attached_env()
        mnt = self.tmp / "runner" / "final-dmg-mnt"
        self.assertEqual(env["CMUX_FINAL_DMG_MOUNT"], str(mnt))
        self.assertEqual(env["CMUX_FINAL_DMG_IMAGE"], str(self.dmg))
        # A second attach of the same image is a no-op (no "Resource busy").
        self.assertEqual(self.attached_env()["CMUX_FINAL_DMG_MOUNT"], str(mnt))
        self.assertEqual(len(self.calls("attach")), 1)
        # Readers get the app by any path to the same file.
        relative = os.path.relpath(self.dmg, self.tmp)
        out = subprocess.run(["bash", str(MOUNT), "app", relative], env=env, cwd=self.tmp, capture_output=True,
                             text=True, timeout=60)
        self.assertEqual((out.returncode, out.stdout.strip()), (0, str(mnt / "cmux NIGHTLY.app")))

    def test_another_dmg_or_no_mount_is_the_callers_own_attach(self) -> None:
        other = self.tmp / "recovered.dmg"
        other.write_bytes(b"other")
        self.assertEqual(self.mount("app", str(self.dmg)).returncode, 1)  # nothing attached, no env
        env = self.attached_env()
        self.assertEqual(self.mount("app", str(other), env=env).returncode, 1)
        self.assertEqual(self.mount("detach").returncode, 0)
        # The env still names the mount, but hdiutil no longer has it: no app.
        self.assertEqual(self.mount("app", str(self.dmg), env=env).returncode, 1)

    def test_detach_takes_it_down_and_never_fails(self) -> None:
        self.attached_env()
        self.assertEqual(self.mount("detach").returncode, 0)
        self.assertEqual(len(self.calls("detach")), 1)
        self.assertFalse((self.tmp / "runner" / "final-dmg-mnt").exists())
        self.assertEqual(self.mount("detach").returncode, 0)  # nothing attached: still 0
        self.assertEqual(len(self.calls("detach")), 1)

    def test_the_verify_reads_the_one_mount_and_runs_every_check(self) -> None:
        tools = {"xcrun": 'echo "xcrun $*" >> "$FAKE_LOG"',
                 "spctl": 'echo "spctl $*" >> "$FAKE_LOG"; echo "source=Notarized Developer ID"',
                 "metadata": 'echo "metadata $*" >> "$FAKE_LOG"',
                 "licenses": 'echo "licenses $*" >> "$FAKE_LOG"'}
        for name, body in tools.items():
            (self.bin / name).write_text(f"#!/usr/bin/env bash\n{body}\n")
            (self.bin / name).chmod(0o755)
        env = self.attached_env()
        env.update(CMUX_XCRUN_TOOL=str(self.bin / "xcrun"), CMUX_SPCTL_TOOL=str(self.bin / "spctl"),
                   CMUX_VERIFY_METADATA_TOOL=str(self.bin / "metadata"),
                   CMUX_VERIFY_LICENSES_TOOL=str(self.bin / "licenses"))
        out = subprocess.run(["bash", str(VERIFY), str(self.dmg), "nightly", "--app-ticket-online"], env=env,
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("verified ", out.stdout)
        app = str(self.tmp / "runner" / "final-dmg-mnt" / "cmux NIGHTLY.app")
        lines = self.log.read_text().splitlines()
        self.assertEqual(len(self.calls("attach")), 1)  # only the shared attach
        self.assertEqual(self.calls("detach"), [])  # and the verify left it attached for the smoke
        for expected in (f"xcrun stapler validate {self.dmg}", f"spctl -a -vv --type execute {app}",
                         f"metadata {app} nightly", f"licenses {app}"):
            self.assertIn(expected, lines)
        # With no shared mount it attaches and detaches its own, as before.
        self.mount("detach")
        for key in ("CMUX_FINAL_DMG_MOUNT", "CMUX_FINAL_DMG_IMAGE"):
            env.pop(key)
        out = subprocess.run(["bash", str(VERIFY), str(self.dmg), "nightly", "--app-ticket-online"], env=env,
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(len(self.calls("attach")), 2)
        self.assertEqual(len(self.calls("detach")), 2)


if __name__ == "__main__":
    unittest.main()
