"""Names shared by the Android review, debug switch, and evidence commands."""
from __future__ import annotations

import re
import xml.etree.ElementTree as ET

ANDROID = "{http://schemas.android.com/apk/res/android}"

NAMESPACE = "dev.cmux.android"
ICON_CHOICES = ("Automatic", "Light", "Dark", "Mono", "Tinted", "TintedDark", "Clear", "ClearDark")
LAUNCHERS = {NAMESPACE + ".MainActivity", *(NAMESPACE + ".Launcher" + style for style in ICON_CHOICES)}
# The untagged debug build already owns dev:android-parity.
RESERVED_TAGS = frozenset({"default", "dev", "demo", "prod", "android-parity"})


def package_for(tag: str | None) -> str:
    """Match mobile-attach.sh and Gradle. Never silently canonicalize aliases."""
    if tag is None:
        return NAMESPACE
    if (not isinstance(tag, str) or len(tag) > 64 or tag in RESERVED_TAGS
            or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", tag)):
        raise ValueError("Choose a unique tag of up to 64 lowercase letters, digits and single interior "
                         "dashes. Reserved tags are " + ", ".join(sorted(RESERVED_TAGS)) + ".")
    return NAMESPACE + ".t" + tag.replace("-", "_")


def verify_manifest(source: str, *, release: bool) -> None:
    """Examine the packaged manifest, including declarations merged from libraries."""
    root = ET.fromstring(source)
    package = root.get("package", "")
    if package != NAMESPACE:
        tag = package.removeprefix(NAMESPACE + ".t").replace("_", "-")
        if release or not package.startswith(NAMESPACE + ".t") or package != package_for(tag):
            raise ValueError("Unexpected application ID")
    app = root.find("application")
    if app is None or app.get(ANDROID + "debuggable", "false") != str(not release).lower():
        raise ValueError("Incorrect APK debug flag")
    if (app.get(ANDROID + "allowBackup") != "false" or app.get(ANDROID + "usesCleartextTraffic") != "false"
            or not app.get(ANDROID + "networkSecurityConfig") or app.get(ANDROID + "testOnly", "false") != "false"):
        raise ValueError("Unexpected application security settings")
    if root.find("instrumentation") is not None:
        raise ValueError("App APK contains instrumentation")
    if any(action.get(ANDROID + "name", "").endswith((".DEBUG_SWITCH", ".DEBUG_REVIEW"))
           for action in app.iter("action")):
        raise ValueError("Developer commands must never be manifest registrations")
    main = NAMESPACE + ".MainActivity"
    if not any(node.get(ANDROID + "name") == main for node in app.findall("activity")):
        raise ValueError("Missing cmux activity")
    enabled = []
    for node in app:
        name = node.get(ANDROID + "name", "")
        if node.tag == "receiver" and node.get(ANDROID + "exported", "false") != "false":
            # Merged SDK receivers require their platform or provider permission.
            if name.startswith(NAMESPACE + ".") or not node.get(ANDROID + "permission"):
                raise ValueError("Exported broadcast receiver")
        if node.tag not in ("activity", "activity-alias"):
            continue
        launcher = [
            f for f in node.findall("intent-filter") if
            any(c.get(ANDROID + "name") == "android.intent.category.LAUNCHER" for c in f.findall("category"))
        ]
        if launcher:
            target = node.get(ANDROID + "targetActivity") if node.tag == "activity-alias" else name
            if (name not in LAUNCHERS or target != main or node.get(ANDROID + "exported") != "true"
                    or not any(action.get(ANDROID + "name") == "android.intent.action.MAIN"
                               for f in launcher for action in f.findall("action"))):
                raise ValueError("Unexpected launcher target")
            if node.get(ANDROID + "enabled", "true") == "true":
                enabled.append(name)
    if enabled not in ([main], [NAMESPACE + ".LauncherAutomatic"]):
        raise ValueError("Expected one enabled default launcher")
