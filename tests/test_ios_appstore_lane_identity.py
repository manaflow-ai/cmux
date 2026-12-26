#!/usr/bin/env python3
"""Behavioral tests for the iOS production App Store lane identity."""

from __future__ import annotations

import base64
from datetime import datetime
import http.server
import json
import os
import plistlib
import re
import shutil
import stat
import ssl
import subprocess
import sys
import tempfile
import textwrap
import threading
import urllib.parse
import zipfile
from pathlib import Path

import git_fixture_env  # noqa: F401  (disables git auto maintenance)


ROOT = Path(__file__).resolve().parents[1]
TEAM_ID = "7WLXT3NR37"
APPSTORE_BUNDLE_ID = "com.cmux.app"
APPSTORE_APP_ID = f"{TEAM_ID}.{APPSTORE_BUNDLE_ID}"
APPSTORE_EXTENSION_BUNDLE_ID = f"{APPSTORE_BUNDLE_ID}.NotificationService"
APPSTORE_EXTENSION_PROFILE_NAME = "cmux App Store Notification Service Distribution"
APPSTORE_CLOUD_VPN_BUNDLE_ID = f"{APPSTORE_BUNDLE_ID}.CloudVPN"
APPSTORE_CLOUD_VPN_PROFILE_NAME = "cmux App Store CloudVPN Distribution"
BETA_BUNDLE_ID = "dev.cmux.app.beta"
BETA_APP_ID = f"{TEAM_ID}.{BETA_BUNDLE_ID}"
CLASSIC_BUNDLE_ID = "dev.cmux.app.classic"
CLASSIC_APP_ID = f"{TEAM_ID}.{CLASSIC_BUNDLE_ID}"
CLASSIC_EXTENSION_BUNDLE_ID = f"{CLASSIC_BUNDLE_ID}.NotificationService"
# A stand-in for the cmux CLASSIC App Store Connect app id (a repository variable).
CLASSIC_ASC_APP_ID = "6799000001"
CLASSIC_MARKETING_VERSION = "1.0.0"
ASC_APP_ID = "6783338052"
ASC_VERSION_ID = "version-1.0.0"
ASC_BUILD_ID = "build-1.0.0"
IDENTITY = f"Apple Distribution: Manaflow, Inc. ({TEAM_ID})"
# The extension profile fixture expires on 2099-01-01; validate it against a
# fixed instant so the test never reads the real clock.
PROFILE_VALIDATION_TIME = "2026-09-19T00:00:00Z"
APPSTORE_MARKETING_VERSION = "1.0.0"
PRODUCTION_RUNTIME_ORIGINS = {
    "CMUXAuthEnvironment": "production",
    "CMUXApiBaseURL": "https://cmux.com",
    "CMUXIrohBrokerBaseURL": "https://cmux.com",
    "CMUXPresenceBaseURL": "https://presence.cmux.dev",
    "CMUXDevTag": "",
}
PRODUCTION_RUNTIME_BUILD_ARGS = (
    "CMUX_IOS_AUTH_ENV=production",
    "CMUX_API_BASE_URL=https://cmux.com",
    "CMUX_IROH_BROKER_BASE_URL=https://cmux.com",
    "CMUX_PRESENCE_BASE_URL=https://presence.cmux.dev",
)
FIXTURE_CERTIFICATE_DER = base64.b64decode(
    "MIIDKTCCAhGgAwIBAgIUEv3LISQuuT8OjxfV//zjFyQ+TzEwDQYJKoZIhvcNAQELBQAwJDEiMCAGA1UEAwwZY211eCBmaXh0dXJlIGRpc3RyaWJ1dGlvbjAeFw0yNjA5MTkwMDI2NDRaFw0zNjA5MTYwMDI2NDRaMCQxIjAgBgNVBAMMGWNtdXggZml4dHVyZSBkaXN0cmlidXRpb24wggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCq2ClWbIuXTvS8Wm8d0LhDZZO494nA3XaVzYi3iutZDsuHCio6GslN9cGuDwI3thY71rCE5D+81bECHdK8yoKt5/rYhRySYXSxbqROO9ZgX8DxN++ewqr/yhG26rKczv0e4t09L26WKhlazM6Cyy5SkAOXcI34YcE3bXpTWjcvlf7QxikBNSTfuqRNYTaffBZgtwoocwlmhsOPjTwqbdWwUv2qEUChQ+N6Ucc4b2FI+4tFXIwiNlsQ/xZR5DxdxUj4GlzuD3V8yZpNSbkIaG5iosSLb3GN5KqTCBpfv95BLoi1lTCckTbp7gRGfeYaat/j2dQjyMRm1S1x9j85pCVxAgMBAAGjUzBRMB0GA1UdDgQWBBSV62e0TWExHARtKtzP1un//R8/BTAfBgNVHSMEGDAWgBSV62e0TWExHARtKtzP1un//R8/BTAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQB1VIgPD8AydYQYK/u7vcYT2ThTbINE7IAqIReBd5mO71HhRIYb9zGKPULLRUFXEdCVUt8dujiLDzNtwz4tWsOvftKD0K1anjCQIg/jJNt5nwFjhfyGq99Uf9WsQuyaq6cLpHopz55awc8N0vjnCYBTzhjnVUgcZLErIOGtVs0VAB9+NyjIQwOMEFcNZZPBiaeen3Sac3aw1yTS69CYgH7hwBElNcTqH25yFRszd792HnJj/cPVqCmqQ77rxNOkS1EXtb8cAADG7IfI3iwQaqOFkY1JXpZ+HkBJS2ZHskeN54QEBeM0N4hGveK/8BhILfcJe7hbHxf19v+ecEpu9Bft"
)

FAILURES: list[str] = []


def _check(condition: bool, message: str) -> None:
    if condition:
        print(f"ok: {message}")
    else:
        FAILURES.append(message)
        print(f"FAIL: {message}")


def _plist_bytes(value: object) -> bytes:
    return plistlib.dumps(value, fmt=plistlib.FMT_XML)


def _profile_plist(
    bundle_id: str = APPSTORE_BUNDLE_ID,
    name: str = "cmux App Store Distribution Test",
    uuid: str = "00000000-0000-0000-0000-000000000001",
) -> dict[str, object]:
    app_id = f"{TEAM_ID}.{bundle_id}"
    return {
        "Name": name,
        "UUID": uuid,
        "ExpirationDate": datetime(2099, 1, 1),
        "DeveloperCertificates": [FIXTURE_CERTIFICATE_DER],
        "Entitlements": {
            "application-identifier": app_id,
            "com.apple.developer.team-identifier": TEAM_ID,
            "get-task-allow": False,
            "aps-environment": "production",
            "com.apple.developer.usernotifications.time-sensitive": True,
            "com.apple.developer.applesignin": ["Default"],
            "com.apple.developer.networking.networkextension": ["packet-tunnel-provider", "hotspot-provider"],
            "keychain-access-groups": [app_id],
        },
    }


def _appstore_app_profile_plist() -> dict[str, object]:
    profile = _profile_plist()
    entitlements = profile["Entitlements"]
    assert isinstance(entitlements, dict)
    # Like the real App Store app profile: the Network Extensions capability
    # the host app needs to save and start the CloudVPN packet tunnel.
    entitlements["com.apple.developer.networking.networkextension"] = [
        "app-proxy-provider",
        "packet-tunnel-provider",
        "hotspot-provider",
    ]
    return profile


def _extension_profile_plist() -> dict[str, object]:
    profile = _profile_plist(
        APPSTORE_EXTENSION_BUNDLE_ID,
        APPSTORE_EXTENSION_PROFILE_NAME,
        "00000000-0000-0000-0000-000000000003",
    )
    entitlements = profile["Entitlements"]
    assert isinstance(entitlements, dict)
    # The real App Store extension profile authorizes a wildcard keychain
    # group. The exported extension still has to claim the host's exact group.
    entitlements["keychain-access-groups"] = [f"{TEAM_ID}.*", "com.apple.token"]
    entitlements["com.apple.security.application-groups"] = []
    return profile


def _cloud_vpn_profile_plist() -> dict[str, object]:
    profile = _profile_plist(
        APPSTORE_CLOUD_VPN_BUNDLE_ID,
        APPSTORE_CLOUD_VPN_PROFILE_NAME,
        "00000000-0000-0000-0000-000000000005",
    )
    entitlements = profile["Entitlements"]
    assert isinstance(entitlements, dict)
    entitlements.pop("aps-environment", None)
    entitlements.pop("com.apple.developer.usernotifications.time-sensitive", None)
    entitlements["keychain-access-groups"] = [f"{TEAM_ID}.*", "com.apple.token"]
    entitlements["com.apple.developer.networking.networkextension"] = [
        "app-proxy-provider",
        "packet-tunnel-provider",
    ]
    # Like the real App Store CloudVPN profile: a team wildcard that the signed
    # extension narrows to the host app's exact group.
    entitlements["keychain-access-groups"] = [f"{TEAM_ID}.*", "com.apple.token"]
    return profile


