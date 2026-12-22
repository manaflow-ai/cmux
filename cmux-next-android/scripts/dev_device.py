"""ADB operations for cmux. Targets are pinned to the transport selected before a build."""
from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path

from dev_target import LAUNCHERS, NAMESPACE


class Problem(RuntimeError):
    """A diagnostic safe to show in a review receipt."""


def tool_environment() -> dict[str, str]:
    """Keep only local tool paths. In particular never pass credentials or remote ADB selectors."""
    keys = ("HOME", "PATH", "LANG", "LC_ALL", "TMPDIR", "USER", "LOGNAME", "JAVA_HOME",
            "ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_USER_HOME", "GRADLE_USER_HOME")
    return {name: os.environ[name] for name in keys if name in os.environ}


def command(argv, operation: str, *, timeout=45, stdin=None) -> bytes:
    try:
        result = subprocess.run(argv, capture_output=True, timeout=timeout, input=stdin, env=tool_environment(),
                                stdin=subprocess.DEVNULL if stdin is None else None)
    except subprocess.TimeoutExpired:
        raise Problem(f"{operation} timed out. Check the connection and try again.") from None
    except OSError:
        raise Problem(f"Cannot run {operation}. Check the tool path and executable bit.") from None
    if result.returncode:
        # Never surface a device id, environment, account data, or full remote command.
        message = result.stdout + result.stderr
        codes = re.findall(rb"\bINSTALL_(?:FAILED|PARSE_FAILED)_[A-Z_]+\b", message)
        if codes:
            raise Problem(f"{operation} failed ({codes[0].decode()}). Existing app data was left in place.")
        raise Problem(f"{operation} failed (exit {result.returncode}). Check the connection and target.")
    return result.stdout


def verify_window(device: Target, package: str) -> bool:
    if not device.emulator:
        raise Problem("Window checks are only supported on a dedicated emulator.")
    # Foreground activity history can still contain older tasks and other tags.
    window = device.shell("dumpsys", "window", timeout=10)
    return bool(re.search(r"mCurrentFocus=Window\{[^\r\n}]*\s" + re.escape(package)
                          + r"/(?:dev\.cmux\.android)?\.MainActivity\}", window))


def fingerprint(serial: str) -> str:
    return hashlib.sha256(b"cmux-android-usb-v1:" + serial.encode()).hexdigest()


