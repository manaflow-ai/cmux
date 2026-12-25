"""Select a tagged review backend through the same allowlist as iOS."""
from __future__ import annotations

import hashlib
import importlib.util
from pathlib import Path
import re
import secrets
import shlex
import subprocess

from dev_device import Problem, Target, tool_environment
from dev_target import package_for

ROOT = Path(__file__).resolve().parents[2]
STACK = ROOT / "scripts/cmux-next/cloud-dev-stack.sh"
REVIEW_MAC = ROOT / "cmux-next-ios/scripts/review_mac.py"
FILE = "files/cmux-review-backend"


def allowed(value: str) -> str:
    """No raw URL in a diagnostic, including a malformed or credential-bearing one."""
    try:
        if not value or not value.isascii() or len(value) > 2048 or any(ord(x) <= 32 or ord(x) == 127 for x in value):
            raise ValueError()
        spec = importlib.util.spec_from_file_location("cmux_review_backend", REVIEW_MAC)
        if not spec or not spec.loader:
            raise ValueError()
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        origin = module.backend_origin(value)
        if value.lower().startswith("https:") and value.lower().removesuffix("/") != origin:
            raise ValueError()
        preview = re.fullmatch(r"https://cmux-api-preview-([0-9]+)\.debussy\.workers\.dev", origin)
        if preview and not 1 <= int(preview.group(1)) <= 4_294_967_295:
            raise ValueError()
        return origin
    except (OSError, ValueError, TypeError, AttributeError, ImportError, UnicodeError):
        raise Problem("Choose dev, preview-N, tag-stack, or a permitted bare HTTPS development origin.") from None


def _stack(operation: str, tag: str, *, public=False) -> str:
    try:
        result = subprocess.run([str(STACK), operation, "--tag", tag, *(["--public"] if public else [])],
                                cwd=ROOT, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                timeout=600 if operation == "up" else 35, env=tool_environment())
        if not result.returncode:
            return result.stdout.strip().splitlines()[-1] if operation == "url" else ""
    except (OSError, UnicodeError, subprocess.SubprocessError, IndexError):
        pass
    raise Problem("Could not resolve this tag's development stack. Check cloud-dev-stack.sh or use --backend dev.")


def resolve(value: str, tag: str, *, start=False) -> str:
    if not tag:
        raise Problem("A backend override requires an isolated dev tag.")
    package_for(tag)
    if value in ("tag-stack", "tag-stack-public"):
        if start:
            _stack("up", tag)
        return allowed(_stack("url", tag, public=value.endswith("-public")))
    if start:
        raise Problem("--start-stack requires --backend tag-stack or tag-stack-public.")
    if value == "default":
        return ""
    return allowed(value)


def configure(device: Target, tag: str, origin: str) -> None:
    """Persist just a public origin. The next regular cold launch reads it."""
    if not tag or (origin and origin != allowed(origin)):
        raise Problem("Unexpected development backend or package.")
    package = package_for(tag)
    device.check()
    if device.current_user() != "0":
        raise Problem("Review backends require the primary Android user.")
    device.shell("run-as", package, "id", timeout=15)
    device.shell("am", "force-stop", "--user", "0", package, timeout=30)
    if device.current_user() != "0":
        raise Problem("Android user changed before configuring the backend.")
    if not origin:
        device.shell("run-as", package, "rm", "-f", FILE)
        return
    temp = f"{FILE}.{secrets.token_hex(12)}"
    # Android app files live inside the app sandbox. Use a new private name,
    # check the exact data, and replace atomically. Never use shared storage.
    device.shell("run-as", package, "mkdir", "-p", "files")
    try:
        writer = shlex.quote('umask 077; set -C; cat >"$1"')
        device.invoke("shell", "-T", "run-as", package, "sh", "-c", writer, "cmux-backend", temp,
                      stdin=origin.encode(), timeout=15)
        device.shell("run-as", package, "chmod", "600", temp)
        digest = device.shell("run-as", package, "sha256sum", temp).split()
        if (not digest or digest[0] != hashlib.sha256(origin.encode()).hexdigest()
                or device.current_user() != "0"):
            raise Problem("Development backend verification failed.")
        device.shell("run-as", package, "mv", "-f", temp, FILE)
    finally:
        device.shell("run-as", package, "rm", "-f", temp)

