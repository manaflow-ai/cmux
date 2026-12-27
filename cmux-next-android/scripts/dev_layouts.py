"""Scoped Android emulator layout overrides and the ordinary test partition."""
from __future__ import annotations

from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from pathlib import Path
import re

from dev_device import Problem, Target


@dataclass(frozen=True)
class Layout:
    name: str
    size: str
    density: str


PHONE = Layout("phone", "1080x1920", "420")
TABLET = Layout("tablet", "1200x1800", "240")
# The remaining methods run on the phone, including the narrow-only chat header.
WIDE = {
    "WorkspaceListDeviceTest#wideAgentRetainsSelectionAcrossListToggleSearchAndTabChanges",
    "WorkspaceListDeviceTest#wideOverviewTogglesTheSidebarWithoutLeavingTheGrid",
}
BATCH_SIZE = 24


def plan(methods: set[tuple[str, str]]) -> list[tuple[Layout, int, list[str]]]:
    selectors = {owner.split(".")[-1] + "#" + method for owner, method in methods}
    if not WIDE < selectors or len(selectors) != len(methods):
        raise Problem("The Android test inventory no longer matches its phone and tablet partition.")
    batches = []
    for layout, group in ((PHONE, selectors - WIDE), (TABLET, WIDE)):
        batch = []
        for selector in sorted(group):
            # Keep the full shell command comfortably below 4 KiB too.
            if len(selector) + 18 > 3500:
                raise Problem("A device test selector exceeds the instrumentation command budget.")
            if len(batch) == BATCH_SIZE or sum(len(s) + 18 for s in batch + [selector]) > 3500:
                batches.append((layout, batch))
                batch = []
            batch.append(selector)
        batches.append((layout, batch))
    return [(layout, index, batch) for index, (layout, batch) in enumerate(batches, 1)]


def validate_results_dir(path: Path) -> None:
    if path.exists() or path.is_symlink():
        raise Problem("Choose a new directory for --results-dir to avoid mixing device reports.")


def _user(device: Target, user: str) -> None:
    if not device.emulator or device.check()["kind"] != "emulator" or device.current_user() != user:
        raise Problem("The layout test emulator or active Android user changed.")


def _read(device: Target, user: str, key: str) -> tuple[str, str]:
    """Return effective value and the exact original override (including absence)."""
    if key in ("size", "density"):
        pattern = r"[1-9][0-9]{1,4}x[1-9][0-9]{1,4}" if key == "size" else r"[1-9][0-9]{1,3}"
        match = re.fullmatch(rf"Physical {key}: ({pattern})(?:\s+Override {key}: ({pattern}))?",
                             device.shell("wm", key))
        if match:
            return match[2] or match[1], match[2] or "reset"
    else:
        value = device.shell("settings", "--user", user, "get", "system", key)
        if value in ("null", "0", "1") or (key == "user_rotation" and value in ("2", "3")):
            return value, value
    raise Problem(f"Cannot safely read the emulator's {key}.")


def _set(device: Target, user: str, key: str, value: str) -> None:
    if key in ("size", "density"):
        device.shell("wm", key, value)
    elif value == "null":
        device.shell("settings", "--user", user, "delete", "system", key)
    else:
        device.shell("settings", "--user", user, "put", "system", key, value)


def _restore(device: Target, user: str, key: str, old: tuple[str, str]) -> None:
    _user(device, user)
    if _read(device, user, key) == old:
        return
    _set(device, user, key, old[1])
    if _read(device, user, key) != old:
        raise Problem(f"Could not restore the emulator's {key}.")


def _settings(layout: Layout) -> dict[str, str]:
    return {"accelerometer_rotation": "0", "user_rotation": "0", "size": layout.size, "density": layout.density}


@contextmanager
def configured(device: Target, user: str, layout: Layout):
    _user(device, user)
    values = _settings(layout)
    original = {key: _read(device, user, key) for key in values}
    with ExitStack() as restore:
        for key, value in values.items():
            # Include already-correct properties in case an interrupted test changed them.
            restore.callback(_restore, device, user, key, original[key])
            if original[key][0] != value:
                _user(device, user)
                _set(device, user, key, value)
        check_layout(device, user, layout)
        yield


def check_layout(device: Target, user: str, layout: Layout) -> None:
    _user(device, user)
    for key, expected in _settings(layout).items():
        if _read(device, user, key)[0] != expected:
            raise Problem(f"The emulator did not retain the requested {layout.name} {key}.")


def check_apks(device: Target, user: str, package: str, app_sha256: str, test_sha256: str) -> None:
    _user(device, user)
    for name, digest in ((package, app_sha256), (package + ".test", test_sha256)):
        if not re.fullmatch(r"[0-9a-f]{64}", digest) or device.installed_digest(name, user) != digest:
            raise Problem("The installed Android app or test APK does not match this build.")