def _write_executable(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def _install_fake_tools(fakebin: Path) -> None:
    fakebin.mkdir(parents=True, exist_ok=True)
    common = f"""
import os
import plistlib
from pathlib import Path

TEAM_ID = {TEAM_ID!r}
APPSTORE_BUNDLE_ID = {APPSTORE_BUNDLE_ID!r}
APPSTORE_APP_ID = {APPSTORE_APP_ID!r}
APPSTORE_EXTENSION_BUNDLE_ID = {APPSTORE_EXTENSION_BUNDLE_ID!r}
APPSTORE_EXTENSION_APP_ID = TEAM_ID + "." + APPSTORE_EXTENSION_BUNDLE_ID
APPSTORE_EXTENSION_PROFILE_NAME = {APPSTORE_EXTENSION_PROFILE_NAME!r}
APPSTORE_CLOUD_VPN_BUNDLE_ID = {APPSTORE_CLOUD_VPN_BUNDLE_ID!r}
APPSTORE_CLOUD_VPN_PROFILE_NAME = {APPSTORE_CLOUD_VPN_PROFILE_NAME!r}
BETA_BUNDLE_ID = {BETA_BUNDLE_ID!r}
BETA_APP_ID = {BETA_APP_ID!r}
IDENTITY = {IDENTITY!r}

def plist_bytes(value):
    return plistlib.dumps(value, fmt=plistlib.FMT_XML)

def write_plist(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plist_bytes(value))

APPSTORE_PROFILE = plistlib.loads({_plist_bytes(_appstore_app_profile_plist())!r})
BETA_PROFILE = plistlib.loads({_plist_bytes(_profile_plist(BETA_BUNDLE_ID, "cmux Beta Distribution Test", "00000000-0000-0000-0000-000000000002"))!r})
EXTENSION_PROFILE = plistlib.loads({_plist_bytes(_extension_profile_plist())!r})
APPSTORE_CLOUD_VPN_PROFILE = plistlib.loads({_plist_bytes(_cloud_vpn_profile_plist())!r})
BETA_EXTENSION_PROFILE = plistlib.loads({_plist_bytes(_profile_plist(BETA_BUNDLE_ID + ".NotificationServiceV2", "cmux Beta Notification Service Distribution", "00000000-0000-0000-0000-000000000004"))!r})
BETA_EXTENSION_PROFILE["Entitlements"]["keychain-access-groups"] = [TEAM_ID + ".*"]
FIXTURE_CERTIFICATE = {ssl.DER_cert_to_PEM_cert(FIXTURE_CERTIFICATE_DER)!r}

def profile_for_bundle(bundle_id):
    if bundle_id == BETA_BUNDLE_ID:
        source = BETA_PROFILE
    elif bundle_id == BETA_BUNDLE_ID + ".NotificationServiceV2":
        source = BETA_EXTENSION_PROFILE
    elif bundle_id == APPSTORE_EXTENSION_BUNDLE_ID:
        source = EXTENSION_PROFILE
    elif bundle_id == APPSTORE_CLOUD_VPN_BUNDLE_ID:
        source = APPSTORE_CLOUD_VPN_PROFILE
    elif bundle_id and bundle_id != APPSTORE_BUNDLE_ID and not bundle_id.endswith((".NotificationService", ".CloudVPN")):
        # Another App Store record (cmux CLASSIC): the same capabilities,
        # bound to its own app id and keychain group.
        source = dict(APPSTORE_PROFILE)
        source["Entitlements"] = dict(APPSTORE_PROFILE["Entitlements"])
        source["Entitlements"]["application-identifier"] = f"{{TEAM_ID}}.{{bundle_id}}"
        source["Entitlements"]["keychain-access-groups"] = [f"{{TEAM_ID}}.{{bundle_id}}"]
    else:
        source = APPSTORE_PROFILE
    if os.environ.get("CMUX_FAKE_PROFILE_MISSING_TIME_SENSITIVE") != "1":
        return source
    profile = dict(source)
    profile["Entitlements"] = dict(source["Entitlements"])
    profile["Entitlements"].pop("com.apple.developer.usernotifications.time-sensitive", None)
    return profile

def bundle_id_for_target(path):
    target = Path(path)
    info = target / "Info.plist" if target.is_dir() else target
    try:
        value = plistlib.loads(info.read_bytes()).get("CFBundleIdentifier", "")
    except Exception:
        value = ""
    return value or APPSTORE_BUNDLE_ID

def entitlements_for_bundle(bundle_id):
    if bundle_id.endswith((".NotificationService", ".NotificationServiceV2")):
        # This is the broken exported artifact: the extension profile is
        # embedded, but the extension signature claims no keychain group.
        return {{
            "application-identifier": f"{{TEAM_ID}}.{{bundle_id}}",
            "com.apple.developer.team-identifier": TEAM_ID,
            "get-task-allow": False,
        }}
    entitlements = dict(profile_for_bundle(bundle_id)["Entitlements"])
    if bundle_id.endswith(".CloudVPN"):
        entitlements["application-identifier"] = f"{{TEAM_ID}}.{{bundle_id}}"
        entitlements.pop("com.apple.developer.networking.networkextension", None)
        entitlements["keychain-access-groups"] = []
    override_group = os.environ.get("CMUX_FAKE_SIGNED_KEYCHAIN_GROUP")
    if override_group:
        entitlements["keychain-access-groups"] = [override_group]
    return entitlements
"""

    _write_executable(
        fakebin / "PlistBuddy",
        """#!/usr/bin/env python3
import plistlib
import sys
from pathlib import Path


def load(path):
    p = Path(path)
    if not p.exists() or p.stat().st_size == 0:
        return {}
    return plistlib.loads(p.read_bytes())


def save(path, value):
    Path(path).write_bytes(plistlib.dumps(value, fmt=plistlib.FMT_XML))


def parts(path):
    return [part for part in path.split(":") if part]


def get(root, path):
    current = root
    for part in parts(path):
        if isinstance(current, list):
            current = current[int(part)]
        else:
            current = current[part]
    return current


def set_value(root, path, value):
    keys = parts(path)
    current = root
    for key in keys[:-1]:
        current = current.setdefault(key, {})
    current[keys[-1]] = value


args = sys.argv[1:]
if args[:1] != ["-c"] or len(args) < 3:
    raise SystemExit(1)

command = args[1]
plist_path = args[2]
plist = load(plist_path)

if command.startswith("Print "):
    value = get(plist, command.removeprefix("Print ").strip())
    if isinstance(value, (dict, list)):
        sys.stdout.buffer.write(plistlib.dumps(value, fmt=plistlib.FMT_XML))
    elif isinstance(value, bool):
        # Match /usr/libexec/PlistBuddy exactly. Python's default `True` /
        # `False` spelling would make the signing gate fail only in tests.
        print("true" if value else "false")
    else:
        print(value)
    raise SystemExit(0)

if command.startswith("Set "):
    # Match /usr/libexec/PlistBuddy: Set only updates an existing entry.
    _, key_path, raw_value = (command.split(" ", 2) + [""])[:3]
    keys = parts(key_path)
    current = plist
    try:
        for key in keys[:-1]:
            current = current[int(key)] if isinstance(current, list) else current[key]
        if isinstance(current, list):
            current[int(keys[-1])] = raw_value
        elif keys[-1] in current:
            current[keys[-1]] = raw_value
        else:
            raise KeyError(keys[-1])
    except (KeyError, IndexError, ValueError):
        raise SystemExit(1)
    save(plist_path, plist)
    raise SystemExit(0)

if command.startswith("Add "):
    _, key_path, value_type, raw_value = (command.split(" ", 3) + [""])[:4]
    if value_type == "dict":
        value = {}
    elif value_type == "string":
        value = raw_value
    else:
        raise SystemExit(1)
    set_value(plist, key_path, value)
    save(plist_path, plist)
    raise SystemExit(0)

if command.startswith("Merge "):
    source = load(command.removeprefix("Merge ").strip())
    if isinstance(source, dict) and isinstance(plist, dict):
        for key, value in source.items():
            plist.setdefault(key, value)
    save(plist_path, plist)
    raise SystemExit(0)

raise SystemExit(1)
""",
    )

    _write_executable(
        fakebin / "plutil",
        """#!/usr/bin/env python3
import json
import plistlib
import sys
from pathlib import Path


def read_plist(path):
    if path == "-":
        data = sys.stdin.buffer.read()
    else:
        data = Path(path).read_bytes()
    if not data:
        return {}
    return plistlib.loads(data)


def write_plist(path, value):
    Path(path).write_bytes(plistlib.dumps(value, fmt=plistlib.FMT_XML))


def set_value(root, key, value):
    parts = key.split(".")
    current = root
    for part in parts[:-1]:
        current = current.setdefault(part, {})
    current[parts[-1]] = value


args = sys.argv[1:]
if args[:2] == ["-create", "xml1"] and len(args) == 3:
    write_plist(args[2], {})
    raise SystemExit(0)

if args[:1] in (["-insert"], ["-replace"]) and len(args) >= 5:
    key = args[1]
    kind = args[2]
    value_arg = args[3]
    plist_path = args[4]
    plist = read_plist(plist_path)
    if kind == "-string":
        value = value_arg
    elif kind == "-bool":
        value = value_arg.upper() in {"YES", "TRUE", "1"}
    elif kind == "-json":
        value = json.loads(value_arg)
    else:
        raise SystemExit(1)
    set_value(plist, key, value)
    write_plist(plist_path, plist)
    raise SystemExit(0)

if args[:1] == ["-extract"]:
    key = args[1]
    output = args[args.index("-o") + 1]
    source = args[-1]
    value = read_plist(source)[key]
    write_plist(output, value)
    raise SystemExit(0)

if args[:1] == ["-lint"] and len(args) == 2:
    read_plist(args[1])
    raise SystemExit(0)

if args[:1] == ["-p"] and len(args) == 2:
    print(json.dumps(read_plist(args[1]), sort_keys=True))
    raise SystemExit(0)

raise SystemExit(1)
""",
    )

    _write_executable(
        fakebin / "xcodebuild",
        f"""#!/usr/bin/env python3
import json
import os
import plistlib
import shutil
import sys
import zipfile
from pathlib import Path
{common}

args = sys.argv[1:]
Path(os.environ["CMUX_FAKE_XCODEBUILD_LOG"]).open("a", encoding="utf-8").write(json.dumps(args) + "\\n")

def after(flag):
    try:
        return args[args.index(flag) + 1]
    except (ValueError, IndexError):
        return ""

def setting(prefix):
    for arg in args:
        if arg.startswith(prefix):
            return arg[len(prefix):]
    return ""

if "archive" in args:
    archive = Path(after("-archivePath"))
    # Release.xcconfig derives PRODUCT_BUNDLE_IDENTIFIER from the app-target
    # variable. The lane must override the app target without renaming the
    # notification extension (#12935).
    # ios/Config/Release.xcconfig derives the app target's
    # PRODUCT_BUNDLE_IDENTIFIER from CMUX_APP_BUNDLE_IDENTIFIER; retain the
    # legacy setting as a fixture fallback for older lane invocations.
    bundle_id = setting("CMUX_APP_BUNDLE_IDENTIFIER=") or setting("PRODUCT_BUNDLE_IDENTIFIER=")
    build_number = setting("CURRENT_PROJECT_VERSION=") or "1"
    marketing_version = setting("MARKETING_VERSION=") or {BETA_MARKETING_VERSION!r}
    crash_reporting_enabled = setting("CMUX_CRASH_REPORTING_ENABLED=") or "YES"
    app = archive / "Products" / "Applications" / "cmux.app"
    write_plist(
        archive / "Info.plist",
        {{
            "ApplicationProperties": {{
                "CFBundleIdentifier": bundle_id,
                "CFBundleVersion": build_number,
                "CFBundleShortVersionString": marketing_version,
            }}
        }},
    )
    write_plist(
        app / "Info.plist",
        {{
            "CFBundleExecutable": "cmux",
            "CFBundleIdentifier": bundle_id,
            "CFBundleVersion": build_number,
            "CFBundleShortVersionString": marketing_version,
            "CMUXAuthEnvironment": "production",
            "CMUXApiBaseURL": "https://cmux.com",
            "CMUXIrohBrokerBaseURL": "https://cmux.com",
            "CMUXPresenceBaseURL": "https://presence.cmux.dev",
            "CMUXCrashReportingEnabled": crash_reporting_enabled,
            "CMUXAuthEnvironment": setting("CMUX_IOS_AUTH_ENV=") or "production",
            "CMUXApiBaseURL": setting("CMUX_API_BASE_URL=") or "https://cmux.com",
            "CMUXIrohBrokerBaseURL": setting("CMUX_IROH_BROKER_BASE_URL=") or "https://cmux.com",
            "CMUXPresenceBaseURL": setting("CMUX_PRESENCE_BASE_URL=") or "https://presence.cmux.dev",
            "CMUXDevTag": setting("CMUX_DEV_TAG="),
            "CMUXAppStoreBuild": setting("CMUX_APPSTORE_BUILD="),
            # A manual archive builds with code signing disabled, so
            # $(AppIdentifierPrefix) expands to "" and the group bakes as the
            # bare bundle id, the exact mis-bake that made TestFlight builds
            # keychain-dead. The lane must correct it before codesign.
            "CMUXKeychainAccessGroup": bundle_id,
        }},
    )
    extension = app / "PlugIns" / "NotificationService.appex"
    write_plist(
        extension / "Info.plist",
        {{
            "CFBundleIdentifier": setting("CMUX_NOTIFICATION_SERVICE_BUNDLE_IDENTIFIER=") or f"{{bundle_id}}.NotificationService",
            "CMUXHostBundleIdentifier": bundle_id,
            "CMUXKeychainAccessGroup": bundle_id,
        }},
    )
    cloud_vpn = app / "PlugIns" / "CloudVPN.appex"
    write_plist(
        cloud_vpn / "Info.plist",
        {{
            "CFBundleIdentifier": f"{{bundle_id}}.CloudVPN",
        }},
    )
    # upload-testflight.sh refuses archives without dSYM bundles.
    (archive / "dSYMs" / "cmux.app.dSYM" / "Contents").mkdir(parents=True, exist_ok=True)
    sys.exit(0)

if "-exportArchive" in args:
    archive = Path(after("-archivePath"))
    export_path = Path(after("-exportPath"))
    export_options = Path(after("-exportOptionsPlist"))
    shutil.copyfile(export_options, os.environ["CMUX_FAKE_EXPORT_OPTIONS_COPY"])
    export_options_data = plistlib.loads(export_options.read_bytes())
    export_profiles = export_options_data.get("provisioningProfiles", {{}})
    app_info = next((archive / "Products" / "Applications").glob("*.app/Info.plist"))
    archived_info = plistlib.loads(app_info.read_bytes())
    bundle_id = archived_info["CFBundleIdentifier"]
    payload_root = export_path / "Payload"
    app = payload_root / "cmux.app"
    write_plist(app / "Info.plist", archived_info)
    archived_plugins = app_info.parent / "PlugIns"
    for archived_extension in sorted(archived_plugins.glob("*.appex")):
        shutil.copytree(archived_extension, app / "PlugIns" / archived_extension.name)
    extension = app / "PlugIns" / "NotificationService.appex"
    write_plist(
        extension / "Info.plist",
        {{
            "CFBundleIdentifier": plistlib.loads((app_info.parent / "PlugIns" / "NotificationService.appex" / "Info.plist").read_bytes())["CFBundleIdentifier"],
            "CMUXHostBundleIdentifier": bundle_id,
            "CMUXKeychainAccessGroup": bundle_id,
        }},
    )
    cloud_vpn = app / "PlugIns" / "CloudVPN.appex"
    # Keep a CloudVPN directory in the fake export even when the App Store
    # export options omit its profile. This models a stale exporter artifact so
    # the lane's post-export strip is exercised instead of making the test pass
    # only because the fixture silently omitted the extension.
    if (
        bundle_id == APPSTORE_BUNDLE_ID or f"{{bundle_id}}.CloudVPN" in export_profiles
    ) and not cloud_vpn.exists():
        write_plist(
            cloud_vpn / "Info.plist",
            {{
                "CFBundleIdentifier": f"{{bundle_id}}.CloudVPN",
            }},
        )
    if os.environ.get("CMUX_FAKE_EMBED_INVALID_FRAMEWORK_SHELL") == "1":
        write_plist(
            app / "Frameworks" / "Iroh.framework" / "Info.plist",
            {{
                "CFBundleIdentifier": "computer.iroh.Iroh",
                "CFBundlePackageType": "FMWK",
            }},
        )
    if os.environ.get("CMUX_FAKE_INCLUDE_NOTIFICATION_EXTENSION") == "1":
        extension = app / "PlugIns" / "NotificationService.appex"
        write_plist(
            extension / "Info.plist",
            {{"CFBundleIdentifier": BETA_BUNDLE_ID + ".NotificationServiceV2"}},
        )
        (extension / "embedded.mobileprovision").write_text(
            "beta extension profile", encoding="utf-8"
        )
    profile_marker = "beta profile" if bundle_id == BETA_BUNDLE_ID else "fake profile"
    (app / "embedded.mobileprovision").write_text(profile_marker, encoding="utf-8")
    (extension / "embedded.mobileprovision").write_text("extension profile", encoding="utf-8")
    if cloud_vpn.exists():
        (cloud_vpn / "embedded.mobileprovision").write_text("cloud vpn profile", encoding="utf-8")
        write_plist(cloud_vpn / "FakeSignedEntitlements.plist", entitlements_for_bundle(f"{{bundle_id}}.CloudVPN"))
    # upload-testflight.sh refuses IPAs without Symbols/*.symbols.
    symbols_root = export_path / "Symbols"
    symbols_root.mkdir(parents=True, exist_ok=True)
    (symbols_root / "cmux.symbols").write_text("fake symbols", encoding="utf-8")
    ipa = export_path / "cmux.ipa"
    ipa.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(ipa, "w") as zf:
        for item in payload_root.rglob("*"):
            zf.write(item, item.relative_to(export_path))
        for item in symbols_root.rglob("*"):
            zf.write(item, item.relative_to(export_path))
    sys.exit(0)

sys.exit(0)
""",
    )

    _write_executable(
        fakebin / "codesign",
        f"""#!/usr/bin/env python3
import plistlib
import shutil
import sys
{common}

args = sys.argv[1:]
if "--verify" in args:
    sys.exit(0)
if "-d" in args and "--entitlements" in args:
    bundle_id = bundle_id_for_target(args[-1])
    target = Path(args[-1])
    marker = target / "FakeSignedEntitlements.plist" if target.is_dir() else None
    entitlements = (
        plistlib.loads(marker.read_bytes())
        if marker is not None and marker.exists()
        else entitlements_for_bundle(bundle_id)
    )
    if bundle_id.endswith(".CloudVPN") and os.environ.get("CMUX_FAKE_VPN_EMPTY_SIGNED_GROUP") == "1":
        entitlements["keychain-access-groups"] = []
    if bundle_id in (APPSTORE_BUNDLE_ID, BETA_BUNDLE_ID) and os.environ.get("CMUX_FAKE_HOST_MISSING_PACKET_TUNNEL") == "1":
        entitlements.pop("com.apple.developer.networking.networkextension", None)
    if bundle_id in (APPSTORE_BUNDLE_ID, BETA_BUNDLE_ID) and os.environ.get("CMUX_FAKE_HOST_HOTSPOT_PROVIDER") == "1":
        entitlements.setdefault("com.apple.developer.networking.networkextension", []).append("hotspot-provider")
    sys.stdout.buffer.write(plist_bytes(entitlements))
    sys.exit(0)
if "--force" in args:
    target = Path(args[-1])
    if "--entitlements" in args and target.is_dir():
        source = Path(args[args.index("--entitlements") + 1])
        shutil.copyfile(source, target / "FakeSignedEntitlements.plist")
        override_group = os.environ.get("CMUX_FAKE_SIGNED_KEYCHAIN_GROUP")
        if override_group and target.name.endswith(".app"):
            entitlements = plistlib.loads((target / "FakeSignedEntitlements.plist").read_bytes())
            entitlements["keychain-access-groups"] = [override_group]
            (target / "FakeSignedEntitlements.plist").write_bytes(plist_bytes(entitlements))
        if os.environ.get("CMUX_FAKE_SIGNED_NO_PACKET_TUNNEL") == "1" and target.name.endswith(".app"):
            entitlements = plistlib.loads((target / "FakeSignedEntitlements.plist").read_bytes())
            entitlements["com.apple.developer.networking.networkextension"] = ["app-proxy-provider"]
            (target / "FakeSignedEntitlements.plist").write_bytes(plist_bytes(entitlements))
    sys.exit(0)
sys.exit(0)
""",
    )

    _write_executable(
        fakebin / "security",
        f"""#!/usr/bin/env python3
import copy
import plistlib
import sys
from pathlib import Path
{common}
LEGACY_PROFILE = copy.deepcopy(APPSTORE_PROFILE)
LEGACY_PROFILE["Entitlements"] = dict(APPSTORE_PROFILE["Entitlements"])
LEGACY_PROFILE["Entitlements"]["application-identifier"] = f"{{TEAM_ID}}.com.cmuxterm.app"
LEGACY_PROFILE["Entitlements"]["keychain-access-groups"] = [f"{{TEAM_ID}}.com.cmuxterm.app"]

args = sys.argv[1:]
if args[:3] == ["find-identity", "-v", "-p"]:
    print(f'  1) ABCDEF "{{IDENTITY}}"')
    sys.exit(0)
if len(args) >= 2 and args[0] == "cms" and args[1] == "-D":
    profile = profile_for_bundle(os.environ.get("CMUX_FAKE_APP_BUNDLE_ID") or APPSTORE_BUNDLE_ID)
    if "-i" in args:
        source = Path(args[args.index("-i") + 1])
        if source.exists():
            body = source.read_bytes()
            if b"legacy profile" in body:
                profile = LEGACY_PROFILE
            elif b"beta profile" in body:
                profile = profile_for_bundle(BETA_BUNDLE_ID)
            elif b"beta extension profile" in body:
                profile = BETA_EXTENSION_PROFILE
            elif b"cloud vpn profile" in body:
                profile = copy.deepcopy(APPSTORE_CLOUD_VPN_PROFILE)
                if os.environ.get("CMUX_FAKE_VPN_UNAUTHORIZED_GROUP") == "1":
                    profile["Entitlements"]["keychain-access-groups"] = [TEAM_ID + ".unrelated.*"]
                try:
                    cloud_vpn_info = source.parent / "Info.plist"
                    cloud_vpn_bundle_id = plistlib.loads(cloud_vpn_info.read_bytes()).get(
                        "CFBundleIdentifier", ""
                    )
                    profile["Entitlements"] = dict(profile["Entitlements"])
                    profile["Entitlements"]["application-identifier"] = f"{{TEAM_ID}}.{{cloud_vpn_bundle_id}}"
                except (OSError, plistlib.InvalidFileException):
                    pass
            elif b"extension profile" in body:
                profile = copy.deepcopy(EXTENSION_PROFILE)
                try:
                    extension_info = source.parent / "Info.plist"
                    extension_bundle_id = plistlib.loads(extension_info.read_bytes()).get(
                        "CFBundleIdentifier", ""
                    )
                    profile["Entitlements"] = dict(profile["Entitlements"])
                    profile["Entitlements"]["application-identifier"] = f"{{TEAM_ID}}.{{extension_bundle_id}}"
                except (OSError, plistlib.InvalidFileException):
                    pass
    sys.stdout.buffer.write(plist_bytes(profile))
    sys.exit(0)
if args and args[0] == "find-certificate":
    sys.stdout.write(FIXTURE_CERTIFICATE)
    sys.exit(0)
sys.exit(0)
""",
    )

    _write_executable(
        fakebin / "asc",
        """#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

log = os.environ.get("CMUX_FAKE_ASC_LOG")
if log:
    Path(log).open("a", encoding="utf-8").write(json.dumps(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
if "--help" in args:
    # asc 5 names the build selector --build-id; the Homebrew asc 2.x bottle
    # that CI runners install still names it --build.
    flag = os.environ.get("CMUX_FAKE_ASC_BUILD_FLAG", "--build-id")
    print("FLAGS")
    print(f"  {flag:<14} Build ID to attach")
    sys.exit(0)

if args[:2] == ["apps", "view"]:
    app_id = args[args.index("--id") + 1]
    print(json.dumps({
        "data": {
            "id": app_id,
            "attributes": {
                "bundleId": os.environ.get("CMUX_FAKE_ASC_APP_BUNDLE_ID", "com.cmux.app")
            }
        }
    }))
    sys.exit(0)

if args[:2] == ["versions", "list"]:
    print(json.dumps({"data": [{"id": "version-1.0.0"}]}))
    sys.exit(0)

sys.exit(0)
""",
    )


def _base_env(tmp: Path, fakebin: Path) -> dict[str, str]:
    tmp.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env["PATH"] = f"{fakebin}{os.pathsep}{env.get('PATH', '')}"
    for key in (
        "ASC_APP_ID",
        "IOS_APPSTORE_APP_ID",
        "IOS_APPSTORE_BUNDLE_ID",
        "IOS_APPSTORE_BUNDLE_IDENTIFIER",
        "IOS_CLASSIC_BUNDLE_ID",
        "CMUX_FAKE_APP_BUNDLE_ID",
        "CMUX_IOS_ALLOW_CLASSIC_APPSTORE_UPLOAD",
    ):
        env.pop(key, None)
    env["CMUX_FAKE_XCODEBUILD_LOG"] = str(tmp / "xcodebuild.jsonl")
    env["CMUX_FAKE_EXPORT_OPTIONS_COPY"] = str(tmp / "ExportOptions.plist")
    env["CMUX_FAKE_ASC_LOG"] = str(tmp / "asc.jsonl")
    env["IOS_DISTRIBUTION_IDENTITY"] = IDENTITY
    # Manual App Store export maps the notification extension to its own
    # profile; the lane refuses to export without this name.
    # A manual App Store export maps the notification extension to its own
    # profile (#12935); the lane refuses to export without the name.
    env["IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_NAME"] = APPSTORE_EXTENSION_PROFILE_NAME
    env["IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"extension profile").decode()
    env["IOS_APPSTORE_ENABLE_CLOUD_VPN"] = "0"
    env["IOS_APPSTORE_CLOUD_VPN_PROVISIONING_PROFILE_NAME"] = APPSTORE_CLOUD_VPN_PROFILE_NAME
    env["IOS_APPSTORE_CLOUD_VPN_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"cloud vpn profile").decode()
    env["IOS_BETA_EXTENSION_PROVISIONING_PROFILE_NAME"] = "cmux Beta Notification Service Distribution"
    env["IOS_BETA_CLOUD_VPN_PROVISIONING_PROFILE_NAME"] = "cmux Beta CloudVPN Distribution"
    # Profile expiry is validated against this fixed instant, not the real clock.
    env["IOS_APPSTORE_PROFILE_VALIDATION_TIME"] = PROFILE_VALIDATION_TIME
    env["PLISTBUDDY"] = str(fakebin / "PlistBuddy")
    return env


def test_verify_ios_release_origins_does_not_trust_plistbuddy_override(
    tmp: Path, fakebin: Path
) -> None:
    app = tmp / "app"
    app.mkdir(parents=True, exist_ok=True)
    (app / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "com.cmux.app",
                "CMUXAuthEnvironment": "production",
                "CMUXApiBaseURL": "https://cmux.com",
                "CMUXIrohBrokerBaseURL": "https://cmux-staging.vercel.app",
                "CMUXPresenceBaseURL": "https://presence.cmux.dev",
                "CMUXDevTag": "",
            }
        )
    )
    override = fakebin / "PlistBuddy-override"
    _write_executable(
        override,
        """#!/bin/sh
case "$2" in
  "Print :CFBundleIdentifier") echo "com.cmux.app" ;;
  "Print :CMUXAuthEnvironment") echo "production" ;;
  "Print :CMUXApiBaseURL") echo "https://cmux.com" ;;
  "Print :CMUXIrohBrokerBaseURL") echo "https://cmux.com" ;;
  "Print :CMUXPresenceBaseURL") echo "https://presence.cmux.dev" ;;
  "Print :CMUXDevTag") exit 1 ;;
  *) exit 1 ;;
esac
""",
    )
    env = _base_env(tmp, fakebin)
    env["PLISTBUDDY"] = str(override)
    result = _run(
        [
            "bash",
            str(ROOT / "scripts" / "lib" / "verify-ios-release-origins.sh"),
            "--app",
            str(app),
        ],
        env=env,
        tmp=tmp,
    )
    _check(
        result.returncode != 0,
        "production origin verifier ignores an untrusted PlistBuddy override",
    )


def _asc_upload_env(tmp: Path, fakebin: Path) -> dict[str, str]:
    env = _base_env(tmp, fakebin)
    env["ASC_APP_ID"] = ASC_APP_ID
    env["ASC_API_KEY_ID"] = "KEY123"
    env["ASC_API_ISSUER_ID"] = "ISSUER123"
    env["ASC_API_KEY_P8_BASE64"] = base64.b64encode(b"fake p8").decode()
    return env


def _run(
    args: list[str],
    *,
    env: dict[str, str],
    tmp: Path,
    cwd: Path = ROOT,
    log_failure: bool = True,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        args,
        cwd=cwd,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if log_failure and result.returncode != 0:
        print(result.stdout)
        print(result.stderr, file=sys.stderr)
    return result


def _version_tuple(version: str) -> tuple[int, int, int]:
    parts = [int(part) for part in version.split(".")]
    while len(parts) < 3:
        parts.append(0)
    return parts[0], parts[1], parts[2]


def _bump_patch(version: str) -> str:
    major, minor, patch = _version_tuple(version)
    return f"{major}.{minor}.{patch + 1}"


def _write_fake_archive(path: Path, *, bundle_id: str, build_number: str, marketing_version: str) -> None:
    app = path / "Products" / "Applications" / "cmux.app"
    info = {
        "CFBundleExecutable": "cmux",
        "CFBundleIdentifier": bundle_id,
        "CFBundleVersion": build_number,
        "CFBundleShortVersionString": marketing_version,
        "CMUXAppStoreBuild": "",
        **PRODUCTION_RUNTIME_ORIGINS,
    }
    (path).mkdir(parents=True, exist_ok=True)
    app.mkdir(parents=True, exist_ok=True)
    # upload-testflight.sh refuses archives without dSYM bundles.
    (path / "dSYMs" / "cmux.app.dSYM" / "Contents").mkdir(parents=True, exist_ok=True)
    (path / "Info.plist").write_bytes(
        _plist_bytes(
            {
                "ApplicationProperties": {
                    "CFBundleIdentifier": bundle_id,
                    "CFBundleVersion": build_number,
                    "CFBundleShortVersionString": marketing_version,
                }
            }
        )
    )
    (app / "Info.plist").write_bytes(_plist_bytes(info))
    extension = app / "PlugIns" / "NotificationService.appex"
    extension.mkdir(parents=True)
    suffix = "NotificationServiceV2" if bundle_id == BETA_BUNDLE_ID else "NotificationService"
    (extension / "Info.plist").write_bytes(
        _plist_bytes({"CFBundleIdentifier": f"{bundle_id}.{suffix}"})
    )


def _set_fixture_versions(repo: Path) -> None:
    """Keep test inputs independent of the versions currently being released."""
    config = repo / "ios/Config/Shared.xcconfig"
    text = config.read_text(encoding="utf-8")
    for lane, version in (("BETA", BETA_MARKETING_VERSION), ("APPSTORE", APPSTORE_MARKETING_VERSION)):
        text, count = re.subn(
            rf"^CMUX_IOS_{lane}_MARKETING_VERSION = .*$",
            f"CMUX_IOS_{lane}_MARKETING_VERSION = {version}",
            text,
            flags=re.MULTILINE,
        )
        if count != 1:
            raise AssertionError(f"expected one {lane} version in fixture config")
    config.write_text(text, encoding="utf-8")


def _copy_isolated_ios_upload_repo(target: Path) -> Path:
    repo = target / "repo"
    for relative in (
        "ios/scripts/upload-testflight.sh",
        "ios/scripts/filter-ios-appstore-entitlements.py",
        "ios/scripts/notification-service-bundle-id.sh",
        "ios/Config/Shared.xcconfig",
        "ios/Config/cmux-release.entitlements",
        "ios/Config/CloudVPN.entitlements",
        "ios/Config/NotificationService.entitlements",
        "scripts/lib/verify-ios-release-origins.sh",
    ):
        source = ROOT / relative
        destination = repo / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)

    _set_fixture_versions(repo)
    subprocess.run(["git", "init"], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.invalid"], cwd=repo, check=True)
    subprocess.run(["git", "config", "user.name", "Test Runner"], cwd=repo, check=True)
    subprocess.run(["git", "commit", "--allow-empty", "-m", "init"], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
    # CI runners may set tag.gpgSign globally. Disable signing explicitly so
    # this fixture remains a lightweight tag and never opens an editor.
    subprocess.run(
        ["git", "-c", "tag.gpgSign=false", "tag", "ios-v1.0.0"],
        cwd=repo,
        check=True,
    )
    return repo


def _copy_isolated_ios_version_repo(target: Path) -> Path:
    repo = target / "repo"
    for relative in (
        "ios/scripts/bump-ios-version.sh",
        "ios/Config/Shared.xcconfig",
    ):
        source = ROOT / relative
        destination = repo / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)
    _set_fixture_versions(repo)
    return repo


def _read_xcconfig_setting(path: Path, key: str) -> str:
    values = []
    for line in path.read_text(encoding="utf-8").splitlines():
        before_comment = line.split("//", 1)[0].strip()
        if not before_comment.startswith(f"{key} "):
            continue
        name, _, value = before_comment.partition("=")
        if name.strip() == key:
            values.append(value.strip())
    return values[-1] if values else ""


BETA_MARKETING_VERSION = _read_xcconfig_setting(
    ROOT / "ios/Config/Shared.xcconfig", "CMUX_IOS_BETA_MARKETING_VERSION"
)


def test_upload_beta_lane_uses_beta_marketing_version(tmp: Path, fakebin: Path) -> None:
    isolated_repo = _copy_isolated_ios_upload_repo(tmp / "isolated")
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_BUILD_NUMBER_OUT_FILE"] = str(tmp / "build-number.txt")
    env["CMUX_FAKE_INCLUDE_NOTIFICATION_EXTENSION"] = "1"
    result = _run(
        [
            "bash",
            str(isolated_repo / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041749",
        ],
        env=env,
        tmp=tmp,
        cwd=isolated_repo,
    )
    _check(result.returncode == 0, "beta export-only lane succeeds with fake Apple tools")

    xcodebuild_calls = [
        json.loads(line)
        for line in (tmp / "xcodebuild.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    archive_call = next(call for call in xcodebuild_calls if "archive" in call)
    _check(
        f"CMUX_APP_BUNDLE_IDENTIFIER={BETA_BUNDLE_ID}" in archive_call,
        "beta archive command stamps the beta bundle id",
    )
    _check(
        f"CMUX_HOST_BUNDLE_IDENTIFIER={BETA_BUNDLE_ID}" in archive_call,
        "beta archive command stamps the beta host id for the notification extension",
    )
    _check(
        f"CMUX_NOTIFICATION_SERVICE_BUNDLE_IDENTIFIER={BETA_BUNDLE_ID}.NotificationServiceV2" in archive_call,
        "beta archive uses the registered notification extension identifier",
    )
    _check(
        not any(arg.startswith("PRODUCT_BUNDLE_IDENTIFIER=") for arg in archive_call),
        "beta archive command does not override PRODUCT_BUNDLE_IDENTIFIER for every target",
    )
    _check(
        f"MARKETING_VERSION={BETA_MARKETING_VERSION}" in archive_call,
        "beta archive command stamps the beta marketing version",
    )
    _check(
        f"MARKETING_VERSION={APPSTORE_MARKETING_VERSION}" not in archive_call,
        "beta archive command does not stamp the App Store marketing version",
    )
    _check(
        "CMUX_CRASH_REPORTING_ENABLED=YES" in archive_call,
        "beta archive keeps crash reporting enabled",
    )
    for build_arg in PRODUCTION_RUNTIME_BUILD_ARGS:
        _check(build_arg in archive_call, f"beta archive stamps {build_arg.split('=', 1)[0]}")

    export_options = plistlib.loads((tmp / "ExportOptions.plist").read_bytes())
    profiles = export_options.get("provisioningProfiles", {})
    _check(
        profiles.get(BETA_BUNDLE_ID) == "cmux Beta Distribution",
        "export options map the beta profile to dev.cmux.app.beta",
    )
    _check(
        profiles.get(f"{BETA_BUNDLE_ID}.NotificationServiceV2")
        == env["IOS_BETA_EXTENSION_PROVISIONING_PROFILE_NAME"],
        "export options map the beta notification extension to its own profile",
    )

    ipa_line = next(line for line in result.stdout.splitlines() if line.startswith("IPA_PATH="))
    ipa_path = Path(ipa_line.removeprefix("IPA_PATH="))
    with zipfile.ZipFile(ipa_path) as zf:
        info = plistlib.loads(zf.read("Payload/cmux.app/Info.plist"))
        extension_info = plistlib.loads(
            zf.read("Payload/cmux.app/PlugIns/NotificationService.appex/Info.plist")
        )
    _check(
        info.get("CFBundleIdentifier") == BETA_BUNDLE_ID,
        "final signed beta IPA Info.plist is dev.cmux.app.beta",
    )
    _check(
        info.get("CMUXKeychainAccessGroup") == BETA_APP_ID,
        "final signed beta IPA Info.plist carries the exact beta keychain group",
    )
    _check(
        info.get("CFBundleShortVersionString") == BETA_MARKETING_VERSION,
        "final signed beta IPA keeps the beta marketing version",
    )
    _check(
        extension_info.get("CFBundleIdentifier") == BETA_BUNDLE_ID + ".NotificationServiceV2",
        "final signed beta IPA carries the notification extension bundle",
    )
    for key, expected in PRODUCTION_RUNTIME_ORIGINS.items():
        _check(
            info.get(key, "") == expected,
            f"final signed beta IPA carries {key}={expected or '<empty>'}",
        )


def test_upload_keychain_group_failure_does_not_dump_entitlements(
    tmp: Path, fakebin: Path
) -> None:
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_FAKE_SIGNED_KEYCHAIN_GROUP"] = f"{TEAM_ID}.unexpected.bundle"
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041754",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode != 0, "upload rejects a mismatched signed keychain group")
    _check(
        "keychain-access-groups must contain exactly" in result.stderr,
        "upload identifies the mismatched keychain group",
    )
    _check(
        "unexpected.bundle" not in result.stderr
        and '"aps-environment"' not in result.stderr
        and '"com.apple.developer.applesignin"' not in result.stderr,
        "keychain-group failure does not dump signed entitlements",
    )


def test_upload_appstore_rejects_host_without_packet_tunnel(tmp: Path, fakebin: Path) -> None:
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_FAKE_SIGNED_NO_PACKET_TUNNEL"] = "1"
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-app-store.sh"),
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041751",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode != 0, "App Store lane rejects a host app without packet-tunnel-provider")
    _check(
        "signed App Store app lacks com.apple.developer.networking.networkextension[packet-tunnel-provider]"
        in result.stderr,
        "App Store lane names the missing host Network Extension entitlement (ITMS-90525)",
    )


def test_upload_strips_framework_without_valid_executable(tmp: Path, fakebin: Path) -> None:
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_FAKE_EMBED_INVALID_FRAMEWORK_SHELL"] = "1"
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041753",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "upload strips an invalid embedded framework shell")
    _check(
        "stripping embedded framework without a valid dynamic-library executable "
        "(<executable missing>)" in result.stdout,
        "upload reports why the invalid framework shell was stripped",
    )
    ipa_line = next(line for line in result.stdout.splitlines() if line.startswith("IPA_PATH="))
    ipa_path = Path(ipa_line.removeprefix("IPA_PATH="))
    with zipfile.ZipFile(ipa_path) as zf:
        ipa_entries = zf.namelist()
    _check(
        not any(
            entry.startswith("Payload/cmux.app/Frameworks/Iroh.framework/")
            for entry in ipa_entries
        ),
        "final signed IPA omits the stripped framework shell",
    )


def test_upload_rejects_profile_without_time_sensitive_push_capability(
    tmp: Path,
    fakebin: Path,
) -> None:
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_FAKE_PROFILE_MISSING_TIME_SENSITIVE"] = "1"
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041754",
        ],
        env=env,
        tmp=tmp,
        log_failure=False,
    )

    _check(
        result.returncode != 0,
        "upload refuses a signed push build whose profile dropped time-sensitive delivery",
    )
    _check(
        "com.apple.developer.usernotifications.time-sensitive" in result.stderr,
        "upload names the missing time-sensitive entitlement",
    )


def test_upload_beta_archive_path_accepts_marketing_version_override(tmp: Path, fakebin: Path) -> None:
    override_version = "1.0.3"
    archive = tmp / "cmux-beta.xcarchive"
    _write_fake_archive(
        archive,
        bundle_id=BETA_BUNDLE_ID,
        build_number="20260710041748",
        marketing_version=override_version,
    )
    env = _base_env(tmp, fakebin)
    env["BETA_MARKETING_VERSION"] = override_version
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--archive-path",
            str(archive),
            "--signing",
            "manual",
            "--export-only",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "beta archive override export succeeds")

    ipa_line = next(line for line in result.stdout.splitlines() if line.startswith("IPA_PATH="))
    ipa_path = Path(ipa_line.removeprefix("IPA_PATH="))
    with zipfile.ZipFile(ipa_path) as zf:
        info = plistlib.loads(zf.read("Payload/cmux.app/Info.plist"))
    _check(
        info.get("CFBundleShortVersionString") == override_version,
        "reused beta archive keeps the override marketing version",
    )


def test_upload_appstore_rejects_unmarked_reused_archive(tmp: Path, fakebin: Path) -> None:
    archive = tmp / "cmux-appstore.xcarchive"
    _write_fake_archive(
        archive,
        bundle_id=APPSTORE_BUNDLE_ID,
        build_number="20260710041748",
        marketing_version=APPSTORE_MARKETING_VERSION,
    )
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-app-store.sh"),
            "--archive-path",
            str(archive),
            "--signing",
            "manual",
            "--export-only",
        ],
        env=env,
        tmp=tmp,
        log_failure=False,
    )
    _check(result.returncode != 0, "App Store rejects a reused archive without the VPN-free build marker")
    _check(
        "CMUXAppStoreBuild=YES" in result.stderr,
        "unmarked App Store archive error names the required build marker",
    )