@dataclass(frozen=True)
class Target:
    adb: str
    transport: str
    serial: str = field(repr=False)
    state: str
    emulator: bool

    @property
    def label(self) -> str:
        return self.serial if self.emulator else "usb-" + fingerprint(self.serial)[:10]

    def invoke(self, *args: str, timeout=45, stdin=None) -> bytes:
        return command([self.adb, "-t", self.transport, *args], f"adb {args[0]}", timeout=timeout, stdin=stdin)

    def shell(self, *args: str, timeout=45) -> str:
        return self.invoke("shell", *args, timeout=timeout).decode(errors="replace").strip()

    def check(self) -> dict:
        if self.state == "unauthorized":
            raise Problem("Unlock the Android phone and approve USB debugging for this Mac.")
        if self.state != "device" or not self.transport.isdigit():
            raise Problem("The selected target is offline. Check USB debugging and reconnect it.")
        if self.invoke("get-serialno").decode().strip() != self.serial:
            raise Problem("The selected Android transport changed. Reselect the target.")
        virtual = any(self.shell("getprop", prop) == "1" for prop in ("ro.kernel.qemu", "ro.boot.qemu"))
        if virtual != self.emulator:
            raise Problem("Target type changed. Refusing to use the device.")
        api = self.shell("getprop", "ro.build.version.sdk")
        abis = self.shell("getprop", "ro.product.cpu.abilist").split(",")
        supported = [a for a in abis if a in ("arm64-v8a", "x86_64")]
        if not api.isdigit() or int(api) < 28 or not supported:
            raise Problem("cmux requires Android API 28+ and arm64-v8a or x86_64.")
        model = self.shell("getprop", "ro.product.model")
        model = re.sub(r"[^a-zA-Z0-9_ .()+-]", "", model)[:64]
        return {"model": model, "api": int(api), "abi": supported[0], "kind": "emulator" if virtual else "USB"}

    def current_user(self) -> str:
        user = self.shell("am", "get-current-user")
        if not user.isdigit():
            raise Problem("Could not determine the active Android user.")
        return user

    def installed_digest(self, app: str, user: str) -> str | None:
        if not re.fullmatch(r"dev\.cmux\.android(?:\.t[a-z0-9_]+)?(?:\.test)?", app) or not user.isdigit():
            raise Problem("Unexpected cmux package or Android user.")
        # pm path exits non-zero for a first install. Do not treat an arbitrary
        # transport or permission failure as evidence of a missing app.
        packages = self.shell("pm", "list", "packages", "--user", user, app).splitlines()
        if f"package:{app}" not in packages:
            return None
        reply = self.shell("pm", "path", "--user", user, app)
        # Never interpolate an arbitrary shell path reported by a device.
        if not re.fullmatch(r"package:/data/app/[A-Za-z0-9_~+=.-]+(?:/[A-Za-z0-9_~+=.-]+)*/base\.apk", reply):
            raise Problem("Unexpected installed package layout. Refusing to replace a split or system APK.")
        result = self.shell("sha256sum", reply[len("package:"):]).split()
        if not result or not re.fullmatch(r"[0-9a-f]{64}", result[0]):
            raise Problem("Could not verify the installed APK digest.")
        return result[0]

    def install(self, app: str, apk: Path, digest: str, *, test=False) -> dict:
        if test and not self.emulator:
            raise Problem("Test APKs are for a dedicated emulator only.")
        info = self.check()
        user = self.current_user()
        old = self.installed_digest(app, user)
        changed = old != digest
        if changed:
            flags = ["-r"] if old else []
            if test:
                flags.append("-t")
            if self.current_user() != user:
                raise Problem("Active user changed before installation.")
            reply = self.invoke("install", *flags, "--user", user, str(apk), timeout=240)
            if b"Success" not in reply.splitlines():
                raise Problem("Android did not confirm installation.")
        if self.current_user() != user or self.installed_digest(app, user) != digest:
            raise Problem("Installed package digest or active user changed. No launch attempted.")
        if not test:
            resolved = self.shell("cmd", "package", "resolve-activity", "--brief", "--user", user, "-a",
                                  "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", app)
            owner, _, component = resolved.splitlines()[-1].partition("/") if resolved else ("", "", "")
            if component.startswith("."):
                component = app + component
            if owner != app or component not in LAUNCHERS:
                raise Problem("Installed app has no matching launcher.")
            info["launcher"] = f"{app}/{component}"
        return dict(info, installed=True, changed=changed, package=app, sha256=digest)

    def launch(self, app: str, scene=None, appearance=None) -> None:
        self.check()
        if scene is not None:
            names = json.loads((Path(__file__).resolve().parents[1] / "parity/scenes.json").read_text())
            if not self.emulator or scene not in names or not re.fullmatch("[a-z0-9-]+", scene):
                raise Problem("Choose a registered demo scene on a dedicated emulator.")
        if appearance and (not scene or appearance not in ("light", "dark")):
            raise Problem("Appearance requires a demo scene and light or dark.")
        args = ["am", "start", "--user", self.current_user(), "-W", "-n", f"{app}/{NAMESPACE}.MainActivity"]
        if scene:
            args.extend(["--es", "screen", scene])
        if appearance:
            args.extend(["--es", "appearance", appearance])
        status = self.shell(*args, timeout=90).splitlines()
        if "Status: ok" not in status and not (self.emulator and "Status: timeout" in status):
            raise Problem("MainActivity did not confirm launch.")
        if self.emulator:
            # A cold start can exceed am's ten-second wait. A splash window
            # or a resumed activity behind a dialog is not a usable result.
            deadline = time.monotonic() + 35
            while not verify_window(self, app):
                if time.monotonic() >= deadline:
                    raise Problem("MainActivity did not become visible on the selected emulator.")
                time.sleep(.25)


def targets(adb: str) -> list[Target]:
    rows = command([adb, "devices", "-l"], "ADB device discovery").decode(errors="replace").splitlines()
    result = []
    for row in rows:
        parts = row.split()
        if len(parts) < 2 or parts[0] == "List":
            continue
        serial, state = parts[:2]
        emu = bool(re.fullmatch("emulator-[0-9]+", serial))
        if not emu and not any(x.startswith("usb:") for x in parts[2:]):
            continue  # Never silently deploy to a TCP, wireless, or remote tunnel.
        tid = next((x.partition(":")[2] for x in parts[2:] if x.startswith("transport_id:")), "")
        result.append(Target(adb, tid, serial, state, emu))
    return result


def select(devices: list[Target], *, usb=False, serial=None, all_usb=False) -> list[Target]:
    choices = [d for d in devices if d.emulator != usb]
    if serial is not None:
        choices = [d for d in choices if serial in (d.label, d.serial)]
    kind = "USB Android phone" if usb else "Android emulator"
    if not choices:
        raise Problem(f"No matching {kind}. Run devices to check the available targets.")
    if len(choices) > 1 and not (usb and all_usb and serial is None):
        raise Problem(f"More than one {kind}. Select one with --serial and its identifier from devices.")
    for item in choices:
        item.check()
    return choices