def test_upload_beta_auto_version_uses_checked_in_beta_floor(tmp: Path, fakebin: Path) -> None:
    isolated_repo = _copy_isolated_ios_upload_repo(tmp / "isolated")
    expected_version = _bump_patch(BETA_MARKETING_VERSION)
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    result = _run(
        [
            "bash",
            str(isolated_repo / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--auto-version",
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041752",
        ],
        env=env,
        tmp=tmp,
        cwd=isolated_repo,
    )

    _check(result.returncode == 0, "beta auto-version export succeeds with a lower release tag")
    xcodebuild_calls = [
        json.loads(line)
        for line in (tmp / "xcodebuild.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    archive_call = next(call for call in xcodebuild_calls if "archive" in call)
    stamped_version = next(
        arg.removeprefix("MARKETING_VERSION=")
        for arg in archive_call
        if arg.startswith("MARKETING_VERSION=")
    )
    _check(
        stamped_version == expected_version,
        "beta auto-version uses the greater of release tags and checked-in beta version",
    )
    _check(
        _version_tuple(stamped_version) > _version_tuple(BETA_MARKETING_VERSION),
        "beta auto-version does not decrease below the checked-in beta version",
    )


def test_external_beta_upload_fails_without_group_assignment_credentials(
    tmp: Path,
    fakebin: Path,
) -> None:
    env = _base_env(tmp, fakebin)
    for key in (
        "ASC_APP_ID",
        "ASC_API_KEY_ID",
        "ASC_API_ISSUER_ID",
        "ASC_API_KEY_PATH",
        "ASC_API_KEY_P8_BASE64",
    ):
        env.pop(key, None)
    env["APPLE_ID"] = "release@example.invalid"
    env["APPLE_APP_SPECIFIC_PASSWORD"] = "test-password"
    env["APPLE_PROVIDER_PUBLIC_ID"] = "test-provider"
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")

    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane",
            "beta",
            "--external",
            "--skip-notes",
            "--signing",
            "manual",
        ],
        env=env,
        tmp=tmp,
        log_failure=False,
    )

    _check(result.returncode != 0, "external beta upload fails when group assignment cannot run")
    _check(
        "external TestFlight distribution requires configured App Store Connect credentials"
        in result.stderr,
        "external beta upload explains the missing distribution credentials",
    )


def test_bump_ios_version_accepts_trailing_appstore_lane(tmp: Path, fakebin: Path) -> None:
    isolated_repo = _copy_isolated_ios_version_repo(tmp / "isolated-version")
    config = isolated_repo / "ios" / "Config" / "Shared.xcconfig"
    result = _run(
        [
            "bash",
            str(isolated_repo / "ios" / "scripts" / "bump-ios-version.sh"),
            "1.0.1",
            "--lane",
            "appstore",
        ],
        env=os.environ.copy(),
        tmp=tmp,
        cwd=isolated_repo,
    )

    _check(result.returncode == 0, "bump helper accepts trailing --lane appstore")
    _check(
        _read_xcconfig_setting(config, "CMUX_IOS_APPSTORE_MARKETING_VERSION") == "1.0.1",
        "trailing appstore lane updates the App Store marketing version",
    )
    _check(
        _read_xcconfig_setting(config, "CMUX_IOS_BETA_MARKETING_VERSION") == BETA_MARKETING_VERSION,
        "trailing appstore lane leaves the beta marketing version unchanged",
    )
    _check(
        "CMUX_IOS_APPSTORE_MARKETING_VERSION" not in result.stdout + result.stderr,
        "bump helper output describes the lane without exposing the internal xcconfig key",
    )


def test_upload_appstore_lane_uses_production_bundle_id(tmp: Path, fakebin: Path) -> None:
    env = _base_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_BUILD_NUMBER_OUT_FILE"] = str(tmp / "build-number.txt")
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-app-store.sh"),
            "--signing",
            "manual",
            "--export-only",
            "--build-number",
            "20260710041750",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "appstore export-only lane succeeds with fake Apple tools")
    _check("signed IPA bundle identity verified: com.cmux.app" in result.stdout, "signed IPA identity gate passes")

    xcodebuild_calls = [
        json.loads(line)
        for line in (tmp / "xcodebuild.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    archive_call = next(call for call in xcodebuild_calls if "archive" in call)
    _check(
        f"CMUX_APP_BUNDLE_IDENTIFIER={APPSTORE_BUNDLE_ID}" in archive_call,
        "archive command stamps com.cmux.app",
    )
    _check(
        f"CMUX_HOST_BUNDLE_IDENTIFIER={APPSTORE_BUNDLE_ID}" in archive_call,
        "archive command stamps the com.cmux.app host id for the notification extension",
    )
    _check(
        not any(arg.startswith("PRODUCT_BUNDLE_IDENTIFIER=") for arg in archive_call),
        "archive command does not override PRODUCT_BUNDLE_IDENTIFIER for every target",
    )
    _check(
        f"MARKETING_VERSION={APPSTORE_MARKETING_VERSION}" in archive_call,
        "archive command stamps the App Store marketing version",
    )
    _check(
        f"MARKETING_VERSION={BETA_MARKETING_VERSION}" not in archive_call,
        "archive command does not stamp the beta marketing version",
    )
    _check(
        "CMUX_CRASH_REPORTING_ENABLED=YES" in archive_call,
        "App Store archive keeps crash reporting enabled",
    )
    _check(
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CMUX_APPSTORE" in archive_call,
        "App Store archive adds the VPN-free condition on top of each target's own conditions",
    )
    _check(
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=CMUX_APPSTORE" not in archive_call,
        "App Store archive does not replace package conditions such as swift-crypto's CRYPTO_IN_SWIFTPM",
    )
    _check(
        "CMUX_APPSTORE_BUILD=YES" in archive_call,
        "App Store archive carries the VPN-free build marker",
    )
    for build_arg in PRODUCTION_RUNTIME_BUILD_ARGS:
        _check(build_arg in archive_call, f"App Store archive stamps {build_arg.split('=', 1)[0]}")
    _check(
        all(
            "CMUX_APP_BUNDLE_IDENTIFIER=com.cmuxterm.app" not in call
            and "PRODUCT_BUNDLE_IDENTIFIER=com.cmuxterm.app" not in call
            for call in archive_call
        ),
        "archive command does not stamp the retired com.cmuxterm.app id",
    )

    export_options = plistlib.loads((tmp / "ExportOptions.plist").read_bytes())
    profiles = export_options.get("provisioningProfiles", {})
    _check(
        profiles.get(APPSTORE_BUNDLE_ID) == "cmux App Store Distribution",
        "export options map the App Store profile to com.cmux.app",
    )
    _check(
        profiles.get(APPSTORE_EXTENSION_BUNDLE_ID) == APPSTORE_EXTENSION_PROFILE_NAME,
        "export options map the notification extension to its App Store profile",
    )
    _check(APPSTORE_CLOUD_VPN_BUNDLE_ID not in profiles, "export options omit the disabled CloudVPN profile")
    _check("com.cmuxterm.app" not in profiles, "export options do not include the retired app id")

    ipa_line = next(line for line in result.stdout.splitlines() if line.startswith("IPA_PATH="))
    ipa_path = Path(ipa_line.removeprefix("IPA_PATH="))
    with zipfile.ZipFile(ipa_path) as zf:
        info = plistlib.loads(zf.read("Payload/cmux.app/Info.plist"))
        extension_info = plistlib.loads(
            zf.read("Payload/cmux.app/PlugIns/NotificationService.appex/Info.plist")
        )
        extension_entitlements = (
            plistlib.loads(
                zf.read(
                    "Payload/cmux.app/PlugIns/NotificationService.appex/"
                    "FakeSignedEntitlements.plist"
                )
            )
            if "Payload/cmux.app/PlugIns/NotificationService.appex/FakeSignedEntitlements.plist"
            in zf.namelist()
            else {}
        )
        members = set(zf.namelist())
    _check(info.get("CFBundleIdentifier") == APPSTORE_BUNDLE_ID, "final signed IPA Info.plist is com.cmux.app")
    _check(
        info.get("CMUXKeychainAccessGroup") == APPSTORE_APP_ID,
        "final signed App Store IPA Info.plist carries the exact App Store keychain group",
    )
    _check(info.get("CMUXAppStoreBuild") == "YES", "final signed App Store IPA carries the VPN-free build marker")
    _check(
        extension_info.get("CMUXKeychainAccessGroup") == APPSTORE_APP_ID,
        "notification extension Info.plist carries the exact App Store keychain group",
    )
    _check(
        extension_entitlements.get("keychain-access-groups") == [APPSTORE_APP_ID],
        "notification extension signature carries the exact App Store keychain group",
    )
    _check(
        "Payload/cmux.app/PlugIns/CloudVPN.appex/Info.plist" not in members,
        "final signed App Store IPA omits the system-VPN extension",
    )
    _check(
        cloud_vpn_entitlements.get("keychain-access-groups") == [APPSTORE_APP_ID],
        "CloudVPN signature carries the host app's exact keychain group",
    )
    _check(
        info.get("CFBundleShortVersionString") == APPSTORE_MARKETING_VERSION,
        "final signed IPA keeps the App Store marketing version",
    )
    _check(
        info.get("CMUXCrashReportingEnabled") == "YES",
        "final signed IPA keeps crash reporting enabled",
    )
    for key, expected in PRODUCTION_RUNTIME_ORIGINS.items():
        _check(
            info.get(key, "") == expected,
            f"final signed App Store IPA carries {key}={expected or '<empty>'}",
        )


def test_official_testflight_workflow_publishes_generated_notes() -> None:
    workflow = (ROOT / ".github" / "workflows" / "ios-appstore-upload.yml").read_text(
        encoding="utf-8"
    )
    upload_step = workflow.split(
        "      - name: Archive, export, and upload to App Store Connect", 1
    )[1].split("      - name: Record completed upload before group assignment", 1)[0]
    _check(
        "ARGS=(--lane classic --signing manual)" in upload_step,
        "cmux CLASSIC TestFlight upload uses the classic lane and keeps the changelog notes path as the no-base fallback",
    )
    _check(
        '--notes-from-range "$LAST_UPLOAD_SHA"' in upload_step,
        "cmux CLASSIC TestFlight upload generates What to Test notes from the commits since the previous upload",
    )
    _check(
        "--skip-notes" not in upload_step,
        "cmux CLASSIC TestFlight upload does not suppress What to Test notes",
    )
    _check(
        "--lane appstore" not in workflow and "6783338052" not in workflow.split("\njobs:", 1)[1].replace(
            '[ "$CLASSIC_APP_ID" = "6783338052" ]', ""
        ).replace("IOS_CLASSIC_ASC_APP_ID is 6783338052", ""),
        "cmux CLASSIC workflow never targets the com.cmux.app record except to refuse it",
    )
    _check(
        "--bundle-id dev.cmux.app.classic" in workflow and "--bundle-id com.cmux.app" not in workflow,
        "cmux CLASSIC workflow assigns the classic bundle's builds",
    )


def test_production_workflow_refuses_the_classic_app() -> None:
    workflow = (ROOT / ".github" / "workflows" / "ios-app-store.yml").read_text(encoding="utf-8")
    archive, signer = workflow.split("\n  upload-and-validate:", 1)
    gate = "if: github.ref == 'refs/heads/main' && github.repository == 'manaflow-ai/cmux' && github.event_name == 'workflow_dispatch'"
    _check(gate in archive and gate in signer, "only a main dispatch in this repository can build or sign")
    _check("environment: release" in signer and "needs: [archive, runners]" in signer and "${{ secrets." not in archive,
           "only the protected signer receives credentials after an unsigned build")
    for job, var in [(archive, "INPUT_REF"), (signer, "SHA")]:
        guard = f'git merge-base --is-ancestor "${var}" origin/feat-cmux-next'
        checkout = f'git checkout --detach "${var}"'
        app_checkout = job.split("      - name: Checkout the app source", 1)[1].split("      - name:", 1)[0]
        _check("fetch-depth: 1024" in app_checkout and "filter: blob:none" in app_checkout
               and "git fetch --no-tags --depth=1 --filter=blob:none origin feat-cmux-next-tabs-kit:" in job,
               "both jobs limit app history and fetch only the shared-package tips")
        _check(guard in job and checkout in job and job.index(guard) < job.index(checkout)
               and "ref: refs/heads/feat-cmux-next" in job,
               "the exact app commit must be merged into NEXT before checkout")
        _check("cmux-next-ios/scripts/testflight-build.sh" in job and "--config AppStore" in job
               and "--bundle-id com.cmux.app" in job and "ASC_APP_ID: '6783338052'" in job
               and "upload-app-store.sh" not in job and "upload-testflight.sh" not in job,
               "only NEXT ships on the cmux App Store record")
    _check("--unsigned --no-asc" in archive and "--from-archive" in signer and "--upload" in signer,
           "only the signer uploads the verified archive")
    _check(not any(word in workflow for word in ("release_when_approved", "submit_for_review", "review submit",
                                                  "--release-type", "versions create", "versions update")),
           "dispatch cannot submit for review or release")


def test_production_archive_identity(tmp: Path) -> None:
    workflow = (ROOT / ".github" / "workflows" / "ios-app-store.yml").read_text(encoding="utf-8")
    step = workflow.split("      - name: Verify archive identity", 1)[1].split("      - name:", 1)[0]
    script = textwrap.dedent(step[step.index("          plist="):])
    info = tmp / "archive/CmuxMobileApp.xcarchive/Products/Applications/CmuxMobileApp.app/Info.plist"
    info.parent.mkdir(parents=True)
    fields = dict(CFBundleIdentifier="com.cmux.app", CFBundleShortVersionString="1.0.1",
                  CFBundleVersion="20261214000000", CmuxMobileSourceCommit="a" * 40)
    env = dict(RUNNER_TEMP=str(tmp), SHA=fields["CmuxMobileSourceCommit"],
               VERSION=fields["CFBundleShortVersionString"], FINAL_BUILD_NUMBER=fields["CFBundleVersion"])
    # Run the exact guard on Linux as well as macOS without relying on a system plutil.
    shim = """plutil() { python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[2], "rb"))[sys.argv[1]])' "$2" "$4"; }
"""
    for key in [None, *fields]:
        info.write_bytes(plistlib.dumps({**fields, **({key: "wrong"} if key else {})}))
        result = subprocess.run(["bash", "-c", shim + script], env={**env, "PATH": os.environ["PATH"]}, capture_output=True)
        _check((result.returncode == 0) == (key is None), f"production archive validates {key or 'matching fields'}")


def test_production_release_credential_scope() -> None:
    workflow = (ROOT / ".github" / "workflows" / "ios-app-store.yml").read_text(encoding="utf-8")
    step = workflow.split("      - name: Check release credential scope", 1)[1].split("      - name:", 1)[0]
    guard = textwrap.dedent(step.split("run: |", 1)[1].split("          umask", 1)[0])
    _check("ref: ${{ github.sha }}" in workflow and "path: .workflow-src" in workflow
           and "            .github/ios-app-store" in workflow, "checkout includes the approval from main")
    _check("run-name: cmux iOS ${{ inputs.version }} (${{ inputs.build_number }}) at ${{ inputs.sha }}" in workflow,
           "the release owner can identify a run by version, build and source")
    _check("ALLOW_PROTECTED_SIGNER: ${{ inputs.allow_protected_signer }}" in step
           and "default: false" in workflow.split("      allow_protected_signer:", 1)[1].split("concurrency:", 1)[0],
           "protected signer requires explicit dispatch opt-in")
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        trusted = root / ".workflow-src"
        subprocess.run(["git", "init", "-q", str(trusted)], check=True)
        relative = ".github/ios-app-store/approved-build"
        approval = trusted / relative
        approval.parent.mkdir(parents=True)
        source, version, build = "a" * 40, "1.2.3", "20261218012345"
        expected = f"{version} {build} {source}\n"

        def record(value: str) -> str:
            approval.write_text(value)
            subprocess.run(["git", "add", relative], cwd=trusted, check=True)
            subprocess.run(["git", "-c", "user.name=ci", "-c", "user.email=ci@example.org", "commit",
                            "--no-gpg-sign", "-qm", "scope"], cwd=trusted, check=True)
            return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=trusted, text=True).strip()

        approved = record(expected)
        extra = record(expected + expected)
        current = record(f"{version} {build} {'b' * 40}\n")
        # Neither the working tree nor the checked-out app can supply approval.
        approval.write_text(expected)
        (root / relative).parent.mkdir(parents=True)
        (root / relative).write_text(expected)
        release = dict(SHA=source, VERSION=version, FINAL_BUILD_NUMBER=build, GITHUB_SHA=approved,
                       ALLOW_PROTECTED_SIGNER="true", GITHUB_RUN_ATTEMPT="1",
                       ASC_API_KEY_ID="EXAMPLE123", ASC_API_ISSUER_ID="94d76068-119d-45cd-8700-86eb7a1a6235",
                       ASC_API_KEY_P8_BASE64="fixture", PATH=os.environ["PATH"])
        for change, allowed in [({}, True), ({"SHA": "b" * 40}, False), ({"VERSION": "1.2.4"}, False),
                                ({"FINAL_BUILD_NUMBER": "20261218012346"}, False), ({"GITHUB_SHA": current}, False),
                                ({"GITHUB_SHA": extra}, False), ({"GITHUB_SHA": "0" * 40}, False),
                                ({"ASC_API_KEY_ID": ""}, False), ({"ASC_API_KEY_ID": "../invalid"}, False),
                                ({"ASC_API_ISSUER_ID": "wrong"}, False), ({"ASC_API_KEY_P8_BASE64": ""}, False),
                                ({"ALLOW_PROTECTED_SIGNER": "false"}, False), ({"GITHUB_RUN_ATTEMPT": "2"}, False),
                                ({"ASC_API_KEY_ID": "RUML2V4CW7", "GITHUB_SHA": current,
                                  "ALLOW_PROTECTED_SIGNER": "false"}, True),
                                ({"ASC_API_KEY_ID": "RUML2V4CW7", "ASC_API_ISSUER_ID": "wrong"}, False)]:
            result = subprocess.run(["bash", "-c", guard], env={**release, **change}, cwd=root, capture_output=True)
            _check((result.returncode == 0) == allowed, f"release credential scope for {list(change)}")


def test_production_dispatch_replay() -> None:
    from unittest.mock import patch
    from io import BytesIO

    workflow = (ROOT / ".github" / "workflows" / "ios-app-store.yml").read_text(encoding="utf-8")
    step = workflow.split("      - name: Check for an earlier protected build", 1)[1].split("      - name:", 1)[0]
    _check("if: inputs.allow_protected_signer" in step and "actions: read" in workflow,
           "protected signers check earlier dispatches before archiving")
    script = textwrap.dedent(step.split("<<'PYTHON'", 1)[1].rsplit("PYTHON", 1)[0])
    build = "20261219000123"
    dispatch = dict(id=123, display_title=f"cmux iOS 1.2.3 ({build}) at {'a' * 40}")
    other = dict(id=45, display_title="unrelated")
    full = [dispatch] + [dict(other, id=i) for i in range(200, 299)]
    pages = [([(2, [dispatch, other])], True), ([(0, [])], False), ([(1, [other])], False),
             ([(2, [dispatch, dict(dispatch, id=122)])], False),
             ([(101, full), (101, [dict(dispatch, id=122)])], False),
             ([(101, full), (101, [other])], True),
             ([(2, [dispatch])], False),
             ([(101, full), (101, [])], False),
             ([(101, full), (101, [full[1]])], False),
             ([(101, full), (102, [other, dict(other, id=46)])], False)]
    for groups, expected in pages:
        replies = [BytesIO(json.dumps({"workflow_runs": rows, "total_count": count}).encode())
                   for count, rows in groups]
        with patch.dict(os.environ, GH_TOKEN="fixture", GITHUB_RUN_ID="123", BUILD_NUMBER=build), \
                patch("urllib.request.urlopen", side_effect=replies) as fetch:
            try:
                exec(script, {})
                allowed = True
            except SystemExit:
                allowed = False
        _check(allowed == expected and fetch.call_count == len(groups),
               f"protected signer checks current dispatch uniqueness across {groups[0][0]} runs")


def test_production_dispatch_inputs() -> None:
    workflow = (ROOT / ".github" / "workflows" / "ios-app-store.yml").read_text(encoding="utf-8")
    step = workflow.split("      - name: Validate dispatch inputs", 1)[1].split("      - name:", 1)[0]
    script = textwrap.dedent(step.split("run: |", 1)[1])
    good = dict(INPUT_SHA="a" * 40, INPUT_VERSION="1.0.1", INPUT_BUILD_NUMBER="20261214000000")
    for changed in ({}, {"INPUT_SHA": ""}, {"INPUT_SHA": "main"}, {"INPUT_SHA": "f" * 39},
                    {"INPUT_VERSION": "1.0"}, {"INPUT_VERSION": "1.0.1\nsha=bad"},
                    {"INPUT_BUILD_NUMBER": "123.4"}, {"INPUT_BUILD_NUMBER": ""}):
        result = subprocess.run(["bash", "-c", script], env={**good, **changed}, capture_output=True)
        _check((result.returncode == 0) == (not changed), f"production dispatch validates {changed or 'valid inputs'}")


def test_upload_appstore_refuses_classic_upload_without_override(tmp: Path, fakebin: Path) -> None:
    env = _asc_upload_env(tmp, fakebin)
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_BUILD_NUMBER_OUT_FILE"] = str(tmp / "build-number.txt")
    result = _run(
        ["bash", str(ROOT / "ios" / "scripts" / "upload-app-store.sh"), "--signing", "manual", "--skip-notes"],
        env=env,
        tmp=tmp,
        log_failure=False,
    )
    _check(result.returncode != 0, "appstore lane refuses to upload the classic app to com.cmux.app")
    _check("now ships cmux-next" in result.stderr, "appstore refusal says com.cmux.app ships cmux-next")
    asc_log = tmp / "asc.jsonl"
    calls = asc_log.read_text(encoding="utf-8").splitlines() if asc_log.exists() else []
    _check(not any('"upload"' in line for line in calls), "appstore refusal happens before any upload call")


def _classic_env(tmp: Path, fakebin: Path) -> dict[str, str]:
    env = _base_env(tmp, fakebin)
    env["CMUX_FAKE_APP_BUNDLE_ID"] = CLASSIC_BUNDLE_ID
    env["CMUX_FAKE_ASC_APP_BUNDLE_ID"] = CLASSIC_BUNDLE_ID
    env["IOS_APPSTORE_PROVISIONING_PROFILE_NAME"] = "cmux App Store CI dev.cmux.app.classic ABCDEF12"
    env["IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_NAME"] = "cmux Classic Notification Service CI"
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_BUILD_NUMBER_OUT_FILE"] = str(tmp / "build-number.txt")
    env["CMUX_TESTFLIGHT_NOTES_REQUEST_FILE"] = str(tmp / "testflight-notes-request.json")
    return env


def test_upload_classic_lane_builds_the_classic_identity(tmp: Path, fakebin: Path) -> None:
    env = _classic_env(tmp, fakebin)
    result = _run(
        [
            "bash", str(ROOT / "ios" / "scripts" / "upload-testflight.sh"),
            "--lane", "classic", "--signing", "manual", "--export-only", "--build-number", "20261113120000",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "classic export-only lane succeeds with fake Apple tools")
    _check(
        f"signed IPA bundle identity verified: {CLASSIC_BUNDLE_ID}" in result.stdout,
        "classic signed IPA identity gate passes for dev.cmux.app.classic",
    )
    archive_call = next(
        call
        for call in (json.loads(line) for line in (tmp / "xcodebuild.jsonl").read_text(encoding="utf-8").splitlines())
        if "archive" in call
    )
    for expected, label in (
        (f"CMUX_APP_BUNDLE_IDENTIFIER={CLASSIC_BUNDLE_ID}", "stamps dev.cmux.app.classic"),
        (f"CMUX_HOST_BUNDLE_IDENTIFIER={CLASSIC_BUNDLE_ID}", "stamps the classic host id"),
        (f"CMUX_NOTIFICATION_SERVICE_BUNDLE_IDENTIFIER={CLASSIC_EXTENSION_BUNDLE_ID}", "stamps the classic notification extension id"),
        ("PRODUCT_DISPLAY_NAME=cmux CLASSIC", "names the app cmux CLASSIC"),
        (f"MARKETING_VERSION={CLASSIC_MARKETING_VERSION}", "stamps the classic marketing version"),
        ("CMUX_APPSTORE_BUILD=YES", "builds the VPN-free App Store binary"),
        ("CMUX_APP_CODE_SIGN_ENTITLEMENTS=Config/cmux-appstore-release.entitlements", "uses the App Store entitlements"),
        ("CMUX_CLOUD_VPN_PROVIDER_BUNDLE_IDENTIFIER=", "omits the CloudVPN provider"),
    ):
        _check(expected in archive_call, f"classic archive {label}")
    for build_arg in PRODUCTION_RUNTIME_BUILD_ARGS:
        _check(build_arg in archive_call, f"classic archive stamps {build_arg.split('=', 1)[0]}")
    _check(
        not any(APPSTORE_BUNDLE_ID + "" == arg.split("=", 1)[-1] for arg in archive_call),
        "classic archive never stamps com.cmux.app",
    )

    export_options = plistlib.loads((tmp / "ExportOptions.plist").read_bytes())
    profiles = export_options.get("provisioningProfiles", {})
    _check(
        profiles.get(CLASSIC_BUNDLE_ID) == env["IOS_APPSTORE_PROVISIONING_PROFILE_NAME"],
        "classic export maps the installed App Store profile to dev.cmux.app.classic",
    )
    _check(
        profiles.get(CLASSIC_EXTENSION_BUNDLE_ID) == env["IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_NAME"],
        "classic export maps the notification extension profile",
    )
    _check(set(profiles) == {CLASSIC_BUNDLE_ID, CLASSIC_EXTENSION_BUNDLE_ID}, "classic export maps only the classic identities")
    _check(export_options.get("testFlightInternalTestingOnly") is True, "classic builds are internal TestFlight only")

    ipa_line = next(line for line in result.stdout.splitlines() if line.startswith("IPA_PATH="))
    with zipfile.ZipFile(Path(ipa_line.removeprefix("IPA_PATH="))) as zf:
        info = plistlib.loads(zf.read("Payload/cmux.app/Info.plist"))
        members = set(zf.namelist())
        signed = plistlib.loads(zf.read("Payload/cmux.app/FakeSignedEntitlements.plist")) \
            if "Payload/cmux.app/FakeSignedEntitlements.plist" in members else {}
    _check(info.get("CFBundleIdentifier") == CLASSIC_BUNDLE_ID, "final classic IPA is dev.cmux.app.classic")
    _check(info.get("CMUXKeychainAccessGroup") == CLASSIC_APP_ID, "final classic IPA carries keychain group 7WLXT3NR37.dev.cmux.app.classic")
    _check(
        signed.get("keychain-access-groups") == [CLASSIC_APP_ID],
        "classic app is signed with keychain group 7WLXT3NR37.dev.cmux.app.classic",
    )
    _check(not any("CloudVPN.appex" in name for name in members), "classic IPA embeds no CloudVPN extension")


def test_upload_classic_lane_uploads_to_its_own_record(tmp: Path, fakebin: Path) -> None:
    env = _classic_env(tmp, fakebin)
    env.update({key: value for key, value in _asc_upload_env(tmp, fakebin).items() if key.startswith("ASC_")})
    env["ASC_APP_ID"] = CLASSIC_ASC_APP_ID
    result = _run(
        ["bash", str(ROOT / "ios" / "scripts" / "upload-testflight.sh"), "--lane", "classic", "--signing", "manual"],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "classic upload lane succeeds with fake asc")
    _check(
        f"configured app record verified: {CLASSIC_ASC_APP_ID} bundle id {CLASSIC_BUNDLE_ID}" in result.stdout,
        "classic upload verifies the cmux CLASSIC record's bundle id before upload",
    )
    calls = [json.loads(line) for line in (tmp / "asc.jsonl").read_text(encoding="utf-8").splitlines()]
    upload = next(call for call in calls if call[:2] == ["builds", "upload"])
    _check(upload[upload.index("--app") + 1] == CLASSIC_ASC_APP_ID, "classic upload targets the cmux CLASSIC app id")


def test_upload_classic_lane_refuses_the_com_cmux_app_record(tmp: Path, fakebin: Path) -> None:
    for label, overrides in (
        ("app id 6783338052", {"ASC_APP_ID": ASC_APP_ID}),
        ("bundle com.cmux.app", {"IOS_CLASSIC_BUNDLE_ID": APPSTORE_BUNDLE_ID}),
    ):
        env = _classic_env(tmp / label.replace(" ", "-"), fakebin)
        env.update(overrides)
        result = _run(
            ["bash", str(ROOT / "ios" / "scripts" / "upload-testflight.sh"), "--lane", "classic", "--export-only"],
            env=env,
            tmp=tmp,
            log_failure=False,
        )
        _check(result.returncode == 2 and "ships cmux-next" in result.stderr, f"classic lane refuses {label}")
    env = _classic_env(tmp / "classic-asc-mismatch", fakebin)
    env.update({key: value for key, value in _asc_upload_env(tmp / "classic-asc-mismatch", fakebin).items() if key.startswith("ASC_")})
    env["ASC_APP_ID"] = CLASSIC_ASC_APP_ID
    env["CMUX_FAKE_ASC_APP_BUNDLE_ID"] = APPSTORE_BUNDLE_ID
    result = _run(
        ["bash", str(ROOT / "ios" / "scripts" / "upload-testflight.sh"), "--lane", "classic", "--signing", "manual", "--skip-notes"],
        env=env,
        tmp=tmp,
        log_failure=False,
    )
    _check(
        result.returncode != 0 and "refusing to upload" in result.stderr,
        "classic lane refuses an app id whose record is com.cmux.app",
    )


def test_profile_installer_creates_an_active_classic_ci_profile(tmp: Path, fakebin: Path) -> None:
    """The installer's App Store Connect path, for dev.cmux.app.classic.

    A stale INVALID profile with the classic name (left by a run before the
    bundle's capabilities were enabled) and com.cmux.app's historical
    "cmux App Store CI <serial>" profile must both be ignored: the installer
    creates "cmux App Store CI dev.cmux.app.classic <serial>" for the classic
    bundle.
    """
    ascbin = tmp / "ascbin"
    ascbin.mkdir(parents=True, exist_ok=True)
    serial = subprocess.run(
        ["openssl", "x509", "-inform", "DER", "-noout", "-serial"],
        input=FIXTURE_CERTIFICATE_DER, capture_output=True, check=True,
    ).stdout.decode().strip().split("=", 1)[1].upper()
    suffix = serial[-8:]
    _write_executable(
        ascbin / "asc",
        f"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
Path(os.environ["CMUX_FAKE_ASC_LOG"]).open("a").write(json.dumps(args) + "\\n")
def out(data):
    print(json.dumps({{"data": data}}))
if args[:2] == ["bundle-ids", "list"]:
    out([{{"id": "B-CLASSIC", "attributes": {{"identifier": "{CLASSIC_BUNDLE_ID}"}}}},
         {{"id": "B-CLASSIC-NSE", "attributes": {{"identifier": "{CLASSIC_EXTENSION_BUNDLE_ID}"}}}},
         {{"id": "B-APPSTORE", "attributes": {{"identifier": "{APPSTORE_BUNDLE_ID}"}}}}])
elif args[:2] == ["certificates", "list"]:
    out([{{"id": "CERT1", "attributes": {{"serialNumber": "{serial}"}}}}])
elif args[:2] == ["profiles", "list"]:
    out([{{"id": "P-STALE", "attributes": {{"name": "cmux App Store CI {CLASSIC_BUNDLE_ID} {suffix}", "profileState": "INVALID"}}}},
         {{"id": "P-APPSTORE", "attributes": {{"name": "cmux App Store CI {suffix}", "profileState": "ACTIVE"}}}}])
elif args[:2] == ["profiles", "create"]:
    out({{"id": "P-NEW"}})
elif args[:2] == ["profiles", "download"]:
    Path(args[args.index("--output") + 1]).write_text("fake profile")
""",
    )
    env = _base_env(tmp, fakebin)
    env["PATH"] = f"{ascbin}{os.pathsep}{env['PATH']}"
    env["CMUX_FAKE_APP_BUNDLE_ID"] = CLASSIC_BUNDLE_ID
    env["IOS_APPSTORE_BUNDLE_IDENTIFIER"] = CLASSIC_BUNDLE_ID
    env["IOS_APPSTORE_EXTENSION_BUNDLE_IDENTIFIER"] = CLASSIC_EXTENSION_BUNDLE_ID
    env.pop("IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_BASE64", None)
    env.pop("IOS_APPSTORE_CLOUD_VPN_PROVISIONING_PROFILE_BASE64", None)
    env.update({"ASC_API_KEY_ID": "KEY123", "ASC_API_ISSUER_ID": "ISSUER123", "ASC_API_KEY_PATH": str(tmp / "key.p8")})
    (tmp / "key.p8").write_text("fake p8")
    env["RUNNER_TEMP"] = str(tmp / "runner")
    env["HOME"] = str(tmp / "home")
    env["GITHUB_ENV"] = str(tmp / "github-env")
    Path(env["RUNNER_TEMP"]).mkdir(parents=True, exist_ok=True)
    _run(
        ["bash", str(ROOT / ".github" / "scripts" / "install-app-store-provisioning-profile.sh")],
        env=env, tmp=tmp, log_failure=False,
    )
    calls = [json.loads(line) for line in (tmp / "asc.jsonl").read_text(encoding="utf-8").splitlines()]
    creates = [call for call in calls if call[:2] == ["profiles", "create"]]
    _check(bool(creates), "profile installer creates a profile for the classic bundle")
    host = creates[0] if creates else []
    _check(
        host[host.index("--name") + 1] == f"cmux App Store CI {CLASSIC_BUNDLE_ID} {suffix}" if host else False,
        "classic CI profile is named for its bundle, not com.cmux.app's historical name",
    )
    _check(host[host.index("--bundle") + 1] == "B-CLASSIC" if host else False, "classic CI profile targets dev.cmux.app.classic")
    downloads = [call for call in calls if call[:2] == ["profiles", "download"]]
    _check(
        bool(downloads) and downloads[0][downloads[0].index("--id") + 1] == "P-NEW",
        "installer downloads the new profile, never the stale INVALID or com.cmux.app one",
    )
    github_env = Path(env["GITHUB_ENV"]).read_text(encoding="utf-8") if Path(env["GITHUB_ENV"]).exists() else ""
    _check("IOS_APPSTORE_PROVISIONING_PROFILE_NAME=" in github_env, "installer exports the classic host profile name")


def test_upload_appstore_checks_asc_app_bundle_id_before_upload(tmp: Path, fakebin: Path) -> None:
    env = _asc_upload_env(tmp, fakebin)
    env["CMUX_IOS_ALLOW_CLASSIC_APPSTORE_UPLOAD"] = "1"
    env["CMUX_IOS_UPLOAD_DIR"] = str(tmp / "upload")
    env["CMUX_BUILD_NUMBER_OUT_FILE"] = str(tmp / "build-number.txt")
    env["CMUX_TESTFLIGHT_NOTES_REQUEST_FILE"] = str(tmp / "testflight-notes-request.json")
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "upload-app-store.sh"),
            "--signing",
            "manual",
        ],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "appstore upload lane succeeds with fake asc")
    _check(
        f"configured app record verified: {ASC_APP_ID} bundle id {APPSTORE_BUNDLE_ID}" in result.stdout,
        "upload lane verifies ASC app bundle id before upload",
    )
    _check(
        "setting TestFlight 'internal' What to Test notes" in result.stderr,
        "official App Store upload attempts to publish the changelog notes",
    )
    _check(
        "lane 'appstore' is not a TestFlight lane" not in result.stderr,
        "official App Store upload is treated as a TestFlight lane",
    )

    asc_calls = [
        json.loads(line)
        for line in (tmp / "asc.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    app_view_index = next(index for index, call in enumerate(asc_calls) if call[:2] == ["apps", "view"])
    upload_index = next(index for index, call in enumerate(asc_calls) if call[:2] == ["builds", "upload"])
    _check(app_view_index < upload_index, "ASC app bundle id is resolved before build upload")
    app_view_call = asc_calls[app_view_index]
    _check(app_view_call[app_view_call.index("--id") + 1] == ASC_APP_ID, "ASC app lookup uses numeric app id")


def test_profile_installer_accepts_production_profile_by_default(tmp: Path, fakebin: Path) -> None:
    env = _base_env(tmp, fakebin)
    env["IOS_APPSTORE_ENABLE_CLOUD_VPN"] = "1"
    # These fixtures select profiles without an imported signing certificate.
    env.pop("IOS_DISTRIBUTION_IDENTITY", None)
    env["RUNNER_TEMP"] = str(tmp / "runner")
    env["HOME"] = str(tmp / "home")
    env["GITHUB_ENV"] = str(tmp / "github-env")
    Path(env["RUNNER_TEMP"]).mkdir(parents=True, exist_ok=True)
    env["IOS_APPSTORE_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"fake profile").decode()
    env["IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"extension profile").decode()
    result = _run(
        ["bash", str(ROOT / ".github" / "scripts" / "install-app-store-provisioning-profile.sh")],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "profile installer accepts a com.cmux.app App Store profile")
    github_env = Path(env["GITHUB_ENV"]).read_text(encoding="utf-8")
    _check(
        "IOS_APPSTORE_PROVISIONING_PROFILE_NAME=cmux App Store Distribution Test" in github_env,
        "profile installer exports the resolved App Store profile name",
    )
    _check(
        f"IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_NAME={APPSTORE_EXTENSION_PROFILE_NAME}" in github_env,
        "profile installer exports a separate NotificationService profile name",
    )
    _check(
        f"IOS_APPSTORE_CLOUD_VPN_PROVISIONING_PROFILE_NAME={APPSTORE_CLOUD_VPN_PROFILE_NAME}" in github_env,
        "profile installer exports a separate CloudVPN profile name",
    )
    _check(
        len(list((Path(env["HOME"]) / "Library/MobileDevice/Provisioning Profiles").glob("*.mobileprovision"))) == 3,
        "profile installer keeps distinct app, notification, and CloudVPN profile files",
    )


def test_profile_installer_ignores_stale_primary_secret(tmp: Path, fakebin: Path) -> None:
    env = _base_env(tmp, fakebin)
    # These fixtures select profiles without an imported signing certificate.
    env.pop("IOS_DISTRIBUTION_IDENTITY", None)
    env["RUNNER_TEMP"] = str(tmp / "runner")
    env["HOME"] = str(tmp / "home")
    env["GITHUB_ENV"] = str(tmp / "github-env")
    Path(env["RUNNER_TEMP"]).mkdir(parents=True, exist_ok=True)
    env["IOS_APPSTORE_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"legacy profile").decode()
    env["IOS_PROD_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"fake profile").decode()
    env["IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_BASE64"] = base64.b64encode(b"extension profile").decode()
    result = _run(
        ["bash", str(ROOT / ".github" / "scripts" / "install-app-store-provisioning-profile.sh")],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "profile installer ignores a stale primary profile secret")
    _check("primary profile secret targets" in result.stderr, "profile installer reports the stale profile candidate")
    github_env = Path(env["GITHUB_ENV"]).read_text(encoding="utf-8")
    _check(
        "IOS_APPSTORE_PROVISIONING_PROFILE_NAME=cmux App Store Distribution Test" in github_env,
        "profile installer falls back to a matching production profile",
    )
    _check(
        f"IOS_APPSTORE_EXTENSION_PROVISIONING_PROFILE_NAME={APPSTORE_EXTENSION_PROFILE_NAME}" in github_env,
        "profile installer exports the fallback extension profile name",
    )


def test_validate_appstore_release_requires_numeric_app_id(tmp: Path, fakebin: Path) -> None:
    env = _base_env(tmp, fakebin)
    env["ASC_APP_ID"] = ASC_APP_ID
    result = _run(
        ["bash", str(ROOT / "ios" / "scripts" / "validate-app-store-release.sh")],
        env=env,
        tmp=tmp,
    )
    _check(result.returncode == 0, "App Store validation helper runs with fake asc")
    asc_calls = [
        json.loads(line)
        for line in (tmp / "asc.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    validate_call = next(call for call in asc_calls if call and call[0] == "validate")
    app_index = validate_call.index("--app") + 1
    _check(validate_call[app_index] == ASC_APP_ID, "validation helper uses the numeric App Store Connect app id")
    version_index = validate_call.index("--version") + 1
    _check(
        validate_call[version_index] == APPSTORE_MARKETING_VERSION,
        "validation helper defaults to the App Store marketing version",
    )

    bad_env = _base_env(tmp / "bad-app", fakebin)
    bad_result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "validate-app-store-release.sh"),
            "--app",
            APPSTORE_BUNDLE_ID,
            "--version",
            APPSTORE_MARKETING_VERSION,
        ],
        env=bad_env,
        tmp=tmp / "bad-app",
        log_failure=False,
    )
    _check(bad_result.returncode != 0, "validation helper rejects bundle id as --app")
    _check("must be numeric" in bad_result.stderr, "validation helper explains that --app must be numeric")


def test_validate_appstore_release_uses_device_screenshot_directories(
    tmp: Path, fakebin: Path
) -> None:
    screenshots = tmp / "screenshots"
    iphone = screenshots / "en-US" / "iphone"
    ipad = screenshots / "en-US" / "ipad"
    iphone.mkdir(parents=True)
    ipad.mkdir(parents=True)
    (iphone / "01-workspaces.png").write_bytes(b"iphone")
    (ipad / "01-workspaces.png").write_bytes(b"ipad")

    env = _base_env(tmp, fakebin)
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "validate-app-store-release.sh"),
            "--app",
            ASC_APP_ID,
            "--version",
            APPSTORE_MARKETING_VERSION,
            "--screenshots-dir",
            str(screenshots),
            "--screenshot-device-type",
            "IPHONE_69",
            "--screenshot-device-type",
            "IPAD_PRO_3GEN_129",
        ],
        env=env,
        tmp=tmp,
        log_failure=False,
    )
    _check(result.returncode == 0, "App Store validation accepts the canonical screenshot layout")

    asc_calls = [
        json.loads(line)
        for line in (tmp / "asc.jsonl").read_text(encoding="utf-8").splitlines()
    ]
    screenshot_calls = [call for call in asc_calls if call[:2] == ["screenshots", "validate"]]
    paths_by_device = {
        call[call.index("--device-type") + 1]: call[call.index("--path") + 1]
        for call in screenshot_calls
    }
    _check(
        paths_by_device.get("IPHONE_69") == str(iphone),
        "iPhone validation targets the directory containing iPhone images",
    )
    _check(
        paths_by_device.get("IPAD_PRO_3GEN_129") == str(ipad),
        "iPad validation targets the directory containing iPad images",
    )


def test_validate_appstore_release_prepares_content_rights_and_build(
    tmp: Path, fakebin: Path
) -> None:
    env = _base_env(tmp, fakebin)
    env["ASC_APP_ID"] = ASC_APP_ID
    result = _run(
        [
            "bash",
            str(ROOT / "ios" / "scripts" / "validate-app-store-release.sh"),
            "--build-id",
            ASC_BUILD_ID,
            "--prepare-submission",
        ],
        env=env,
        tmp=tmp,
        log_failure=False,
    )
    _check(result.returncode == 0, "App Store validation helper prepares submission state")

    asc_log = tmp / "asc.jsonl"
    asc_calls = [
        json.loads(line)
        for line in asc_log.read_text(encoding="utf-8").splitlines()
    ] if asc_log.exists() else []
    content_rights_call = next(
        (call for call in asc_calls if call[:2] == ["apps", "update"]),
        None,
    )
    attach_build_call = next(
        (call for call in asc_calls if call[:2] == ["versions", "attach-build"] and "--help" not in call),
        None,
    )
    validate_call = next(
        (call for call in asc_calls if call and call[0] == "validate"),
        None,
    )
    _check(
        content_rights_call == [
            "apps",
            "update",
            "--id",
            ASC_APP_ID,
            "--content-rights",
            "USES_THIRD_PARTY_CONTENT",
        ],
        "submission preparation declares that cmux accesses user-controlled third-party content",
    )
    _check(
        attach_build_call == [
            "versions",
            "attach-build",
            "--version-id",
            ASC_VERSION_ID,
            "--build-id",
            ASC_BUILD_ID,
        ],
        "submission preparation attaches the selected build to version 1.0.0",
    )
    if content_rights_call and attach_build_call and validate_call:
        _check(
            asc_calls.index(content_rights_call) < asc_calls.index(validate_call)
            and asc_calls.index(attach_build_call) < asc_calls.index(validate_call),
            "submission state is prepared before canonical readiness validation",
        )
    else:
        _check(False, "submission state is prepared before canonical readiness validation")


def test_validate_appstore_release_matches_installed_asc_build_flag(tmp: Path, fakebin: Path) -> None:
    """CI installs the Homebrew asc bottle (2.x, `--build`); local asc 5 uses `--build-id`."""
    for flag in ("--build-id", "--build"):
        run_tmp = tmp / flag.strip("-")
        env = _base_env(run_tmp, fakebin)
        env["ASC_APP_ID"] = ASC_APP_ID
        env["CMUX_FAKE_ASC_BUILD_FLAG"] = flag
        result = _run(
            [
                "bash",
                str(ROOT / "ios" / "scripts" / "validate-app-store-release.sh"),
                "--build-id",
                ASC_BUILD_ID,
                "--prepare-submission",
            ],
            env=env,
            tmp=run_tmp,
            log_failure=False,
        )
        _check(result.returncode == 0, f"validation helper runs with an asc that names the build flag {flag}")
        asc_log = run_tmp / "asc.jsonl"
        calls = [json.loads(line) for line in asc_log.read_text(encoding="utf-8").splitlines()] if asc_log.exists() else []
        attach = next(
            (c for c in calls if c[:2] == ["versions", "attach-build"] and "--help" not in c),
            None,
        )
        _check(
            attach is not None and flag in attach and ASC_BUILD_ID == attach[attach.index(flag) + 1],
            f"attach-build passes the build with {flag} when the installed asc names it so",
        )


def test_bootstrap_appstore_availability_creates_all_territories_once(tmp: Path) -> None:
    tmp.mkdir(parents=True, exist_ok=True)
    requests: list[tuple[str, str, dict[str, object] | None]] = []
    availability_created = False

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            pass

        def _write_json(self, status: int, body: dict[str, object]) -> None:
            payload = json.dumps(body).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def do_GET(self) -> None:
            nonlocal availability_created
            parsed = urllib.parse.urlsplit(self.path)
            requests.append(("GET", self.path, None))
            _check(
                self.headers.get("Authorization", "").startswith("Bearer "),
                "availability bootstrap authenticates every API request",
            )
            if parsed.path == f"/v1/apps/{ASC_APP_ID}/appAvailabilityV2":
                body: dict[str, object] = {
                    "data": (
                        {"type": "appAvailabilities", "id": "availability-1"}
                        if availability_created
                        else None
                    )
                }
                self._write_json(200, body)
                return
            if parsed.path == "/v1/territories":
                if urllib.parse.parse_qs(parsed.query).get("cursor") == ["next"]:
                    self._write_json(
                        200,
                        {
                            "data": [{"type": "territories", "id": "JPN"}],
                            "links": {},
                        },
                    )
                    return
                host, port = self.server.server_address
                self._write_json(
                    200,
                    {
                        "data": [
                            {"type": "territories", "id": "USA"},
                            {"type": "territories", "id": "CAN"},
                        ],
                        "links": {
                            "next": f"http://{host}:{port}/v1/territories?cursor=next"
                        },
                    },
                )
                return
            self._write_json(404, {"errors": [{"code": "NOT_FOUND"}]})

        def do_POST(self) -> None:
            nonlocal availability_created
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length))
            requests.append(("POST", self.path, body))
            if self.path != "/v2/appAvailabilities":
                self._write_json(404, {"errors": [{"code": "NOT_FOUND"}]})
                return
            data = body.get("data", {})
            relationships = data.get("relationships", {})
            territory_relationship = relationships.get("territoryAvailabilities", {})
            linkage = territory_relationship.get("data", [])
            included = body.get("included", [])
            linkage_ids = {
                item.get("id") for item in linkage if isinstance(item, dict)
            }
            included_ids = {
                item.get("id") for item in included if isinstance(item, dict)
            }
            if (
                linkage_ids != included_ids
                or not linkage_ids
                or not all(
                    isinstance(item_id, str)
                    and re.fullmatch(r"\$\{local-[a-z0-9-]+\}", item_id)
                    for item_id in linkage_ids
                )
            ):
                self._write_json(
                    409,
                    {"errors": [{"code": "ENTITY_ERROR.INCLUDED.INVALID_ID"}]},
                )
                return
            availability_created = True
            self._write_json(
                201,
                {"data": {"type": "appAvailabilities", "id": "availability-1"}},
            )

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        key_path = tmp / "AuthKey_TEST.p8"
        openssl = shutil.which("openssl")
        _check(openssl is not None, "availability test found OpenSSL")
        key_result = subprocess.run(
            [
                openssl or "openssl",
                "ecparam",
                "-name",
                "prime256v1",
                "-genkey",
                "-noout",
                "-out",
                str(key_path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        _check(key_result.returncode == 0, "availability test generated an ES256 key")
        env = os.environ.copy()
        env.update(
            {
                "ASC_API_KEY_ID": "TESTKEY123",
                "ASC_API_ISSUER_ID": "00000000-0000-0000-0000-000000000000",
                "ASC_API_KEY_PATH": str(key_path),
                "ASC_TIMEOUT_SECONDS": "120",
                "CMUX_ASC_API_BASE_URL": f"http://127.0.0.1:{server.server_port}",
            }
        )
        command = [
            sys.executable,
            str(ROOT / "ios" / "scripts" / "asc_bootstrap_app_availability.py"),
            "--app",
            ASC_APP_ID,
        ]
        first = subprocess.run(command, env=env, capture_output=True, text=True, check=False)
        if first.returncode != 0:
            print(first.stdout)
            print(first.stderr, file=sys.stderr)
        _check(first.returncode == 0, "availability bootstrap creates initial availability")

        post_requests = [request for request in requests if request[0] == "POST"]
        _check(len(post_requests) == 1, "availability bootstrap creates exactly one record")
        payload = post_requests[0][2] if post_requests else {}
        data = payload.get("data", {}) if isinstance(payload, dict) else {}
        attributes = data.get("attributes", {}) if isinstance(data, dict) else {}
        relationships = data.get("relationships", {}) if isinstance(data, dict) else {}
        territory_relationship = (
            relationships.get("territoryAvailabilities", {})
            if isinstance(relationships, dict)
            else {}
        )
        linkage = (
            territory_relationship.get("data", [])
            if isinstance(territory_relationship, dict)
            else []
        )
        included = payload.get("included", []) if isinstance(payload, dict) else []
        _check(
            attributes.get("availableInNewTerritories") is True,
            "availability includes future App Store territories",
        )
        _check(
            {item.get("id") for item in linkage if isinstance(item, dict)}
            == {"${local-usa}", "${local-can}", "${local-jpn}"},
            "availability links every current territory",
        )
        _check(
            len(included) == 3
            and all(
                isinstance(item, dict)
                and item.get("attributes", {}).get("available") is True
                and item.get("attributes", {}).get("preOrderEnabled") is False
                for item in included
            ),
            "every territory is immediately available without pre-order",
        )

        second = subprocess.run(command, env=env, capture_output=True, text=True, check=False)
        _check(second.returncode == 0, "availability bootstrap is idempotent")
        _check(
            len([request for request in requests if request[0] == "POST"]) == 1,
            "existing availability is not created again",
        )

        requests_before_invalid_timeout = len(requests)
        invalid_timeout_env = env.copy()
        invalid_timeout_env["ASC_TIMEOUT_SECONDS"] = "invalid"
        invalid_timeout = subprocess.run(
            command,
            env=invalid_timeout_env,
            capture_output=True,
            text=True,
            check=False,
        )
        _check(
            invalid_timeout.returncode != 0
            and "ASC_TIMEOUT_SECONDS must be an integer" in invalid_timeout.stderr,
            "availability bootstrap validates the configured API timeout",
        )
        _check(
            len(requests) == requests_before_invalid_timeout,
            "invalid timeout configuration fails before an API request",
        )
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


def main() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        tmp = Path(temp_dir)
        fakebin = tmp / "bin"
        _install_fake_tools(fakebin)
        test_verify_ios_release_origins_does_not_trust_plistbuddy_override(
            tmp / "plistbuddy-override-test", fakebin
        )
        test_upload_beta_lane_uses_beta_marketing_version(tmp / "beta-upload-test", fakebin)
        test_upload_keychain_group_failure_does_not_dump_entitlements(
            tmp / "keychain-group-privacy-test", fakebin
        )
        test_upload_strips_framework_without_valid_executable(
            tmp / "beta-framework-strip-test", fakebin
        )
        test_upload_rejects_profile_without_time_sensitive_push_capability(
            tmp / "beta-time-sensitive-gate-test", fakebin
        )
        test_upload_beta_archive_path_accepts_marketing_version_override(tmp / "beta-archive-override-test", fakebin)
        test_upload_beta_auto_version_uses_checked_in_beta_floor(tmp / "beta-auto-version-test", fakebin)
        test_external_beta_upload_fails_without_group_assignment_credentials(
            tmp / "beta-external-credentials-test", fakebin
        )
        test_bump_ios_version_accepts_trailing_appstore_lane(tmp / "version-bump-test", fakebin)
        test_upload_appstore_lane_uses_production_bundle_id(tmp / "upload-test", fakebin)
        test_upload_appstore_rejects_host_without_packet_tunnel(tmp / "upload-no-packet-tunnel-test", fakebin)
        test_official_testflight_workflow_publishes_generated_notes()
        test_production_release_credential_scope()
        test_production_dispatch_inputs()
        test_production_dispatch_replay()
        test_production_archive_identity(tmp)
        test_production_workflow_refuses_the_classic_app()
        test_upload_appstore_refuses_classic_upload_without_override(tmp / "upload-refuse-test", fakebin)
        test_upload_classic_lane_builds_the_classic_identity(tmp / "classic-upload-test", fakebin)
        test_upload_classic_lane_uploads_to_its_own_record(tmp / "classic-live-test", fakebin)
        test_upload_classic_lane_refuses_the_com_cmux_app_record(tmp / "classic-refuse-test", fakebin)
        test_profile_installer_creates_an_active_classic_ci_profile(tmp / "classic-profile-test", fakebin)
        test_upload_appstore_checks_asc_app_bundle_id_before_upload(tmp / "upload-live-test", fakebin)
        test_profile_installer_accepts_production_profile_by_default(tmp / "profile-test", fakebin)
        test_profile_installer_ignores_stale_primary_secret(tmp / "profile-stale-test", fakebin)
        test_validate_appstore_release_requires_numeric_app_id(tmp / "validate-test", fakebin)
        test_validate_appstore_release_uses_device_screenshot_directories(
            tmp / "validate-screenshots-test", fakebin
        )
        test_validate_appstore_release_prepares_content_rights_and_build(
            tmp / "prepare-submission-test", fakebin
        )
        test_bootstrap_appstore_availability_creates_all_territories_once(
            tmp / "availability-bootstrap-test"
        )
        test_validate_appstore_release_matches_installed_asc_build_flag(
            tmp / "validate-build-flag-test", fakebin
        )

    if FAILURES:
        print(f"\n{len(FAILURES)} failure(s)")
        sys.exit(1)
    print("\nall ios appstore lane identity tests passed")


if __name__ == "__main__":
    main()
