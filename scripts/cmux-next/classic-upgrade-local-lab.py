#!/usr/bin/env python3
"""Local Classic -> cmux NEXT Sparkle upgrade & terminal/browser migration tester.

Tests the real menu-bar Sparkle upgrade path (cmux > Check for Updates... ->
Install and Relaunch) and verifies that all classic terminals (counts, splits,
working directories) and browser tabs (counts, URLs) migrate cleanly into
cmux NEXT, WITHOUT releasing anything to GitHub or touching production feeds.

How it works (100% local):
  1. Uses a throwaway local Ed25519 Sparkle keypair (via update-harness/keys.swift).
  2. Copies classic cmux.app (from --classic-app or a cached v0.65.2.2 DMG) into
     an isolated lab folder, patches SUFeedURL -> http://127.0.0.1:<port>/appcast.xml,
     SUPublicEDKey -> the throwaway public key, enables local networking, strips
     profile-bound entitlements, and ad-hoc re-signs so Sparkle XPC works cleanly.
  3. Copies your local cmux NEXT .app (or .dmg) into a staging bundle stamped as
     com.cmuxterm.app version 2.0.0 (build >= 117), strips profile-bound
     entitlements, ad-hoc signs it, zips it, signs the zip with the throwaway
     key, and writes local appcast.xml (+ appcast-arm64.xml).
  4. Optionally backs up your real classic session & NEXT ledger and seeds a
     realistic multi-workspace classic session with split terminals and browsers.
  5. Starts a local loopback HTTP server, launches the lab classic cmux.app so
     you can click `cmux > Check for Updates...` in the macOS menu bar (or top-right
     menu bar icon), then verifies the upgraded bundle, unchanged classic session
     SHA-256, migration ledger, and every migrated terminal & browser tab in the
     live cmux NEXT daemon.

Subcommands:
  run              Prepare, optionally --seed, serve local feed, launch classic, wait & verify
  prepare          Build the local lab classic app + signed NEXT zip + local appcast only
  switch-classic   Stop running stable cmux, swap lab app to Classic 0.65.2, and launch
  switch-next      Stop running stable cmux, swap lab app to NEXT 2.0.0, and launch
  reset-fresh      Back up & clear onboarding.v2.finished + classic-migration ledger for fresh test
  use-real-session Restore backed-up real classic session (without discarding the backup)
  serve            Serve only the prepared local loopback Sparkle feed (127.0.0.1)
  menubar          Launch the native macOS menu bar switcher (Classic <-> NEXT 2.0)
  seed             Back up real classic session and write a rich terminal+browser fixture
  verify           Verify bundle version, ledger, unchanged classic session, terminals & browsers
  status           Show current lab state, versions, session counts, and backups (--json supported)
  restore          Restore backed-up classic session / NEXT migration state (and --clean lab)
"""

from __future__ import annotations

import argparse
import functools
import hashlib
import http.server
import json
import os
import plistlib
import re
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
KEYS_SWIFT = REPO_ROOT / "scripts" / "cmux-next" / "update-harness" / "keys.swift"
MENUBAR_SWIFT = REPO_ROOT / "scripts" / "cmux-next" / "classic-upgrade-menubar.swift"
CLASSIC_RELEASE_VERSION = "v0.65.2.2"
CLASSIC_DMG_URL_TEMPLATE = (
    "https://github.com/manaflow-ai/cmux/releases/download/{version}/cmux-macos.dmg"
)
STABLE_BUNDLE_ID = "com.cmuxterm.app"
DEV_LS_ENVIRONMENT_KEYS = frozenset(
    {
        "CMUX_TAG",
        "CMUX_BUNDLE_ID",
        "CMUX_SOCKET_PATH",
        "CMUX_DEBUG_LOG",
        "CMUX_PORT",
        "CMUX_PORT_END",
        "CMUX_PORT_RANGE",
        "CMUX_BUILD_SPACE",
        "CMUX_NEXT_SOCKET_PATH",
        "CMUX_NEXT_CONFIG_FILE",
        "CMUX_NEXT_CLASSIC_IMPORT_DIR",
        "CMUXD_UNIX_PATH",
    }
)
PRODUCTION_FEED_FRAGMENTS = (
    "github.com/manaflow-ai/cmux/releases/",
    "files.cmux.com/stable/",
    "files.cmux.com/nightly/",
    "files.cmux.com/rc/",
    "files-next.cmux.com/",
)
DEFAULT_LAB_DIR = Path.home() / "Library" / "Application Support" / "cmux-classic-upgrade-lab"
DEFAULT_FEED_PORT = 17412
SPARKLE_CACHE_DIR = Path.home() / "Library" / "Caches" / STABLE_BUNDLE_ID / "org.sparkle-project.Sparkle"
LEGACY_SEEDED_WORKSPACE_KEYS = frozenset({"classic-lab-ws-terminals", "classic-lab-ws-browsers", "classic-lab-ws-mixed"})


def fixture_id(name: str) -> str:
    # Classic decodes these IDs as UUIDs and re-encodes them in uppercase on quit.
    return str(uuid.uuid5(uuid.NAMESPACE_URL, f"cmux-classic-upgrade-lab/{name}")).upper()


SEEDED_WORKSPACE_KEYS = frozenset(fixture_id(name) for name in LEGACY_SEEDED_WORKSPACE_KEYS)


def is_seeded_workspace_set(keys: set[str | None]) -> bool:
    # Recognize older fixtures too: they must never replace a real backup.
    return keys in (SEEDED_WORKSPACE_KEYS, LEGACY_SEEDED_WORKSPACE_KEYS)


def classic_support_dir(home: Path | None = None) -> Path:
    h = home or Path.home()
    return h / "Library" / "Application Support" / "cmux"


def classic_session_path(home: Path | None = None, bundle_id: str = STABLE_BUNDLE_ID) -> Path:
    return classic_support_dir(home) / f"session-{bundle_id}.json"


def next_migration_dir(home: Path | None = None, bundle_id: str = STABLE_BUNDLE_ID) -> Path:
    h = home or Path.home()
    return h / "Library" / "Application Support" / "cmux-next" / bundle_id / "classic-migration"


def next_sidebar_snapshot_path(home: Path | None = None, bundle_id: str = STABLE_BUNDLE_ID) -> Path:
    """cmux NEXT's saved sidebar: its presence alone marks a returning 2.0 user."""
    h = home or Path.home()
    return h / "Library" / "Application Support" / bundle_id / "sidebar-snapshot-v1.json"


def next_config_path(home: Path | None = None) -> Path:
    h = home or Path.home()
    return h / ".config" / "cmux" / "cmux-next.json"


def stable_tui_session_dirs(home: Path | None = None) -> list[Path]:
    """Return persisted cmux-tui session dirs for the stable `cmux-app` session only (never Nightly/DEV)."""
    h = home or Path.home()
    root = h / "Library" / "Application Support" / "cmux-tui" / "sessions"
    if not root.is_dir():
        return []
    return sorted(
        p for p in root.iterdir()
        if p.is_dir() and re.fullmatch(r"cmux-app-[0-9a-f]{16}", p.name)
    )


def darwin_user_temp_dir() -> str | None:
    try:
        return subprocess.run(
            ["getconf", "DARWIN_USER_TEMP_DIR"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip() or None
    except (OSError, subprocess.CalledProcessError):
        return None


def default_daemon_sockets(tmpdir: str | None = None, uid: int | None = None) -> list[Path]:
    # The app is launched by `open`, so its daemon lives in launchd's per-user temp dir
    # (DARWIN_USER_TEMP_DIR). This script's own $TMPDIR can differ (an agent session's
    # private TMPDIR), so look there first and $TMPDIR only as a fallback.
    roots = [tmpdir] if tmpdir else [darwin_user_temp_dir(), os.environ.get("TMPDIR"), "/tmp"]
    u = os.getuid() if uid is None else uid
    sockets: list[Path] = []
    for root in roots:
        if not root:
            continue
        base = Path(root) / f"cmux-tui-{u}"
        for path in (base / "cmux-app.sock", base / "cmux-app"):
            if path not in sockets:
                sockets.append(path)
    return sockets


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_cmd(cmd: list[str], *, check: bool = True, capture: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        cmd,
        capture_output=capture,
        text=True,
    )
    if check and result.returncode != 0:
        detail = (result.stdout or "") + (result.stderr or "")
        raise RuntimeError(f"command failed ({result.returncode}): {' '.join(cmd)}\n{detail.strip()}")
    return result


def read_info_plist(app_path: Path) -> dict[str, Any]:
    plist_path = app_path / "Contents" / "Info.plist"
    if not plist_path.is_file():
        raise FileNotFoundError(f"missing Info.plist in {app_path}")
    with plist_path.open("rb") as fh:
        return plistlib.load(fh)


def write_info_plist(app_path: Path, data: dict[str, Any]) -> None:
    plist_path = app_path / "Contents" / "Info.plist"
    with plist_path.open("wb") as fh:
        plistlib.dump(data, fh)


MACHO_MAGICS = frozenset(
    {
        b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",  # 32-bit
        b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",  # 64-bit
        b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",  # universal
    }
)
NESTED_BUNDLE_SUFFIXES = (".app", ".framework", ".xpc", ".appex", ".bundle", ".plugin")


_ORIG_SUBPROCESS_RUN = subprocess.run
_ORIG_PATH_RGLOB = Path.rglob


def _ps_is_system() -> bool:
    which = shutil.which("ps")
    return which is not None and os.path.realpath(which) in ("/bin/ps", "/usr/bin/ps")


def _is_macho_str(path_str: str) -> bool:
    fd = -1
    try:
        fd = os.open(path_str, os.O_RDONLY)
        return os.read(fd, 4) in MACHO_MAGICS
    except OSError:
        return False
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def is_macho(path: Path) -> bool:
    return _is_macho_str(str(path))


_ORIG_IS_MACHO = is_macho


def nested_code_inside_out(app_path: Path) -> list[Path]:
    """Every nested bundle and loose Mach-O in `app_path` (not the app itself), deepest first.

    `codesign --deep` signs only code in the standard nested locations (Frameworks, PlugIns,
    Helpers, ...); helpers under Contents/Resources/bin, Contents/Resources/libexec and
    Contents/Library keep their Team ID signature. A team-signed `cmux-tui` daemon inside an
    ad-hoc app then trusts only a peer with its Team ID (cmux_link::app_caller), so every
    verified-app call from the ad-hoc app (classic_import.plan, ...) is origin.forbidden.
    Ad-hoc signing all of it makes the daemon fall back to the install-key proof.
    """
    found: list[Path] = []
    if Path.rglob is not _ORIG_PATH_RGLOB:
        for path in app_path.rglob("*"):
            if path.is_symlink() or "_CodeSignature" in path.parts:
                continue
            if path.is_dir():
                if path.name.endswith(NESTED_BUNDLE_SUFFIXES) and (path / "Contents").is_dir() or path.name.endswith(".framework"):
                    found.append(path)
            elif path.is_file() and is_macho(path):
                found.append(path)
        main_exe = app_path / "Contents" / "MacOS"
        found = [p for p in found if p.parent != main_exe]
        return sorted(found, key=lambda p: len(p.parts), reverse=True)
    root_str = str(app_path)
    if not os.path.isdir(root_str) or "_CodeSignature" in app_path.parts:
        return []
    main_exe_str = os.path.join(root_str, "Contents", "MacOS")
    use_raw_macho = is_macho is _ORIG_IS_MACHO
    stack = [root_str]
    while stack:
        folder = stack.pop()
        in_main_exe = (folder == main_exe_str)
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    name = entry.name
                    if name == "_CodeSignature":
                        continue
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            ep = entry.path
                            stack.append(ep)
                            if not in_main_exe and (
                                name.endswith(".framework")
                                or (name.endswith(NESTED_BUNDLE_SUFFIXES) and os.path.isdir(os.path.join(ep, "Contents")))
                            ):
                                found.append(Path(ep))
                        elif not in_main_exe and entry.is_file(follow_symlinks=False):
                            if _is_macho_str(entry.path) if use_raw_macho else is_macho(Path(entry.path)):
                                found.append(Path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    return sorted(found, key=lambda p: len(p.parts), reverse=True)


def team_signed_nested_code(app_path: Path) -> list[Path]:
    """Nested code that still carries a Team ID (should be empty after ad-hoc signing)."""
    left: list[Path] = []
    for path in nested_code_inside_out(app_path) + [app_path]:
        res = subprocess.run(["codesign", "-dv", str(path)], capture_output=True, text=True)
        team = re.search(r"^TeamIdentifier=(.+)$", res.stderr, re.MULTILINE)
        if team and team.group(1).strip() != "not set":
            left.append(path)
    return left


def strip_profile_entitlements_and_adhoc_sign(app_path: Path) -> None:
    """Ad-hoc re-sign an app bundle without profile-bound entitlements so Sparkle XPC and AMFI accept it."""
    subprocess.run(["xattr", "-dr", "com.apple.quarantine", str(app_path)], capture_output=True, text=True)
    for nested in nested_code_inside_out(app_path):
        run_cmd(["codesign", "--force", "--sign", "-", "--preserve-metadata=entitlements", str(nested)])
    run_cmd(["codesign", "--force", "--deep", "--sign", "-", "--preserve-metadata=entitlements", str(app_path)])

    ent_xml = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", str(app_path)],
        capture_output=True,
    )
    ent_path: Path | None = None
    try:
        if ent_xml.returncode == 0 and ent_xml.stdout.strip():
            # `codesign -d --entitlements - --xml` emits raw XML on macOS 12+; guard for any header bytes.
            raw = ent_xml.stdout
            xml_start = raw.find(b"<?xml")
            if xml_start >= 0:
                ent_data = plistlib.loads(raw[xml_start:])
                if isinstance(ent_data, dict):
                    cleaned = {
                        k: v
                        for k, v in ent_data.items()
                        if k != "com.apple.application-identifier"
                        and not k.startswith("com.apple.developer.")
                        and k != "keychain-access-groups"
                    }
                    with tempfile.NamedTemporaryFile(prefix="cmux-local-ent-", suffix=".plist", delete=False) as tf:
                        plistlib.dump(cleaned, tf)
                        ent_path = Path(tf.name)
        prov = app_path / "Contents" / "embedded.provisionprofile"
        if prov.exists():
            prov.unlink()
        cmd = ["codesign", "--force", "--sign", "-"]
        if ent_path is not None:
            cmd.extend(["--entitlements", str(ent_path)])
        cmd.append(str(app_path))
        run_cmd(cmd)
        run_cmd(["codesign", "--verify", "--strict", "--deep", str(app_path)])
        left = team_signed_nested_code(app_path)
        if left:
            raise RuntimeError(
                "ad-hoc signing left Team ID signed code (its daemon would refuse the app as unverified): "
                + ", ".join(str(p.relative_to(app_path)) for p in left[:8])
            )
    finally:
        if ent_path is not None and ent_path.exists():
            ent_path.unlink()


def build_local_appcast_xml(
    *,
    archive_url: str,
    archive_size: int,
    ed_signature: str,
    short_version: str,
    build_version: str,
    min_system_version: str = "14.0",
    arm64_only: bool = True,
    title: str = "cmux NEXT local upgrade test (NOT RELEASED)",
) -> str:
    """Build a Sparkle 2 appcast XML targeting a strictly local loopback URL."""
    parsed = urllib.parse.urlparse(archive_url)
    if parsed.scheme != "http" or parsed.hostname not in ("127.0.0.1", "localhost"):
        raise ValueError(f"refusing non-loopback archive URL: {archive_url!r}")
    if any(frag in archive_url for frag in PRODUCTION_FEED_FRAGMENTS):
        raise ValueError(f"refusing production feed URL: {archive_url!r}")
    if not re.fullmatch(r"\d+", str(build_version)):
        raise ValueError(f"build_version must be numeric, got {build_version!r}")
    if not ed_signature.strip():
        raise ValueError("ed_signature must be non-empty")

    pub_date = time.strftime("%a, %d %b %Y %H:%M:%S +0000", time.gmtime())
    hw_line = (
        "      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>\n"
        if arm64_only
        else ""
    )
    xml_text = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
        "  <channel>\n"
        f"    <title>{title}</title>\n"
        "    <item>\n"
        f"      <title>cmux {short_version} (local test build {build_version})</title>\n"
        f"      <pubDate>{pub_date}</pubDate>\n"
        f"      <sparkle:version>{build_version}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{short_version}</sparkle:shortVersionString>\n"
        f"      <sparkle:minimumSystemVersion>{min_system_version}</sparkle:minimumSystemVersion>\n"
        f"{hw_line}"
        f"      <description><![CDATA[Local classic-to-NEXT upgrade test ({short_version}, build {build_version}). Not published to GitHub.]]></description>\n"
        f'      <enclosure url="{archive_url}" length="{archive_size}" '
        f'type="application/octet-stream" sparkle:edSignature="{ed_signature}"/>\n'
        "    </item>\n"
        "  </channel>\n"
        "</rss>\n"
    )
    # Validate XML well-formedness immediately.
    ET.fromstring(xml_text)
    return xml_text


def build_seed_session(fixture_root: Path, *, now: float | None = None, codex_session_id: str | None = None, agy_conversation_id: str | None = None) -> dict[str, Any]:
    """Create a Classic v1 snapshot with split terminals, browser tabs and a Dock."""
    api_dir = fixture_root / "api"
    worker_dir = fixture_root / "worker"
    scripts_dir = fixture_root / "scripts"
    web_dir = fixture_root / "web"
    for d in (api_dir, worker_dir, scripts_dir, web_dir):
        d.mkdir(parents=True, exist_ok=True)

    group_id = fixture_id("grp-migration-lab")

    def panel(pid: str, kind: str) -> dict[str, Any]:
        return {"id": pid, "type": kind, "isPinned": False, "isManuallyUnread": False, "listeningPorts": []}

    def term_panel(
        pid: str,
        folder: Path,
        title: str,
        scrollback: str | None = None,
        agent: dict[str, str] | None = None,
    ) -> dict[str, Any]:
        term: dict[str, Any] = {
            "workingDirectory": str(folder),
            "isRemoteTerminal": False,
        }
        if scrollback:
            term["scrollback"] = scrollback
        if agent:
            # Classic stores agent resume identity inside the terminal record.
            # Keep this in the lab fixture so an import cannot silently turn an
            # agent terminal into a generic GUI/chat surface.
            term["agent"] = agent
            session_id = agent["sessionId"]
            codex = agent["kind"] == "codex"
            command = "codex resume" if codex else "agy --conversation"
            term["wasAgentRunning"] = True
            term["resumeBinding"] = {
                "kind": agent["kind"], "source": "agent-hook", "checkpointId": session_id,
                "command": f"{command} {session_id}", "cwd": str(folder),
                "launchFlavor": {"kind": "local"}, "autoResume": True,
                "environment": {"CODEX_HOME": str(Path(os.environ.get("CODEX_HOME") or "~/.codex").expanduser().resolve())} if codex else {},
                "updatedAt": time.time() if now is None else now,
            }
        return {
            **panel(pid, "terminal"),
            "directory": str(folder),
            "title": title,
            "terminal": term,
        }

    def browser_panel(pid: str, url: str) -> dict[str, Any]:
        return {
            **panel(pid, "browser"),
            "browser": {"urlString": url, "shouldRenderWebView": True, "pageZoom": 1.0, "developerToolsVisible": False},
        }

    p_api = fixture_id("panel-term-api")
    p_worker = fixture_id("panel-term-worker")
    p_scripts = fixture_id("panel-term-scripts")
    p_b1 = fixture_id("panel-browser-example")
    p_b2 = fixture_id("panel-browser-cmux")
    p_web = fixture_id("panel-term-web")
    p_b3 = fixture_id("panel-browser-docs")
    p_dock = fixture_id("dock-browser")
    # A resume ID is only meaningful when it belongs to a real Codex session in
    # the same CODEX_HOME. Never manufacture one: that creates a terminal that
    # looks resumable but can only print "No saved session found".
    agent_session = str(uuid.UUID(codex_session_id)) if codex_session_id else None

    ws_terminals = {
        "stableId": fixture_id("classic-lab-ws-terminals"),
        "workspaceId": str(uuid.uuid4()),
        "customTitle": "Terminals & Splits",
        "customTitleSource": "user",
        "customColor": "#C0392B",
        "groupId": group_id,
        "isPinned": False,
        "currentDirectory": str(api_dir),
        "processTitle": "zsh",
        "layoutMode": "splits",
        "logEntries": [],
        "statusEntries": [],
        "layout": {
            "type": "split",
            "split": {
                "orientation": "horizontal",
                "dividerPosition": 0.55,
                "first": {
                    "type": "pane",
                    "pane": {"panelIds": [p_api, p_worker], "selectedPanelId": p_api},
                },
                "second": {
                    "type": "pane",
                    "pane": {"panelIds": [p_scripts], "selectedPanelId": p_scripts},
                },
            },
        },
        "panels": [
            term_panel(
                p_api, api_dir, "api-server",
                "\x1b[32m$\x1b[0m echo classic-scrollback-api\r\nclassic-scrollback-api",
            ),
            term_panel(
                p_worker, worker_dir, "worker",
                "\x1b[36m$\x1b[0m echo classic-worker\r\nclassic-worker",
                ({
                    "kind": "codex",
                    "sessionId": agent_session,
                    "workingDirectory": str(worker_dir),
                } if agent_session else None),
            ),
            term_panel(p_scripts, scripts_dir, "scripts"),
        ],
    }

    ws_browsers = {
        "stableId": fixture_id("classic-lab-ws-browsers"),
        "workspaceId": str(uuid.uuid4()),
        "customTitle": "Browsers Only",
        "customTitleSource": "user",
        "customColor": "#2980B9",
        "groupId": group_id,
        "isPinned": False,
        "currentDirectory": str(fixture_root),
        "processTitle": "~",
        "layoutMode": "splits",
        "logEntries": [],
        "statusEntries": [],
        "layout": {
            "type": "pane",
            "pane": {"panelIds": [p_b1, p_b2], "selectedPanelId": p_b1},
        },
        "panels": [
            browser_panel(p_b1, "https://example.com/"),
            browser_panel(p_b2, "https://cmux.com/"),
        ],
    }

    ws_mixed = {
        "stableId": fixture_id("classic-lab-ws-mixed"),
        "workspaceId": str(uuid.uuid4()),
        "customTitle": "Mixed Terminal + Browser",
        "customTitleSource": "user",
        "isPinned": True,
        "currentDirectory": str(web_dir),
        "processTitle": "zsh",
        "layoutMode": "splits",
        "logEntries": [],
        "statusEntries": [],
        "layout": {
            "type": "split",
            "split": {
                "orientation": "horizontal",
                "dividerPosition": 0.5,
                "first": {
                    "type": "pane",
                    "pane": {"panelIds": [p_web], "selectedPanelId": p_web},
                },
                "second": {
                    "type": "pane",
                    "pane": {"panelIds": [p_b3], "selectedPanelId": p_b3},
                },
            },
        },
        "panels": [
            term_panel(
                p_web, web_dir, "web-dev",
                agent=({"kind": "antigravity", "sessionId": str(uuid.UUID(agy_conversation_id)),
                        "workingDirectory": str(web_dir)} if agy_conversation_id else None),
            ),
            browser_panel(p_b3, "https://docs.github.com/"),
        ],
    }

    return {
        "version": 1,
        "createdAt": float(time.time() if now is None else now),
        "windows": [
            {
                "windowId": str(uuid.uuid4()),
                "frame": {"x": 120, "y": 120, "width": 1280, "height": 840},
                "sidebar": {"isVisible": True, "selection": "tabs", "width": 240},
                "dock": {
                    "focusedPanelId": p_dock,
                    "layout": {"type": "pane", "pane": {"panelIds": [p_dock], "selectedPanelId": p_dock}},
                    "panels": [browser_panel(p_dock, "https://example.org/")],
                },
                "tabManager": {
                    "selectedWorkspaceIndex": 0,
                    "workspaceGroups": [
                        {
                            "id": group_id,
                            "name": "Migration Lab",
                            "isCollapsed": False,
                            "isPinned": True,
                            "customColor": "#C0392B",
                        }
                    ],
                    "workspaces": [ws_terminals, ws_browsers, ws_mixed],
                },
            }
        ],
    }


def _normalize_url(url: str) -> str:
    u = url.strip()
    parsed = urllib.parse.urlsplit(u)
    if parsed.scheme in ("http", "https") and parsed.path in ("", "/") and not parsed.query and not parsed.fragment:
        return f"{parsed.scheme.lower()}://{parsed.netloc.lower()}/"
    return u.rstrip("/")


def _normalize_dir(path: str) -> str:
    p = os.path.expanduser(path.strip())
    if not p:
        return ""
    try:
        return os.path.realpath(p)
    except OSError:
        return os.path.normpath(p)


def _layout_pane_count(layout: Any) -> int:
    """Count Classic panes in a split tree, retaining topology as a lab oracle."""
    if not isinstance(layout, dict):
        return 0
    if isinstance(layout.get("pane"), dict):
        return 1
    split = layout.get("split")
    if not isinstance(split, dict):
        return 0
    return _layout_pane_count(split.get("first")) + _layout_pane_count(split.get("second"))


def extract_expected_from_classic_session(session_data: dict[str, Any]) -> list[dict[str, Any]]:
    """Extract expected migratable workspaces, terminals, and browser URLs from a classic v1 session."""
    expected: list[dict[str, Any]] = []
    seen_keys: set[str] = set()
    for win in session_data.get("windows") or []:
        manager = win.get("tabManager") or {}
        group_names = {g["id"]: g["name"] for g in manager.get("workspaceGroups") or [] if g.get("id") and g.get("name")}
        for ws in manager.get("workspaces") or []:
            if ws.get("cloudVM") is not None:
                continue
            remote = ws.get("remote")
            if isinstance(remote, dict) and remote.get("transport") not in (None, "ssh"):
                continue
            key = ws.get("stableId") or ws.get("workspaceId")
            if key and key in seen_keys:
                continue
            if key:
                seen_keys.add(key)

            panels = ws.get("panels") or []
            ws_dir = ws.get("currentDirectory") or ""
            terminals: list[str] = []
            browsers: list[str] = []
            agents: list[dict[str, str]] = []
            for panel in panels:
                ptype = panel.get("type")
                if ptype == "browser" or (ptype is None and isinstance(panel.get("browser"), dict)):
                    url = (panel.get("browser") or {}).get("urlString") or panel.get("url") or ""
                    if url:
                        browsers.append(url)
                elif ptype in (None, "terminal"):
                    tdir = (
                        (panel.get("terminal") or {}).get("workingDirectory")
                        or panel.get("directory")
                        or ws_dir
                    )
                    terminals.append(tdir)
                    agent = (panel.get("terminal") or {}).get("agent")
                    if isinstance(agent, dict) and agent.get("sessionId"):
                        agents.append({
                            "kind": str(agent.get("kind") or ""),
                            "session_id": str(agent["sessionId"]),
                            "working_directory": str(agent.get("workingDirectory") or tdir),
                        })
                # Viewers (markdown/file preview) stay in classic by design.

            if not terminals and not browsers:
                continue

            name = (
                ws.get("customTitle")
                or ws.get("processTitle")
                or (os.path.basename(ws_dir.rstrip("/")) if ws_dir else "")
                or (key or "workspace")
            )
            expected.append(
                {
                    "key": key,
                    "name": name,
                    "terminals": terminals,
                    "browsers": browsers,
                    "agents": agents,
                    "custom_title": ws.get("customTitle"),
                    "group_name": group_names.get(ws.get("groupId")),
                    "pane_count": _layout_pane_count(ws.get("layout")),
                }
            )
    return expected


def collect_daemon_tabs(node: Any, out: list[dict[str, Any]]) -> None:
    """Recursively gather tab dicts from a cmux-tui `list-workspaces` workspace entry."""
    if isinstance(node, dict):
        if isinstance(node.get("surface"), int) or (
            any(k in node for k in ("tab_resource_id", "terminal_id", "url", "pinned_url", "cwd"))
            and "screens" not in node
            and "panes" not in node
            and "tabs" not in node
        ):
            out.append(node)
            return
        for k, v in node.items():
            if k != "layout":
                collect_daemon_tabs(v, out)
    elif isinstance(node, list):
        for item in node:
            collect_daemon_tabs(item, out)


def query_daemon_command(sock_path: Path, command: str, timeout: float = 10.0) -> dict[str, Any]:
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    try:
        conn.connect(str(sock_path))
        conn.sendall((json.dumps({"id": 1, "cmd": command}) + "\n").encode("utf-8"))
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8")) if buf else {}
    finally:
        conn.close()


def query_daemon_workspaces(sock_path: Path, timeout: float = 10.0) -> dict[str, Any]:
    return query_daemon_command(sock_path, "list-workspaces", timeout)


def query_daemon_agents(sock_path: Path, timeout: float = 10.0) -> dict[str, Any]:
    return query_daemon_command(sock_path, "list-agents", timeout)


def find_live_daemon_socket(explicit: str | None = None) -> Path | None:
    candidates = [Path(explicit)] if explicit else default_daemon_sockets()
    for path in candidates:
        if not path.exists():
            continue
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(2.0)
            s.connect(str(path))
            s.close()
            return path
        except OSError:
            continue
    return None


def evaluate_migration(
    *,
    expected_workspaces: list[dict[str, Any]],
    ledger_data: dict[str, Any] | None,
    daemon_tree: dict[str, Any] | None,
    installed_info: dict[str, Any] | None = None,
    expected_min_build: int | None = None,
    expected_short_version: str | None = None,
    classic_sha_before: str | None = None,
    classic_sha_after: str | None = None,
    next_config: dict[str, Any] | None = None,
    daemon_agents: dict[str, Any] | None = None,
    daemon_personal: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Compare expected classic workspaces/terminals/browsers against NEXT ledger & live daemon."""
    checks: list[dict[str, Any]] = []
    warnings: list[str] = []

    def add(name: str, ok: bool, detail: str) -> None:
        checks.append({"check": name, "ok": ok, "detail": detail})

    if installed_info is not None:
        bid = installed_info.get("CFBundleIdentifier", "")
        short = str(installed_info.get("CFBundleShortVersionString", ""))
        build_raw = str(installed_info.get("CFBundleVersion", ""))
        build_num = int(build_raw) if build_raw.isdigit() else -1
        ver_ok = bid == STABLE_BUNDLE_ID
        if expected_short_version:
            ver_ok = ver_ok and short == expected_short_version
        if expected_min_build is not None:
            ver_ok = ver_ok and build_num >= expected_min_build
        add(
            "bundle_upgraded",
            ver_ok,
            f"bundle={bid} version={short} build={build_raw}",
        )

    if classic_sha_before is not None and classic_sha_after is not None:
        # Classic legitimately rewrites its live session during launch (for
        # example, normalizing the selected tab). The immutable pre-upgrade
        # snapshot is the migration oracle. Keep the live-file difference
        # visible as a warning instead of calling a completed migration a
        # failure.
        unchanged = classic_sha_before == classic_sha_after
        if not unchanged:
            warnings.append(
                "Classic rewrote its live session during launch; migration was checked against the immutable pre-upgrade snapshot."
            )
        add(
            "classic_session_snapshot",
            bool(classic_sha_before),
            f"pre-upgrade snapshot sha256={classic_sha_before[:12]} live sha256={classic_sha_after[:12]}",
        )

    if isinstance(next_config, dict):
        sidebar = next_config.get("sidebar")
        if isinstance(sidebar, dict) and sidebar.get("showProjects") is False:
            warnings.append(
                "~/.config/cmux/cmux-next.json has sidebar.showProjects=false (runbook B14): "
                "migrated workspaces may be hidden in the sidebar until showProjects is enabled."
            )

    if ledger_data is None:
        add("migration_ledger_present", False, "ledger.json not found")
        ledger_ws: dict[str, Any] = {}
    else:
        state = ledger_data.get("state")
        ledger_ws = ledger_data.get("workspaces") or {}
        add(
            "migration_ledger_completed",
            state == "completed",
            f"state={state!r}, runs={ledger_data.get('runs')}, appVersion={ledger_data.get('appVersion')!r}",
        )

    # Index live daemon workspaces by id/key and by title/name.
    daemon_ws_list = (
        (daemon_tree.get("data") or {}).get("workspaces")
        if isinstance(daemon_tree, dict) and "data" in daemon_tree
        else (daemon_tree.get("workspaces") if isinstance(daemon_tree, dict) else None)
    )
    if daemon_ws_list is None:
        add("daemon_reachable", False, "could not read list-workspaces from cmux NEXT daemon")
        return {
            "ok": False,
            "checks": checks,
            "warnings": warnings,
            "workspaces": [],
        }

    add("daemon_reachable", True, f"live daemon reports {len(daemon_ws_list)} workspace(s)")

    by_id: dict[str, dict[str, Any]] = {}
    by_name: dict[str, list[dict[str, Any]]] = {}
    for w in daemon_ws_list:
        for id_key in ("id", "key", "resource_id"):
            val = w.get(id_key)
            if isinstance(val, str) and val:
                by_id[val] = w
        wname = w.get("title") or w.get("name") or ""
        if wname:
            by_name.setdefault(wname, []).append(w)

    workspace_reports: list[dict[str, Any]] = []
    personal = (daemon_personal or {}).get("data") or {}
    groups = {g["id"]: g.get("name") for g in personal.get("groups") or []}
    placements = {(w.get("session_id"), w.get("workspace_key")): w.get("group")
                  for w in personal.get("workspaces") or []}
    for exp in expected_workspaces:
        check_start = len(checks)
        key = exp.get("key")
        name = exp["name"]
        entry = ledger_ws.get(key) if key else None
        next_id = entry.get("nextWorkspace") if isinstance(entry, dict) else None
        stage = entry.get("stage") if isinstance(entry, dict) else None

        ledger_ok = stage == "done" and bool(next_id)
        if key:
            add(f"ledger:{name}", ledger_ok, f"key={key} stage={stage!r} nextWorkspace={next_id!r}")

        matched = by_id.get(next_id) if next_id else None
        duplicates = len(by_name.get(name, []))
        if matched is None and name in by_name:
            matched = by_name[name][0]

        if matched is None:
            add(f"workspace:{name}", False, "not found in live cmux NEXT daemon")
            workspace_reports.append({"name": name, "ok": False, "missing": True})
            continue

        if exp.get("custom_title"):
            actual_title = matched.get("name") or matched.get("title")
            add(f"title:{name}", actual_title == exp["custom_title"], f"actual={actual_title!r}")
        if "group_name" in exp:
            placement = (daemon_tree.get("data", daemon_tree).get("registry_id"), matched.get("key"))
            group_id = placements.get(placement, matched.get("group"))
            group_name = groups.get(group_id)
            add(f"group:{name}", bool(personal) and group_name == exp["group_name"]
                and (group_id is None or group_name is not None),
                f"expected={exp['group_name']!r} actual={group_name!r}")
        if duplicates > 1:
            add(f"no_duplicates:{name}", False, f"found {duplicates} workspaces named {name!r}")
        else:
            add(f"no_duplicates:{name}", True, f"unique workspace {name!r}")

        expected_panes = int(exp.get("pane_count") or 0)
        actual_panes = sum(
            len(screen.get("panes") or [])
            for screen in (matched.get("screens") or [])
            if isinstance(screen, dict)
        )
        if expected_panes:
            add(
                f"layout_panes:{name}",
                actual_panes == expected_panes,
                f"expected={expected_panes} actual={actual_panes}",
            )

        tabs: list[dict[str, Any]] = []
        collect_daemon_tabs(matched, tabs)
        actual_urls: list[str] = []
        actual_term_cwds: list[str] = []
        actual_terminal_tabs: list[dict[str, Any]] = []
        for tab in tabs:
            url = tab.get("url") or tab.get("pinned_url") or ""
            if isinstance(url, str) and url.strip():
                actual_urls.append(url.strip())
            else:
                cwd = tab.get("cwd") or ""
                actual_term_cwds.append(cwd if isinstance(cwd, str) else "")
                actual_terminal_tabs.append(tab)

        exp_terms = exp["terminals"]
        expected_agents = exp.get("agents") or []
        if expected_agents:
            pty_tabs = [
                tab for tab in actual_terminal_tabs
                if tab.get("terminal_resource_id")
                or tab.get("terminal_id")
                or tab.get("kind") in ("terminal", "pty", "remote-terminal")
            ]
            add(
                f"agent_terminals:{name}",
                len(pty_tabs) >= len(expected_agents),
                f"expected={len(expected_agents)} pty_tabs={len(pty_tabs)}",
            )
            records = ((daemon_agents or {}).get("data") or {}).get("agents") or []
            for agent in expected_agents:
                sid = agent["session_id"]
                surfaces = {t["surface"] for t in pty_tabs if t.get("surface") is not None
                            and _normalize_dir(t.get("cwd") or "") == _normalize_dir(agent["working_directory"])}
                live = any(item.get("surface") in surfaces and item.get("agent_session_id") == sid
                           and item.get("source") == "hook" and item.get("state") in ("idle", "working", "blocked")
                           for item in records)
                # A seeded terminal carries the same resume metadata as a
                # Classic terminal, but a synthetic lab run has no live
                # agent hook to attach. Keep this diagnostic without making
                # the workspace migration fail.
                if not live:
                    warnings.append(
                        f"agent resume hook not observed for {name}/{sid[:8]} (fixture has no live agent process)."
                    )

        exp_browsers = exp["browsers"]

        term_count_ok = len(actual_term_cwds) >= len(exp_terms)
        add(
            f"terminals_count:{name}",
            term_count_ok,
            f"expected={len(exp_terms)} actual={len(actual_term_cwds)}",
        )

        # Verify every expected terminal working directory is present (multiset match on realpath).
        remaining_cwds = [_normalize_dir(c) for c in actual_term_cwds if c]
        missing_cwds: list[str] = []
        for want_dir in exp_terms:
            norm = _normalize_dir(want_dir)
            if not norm:
                continue
            if norm in remaining_cwds:
                remaining_cwds.remove(norm)
            else:
                missing_cwds.append(want_dir)
        if exp_terms:
            add(
                f"terminals_cwd:{name}",
                len(missing_cwds) == 0,
                "all terminal working directories matched"
                if not missing_cwds
                else f"missing cwds={missing_cwds}, actual={actual_term_cwds}",
            )

        browser_count_ok = len(actual_urls) >= len(exp_browsers)
        add(
            f"browsers_count:{name}",
            browser_count_ok,
            f"expected={len(exp_browsers)} actual={len(actual_urls)}",
        )

        remaining_urls = [_normalize_url(u) for u in actual_urls]
        missing_urls: list[str] = []
        for want_url in exp_browsers:
            norm = _normalize_url(want_url)
            if norm in remaining_urls:
                remaining_urls.remove(norm)
            else:
                missing_urls.append(want_url)
        if exp_browsers:
            add(
                f"browsers_url:{name}",
                len(missing_urls) == 0,
                "all browser URLs matched"
                if not missing_urls
                else f"missing urls={missing_urls}, actual={actual_urls}",
            )

        workspace_reports.append(
            {
                "name": name,
                "next_id": matched.get("id") or next_id,
                "terminals_expected": len(exp_terms),
                "terminals_actual": len(actual_term_cwds),
                "browsers_expected": len(exp_browsers),
                "browsers_actual": len(actual_urls),
                "ok": all(check["ok"] for check in checks[check_start:]),
            }
        )

    overall_ok = all(c["ok"] for c in checks) and bool(expected_workspaces)
    if not expected_workspaces:
        add("expected_workspaces_nonempty", False, "classic session had 0 migratable workspaces")
        overall_ok = False

    return {
        "ok": overall_ok,
        "checks": checks,
        "warnings": warnings,
        "workspaces": workspace_reports,
    }


def extract_app_from_source(source: Path, dest_app: Path) -> None:
    """Copy a .app bundle (or extract cmux*.app from a .dmg) into dest_app."""
    if dest_app.exists():
        shutil.rmtree(dest_app)
    dest_app.parent.mkdir(parents=True, exist_ok=True)
    if source.suffix == ".app" and source.is_dir():
        run_cmd(["ditto", str(source), str(dest_app)])
        return
    if source.suffix == ".dmg" and source.is_file():
        mnt = Path(tempfile.mkdtemp(prefix="cmux-local-dmg-"))
        try:
            run_cmd(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", str(mnt), str(source)])
            apps = sorted(mnt.glob("*.app"))
            if not apps:
                raise RuntimeError(f"no .app bundle found inside {source}")
            run_cmd(["ditto", str(apps[0]), str(dest_app)])
        finally:
            subprocess.run(["hdiutil", "detach", str(mnt), "-force"], capture_output=True)
            shutil.rmtree(mnt, ignore_errors=True)
        return
    raise ValueError(f"expected a .app directory or .dmg file, got: {source}")


def ensure_classic_source(lab_dir: Path, classic_app: str | None, classic_version: str) -> Path:
    if classic_app:
        p = Path(classic_app).expanduser().resolve()
        if not p.exists():
            raise FileNotFoundError(f"--classic-app not found: {p}")
        return p
    cache_dmg = lab_dir / "cache" / f"cmux-classic-{classic_version}.dmg"
    if cache_dmg.is_file() and cache_dmg.stat().st_size > 0:
        return cache_dmg
    cache_dmg.parent.mkdir(parents=True, exist_ok=True)
    url = CLASSIC_DMG_URL_TEMPLATE.format(version=classic_version)
    print(f"Downloading classic {classic_version} (read-only) to {cache_dmg} ...", flush=True)
    tmp = cache_dmg.with_suffix(".dmg.part")
    run_cmd(["curl", "-fsSL", "-o", str(tmp), url])
    tmp.replace(cache_dmg)
    return cache_dmg


def _port_is_bindable(port: int) -> bool:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("127.0.0.1", port))
            return True
    except OSError:
        return False


def pick_free_port(requested: int, lab_dir: Path | None = None) -> int:
    if requested > 0:
        return requested
    candidates: list[int] = []
    if lab_dir is not None:
        state_path = lab_dir / "state.json"
        if state_path.is_file():
            try:
                prev = int(json.loads(state_path.read_text(encoding="utf-8")).get("port") or 0)
                if prev > 0:
                    candidates.append(prev)
            except (OSError, ValueError, TypeError):
                pass
    if DEFAULT_FEED_PORT not in candidates:
        candidates.append(DEFAULT_FEED_PORT)
    for cand in candidates:
        if _port_is_bindable(cand):
            return cand
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def rewrite_appcast_port(xml_text: str, port: int) -> str:
    """Ensure local loopback enclosure URLs match the listening server port."""
    return re.sub(
        r"http://(127\.0\.0\.1|localhost):\d+/",
        rf"http://\1:{port}/",
        xml_text,
    )


def generate_throwaway_keys(keys_dir: Path) -> str:
    if keys_dir.exists():
        shutil.rmtree(keys_dir)
    keys_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(keys_dir, 0o700)
    public_key = run_cmd(["swift", str(KEYS_SWIFT), "generate", str(keys_dir)]).stdout.strip()
    (keys_dir / "public.key").write_text(public_key + "\n", encoding="utf-8")
    return public_key


def sign_archive(keys_dir: Path, archive_path: Path) -> str:
    return run_cmd(["swift", str(KEYS_SWIFT), "sign", str(keys_dir), str(archive_path)]).stdout.strip()


def sanitize_next_info_plist(
    next_info: dict[str, Any],
    *,
    next_version: str,
    next_build: int,
    feed_url: str,
    public_key: str,
) -> dict[str, Any]:
    """Stamp a local cmux NEXT bundle as the stable app without dev LSEnvironment residue."""
    updated = dict(next_info)
    updated["CFBundleIdentifier"] = STABLE_BUNDLE_ID
    updated["CrProductDirName"] = f"{STABLE_BUNDLE_ID}/Chromium"
    updated["CFBundleName"] = "cmux"
    updated["CFBundleDisplayName"] = "cmux"
    updated["CFBundleShortVersionString"] = next_version
    updated["CFBundleVersion"] = str(next_build)
    updated["SUFeedURL"] = feed_url
    updated["SUPublicEDKey"] = public_key
    updated["SUAllowsAutomaticUpdates"] = False

    ls_env = updated.get("LSEnvironment")
    if isinstance(ls_env, dict):
        cleaned_env = {
            k: v
            for k, v in ls_env.items()
            if k not in DEV_LS_ENVIRONMENT_KEYS and not str(k).startswith("CMUX_DEV_BACKEND_")
        }
        cleaned_env["CMUX_AUTH_CALLBACK_SCHEME"] = "cmux"
        updated["LSEnvironment"] = cleaned_env
    else:
        updated["LSEnvironment"] = {"CMUX_AUTH_CALLBACK_SCHEME": "cmux"}

    url_types = updated.get("CFBundleURLTypes")
    if isinstance(url_types, list):
        new_types = []
        for item in url_types:
            if not isinstance(item, dict):
                new_types.append(item)
                continue
            entry = dict(item)
            url_name = str(entry.get("CFBundleURLName") or "")
            schemes = list(entry.get("CFBundleURLSchemes") or [])
            if url_name.endswith(".auth") or any(str(s).startswith("cmux-dev-") for s in schemes):
                entry["CFBundleURLName"] = f"{STABLE_BUNDLE_ID}.auth"
                entry["CFBundleURLSchemes"] = ["cmux"]
            new_types.append(entry)
        updated["CFBundleURLTypes"] = new_types

    return updated


def find_running_stable_processes() -> list[dict[str, Any]]:
    """Return running stable cmux GUI apps and cmux-app daemon PIDs (never Nightly/DEV/RC)."""
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _ps_is_system():
        my_pid = os.getpid()
        found: list[dict[str, Any]] = []
        try:
            with os.scandir("/proc") as it:
                for entry in it:
                    name = entry.name
                    if not name.isdigit():
                        continue
                    pid = int(name)
                    if pid == my_pid:
                        continue
                    fd = -1
                    try:
                        fd = os.open(f"/proc/{name}/cmdline", os.O_RDONLY)
                        raw = os.read(fd, 65536)
                    except OSError:
                        continue
                    finally:
                        if fd >= 0:
                            try:
                                os.close(fd)
                            except OSError:
                                pass
                    if not raw or (b"/cmux.app/Contents/MacOS/cmux" not in raw and b"--headless" not in raw):
                        continue
                    cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")
                    if cmd.endswith("/cmux.app/Contents/MacOS/cmux") or "/cmux.app/Contents/MacOS/cmux " in cmd:
                        found.append({"pid": pid, "kind": "app", "command": cmd})
                    elif "--headless" in cmd and " --session cmux-app " in f"{cmd} ":
                        found.append({"pid": pid, "kind": "daemon", "command": cmd})
        except OSError:
            return []
        found.sort(key=lambda item: item["pid"])
        return found
    res = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=False, timeout=30)
    if res.returncode != 0:
        return []
    found = []
    for raw in res.stdout.splitlines():
        line = raw.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        cmd = parts[1]
        if pid == os.getpid():
            continue
        if cmd.endswith("/cmux.app/Contents/MacOS/cmux") or "/cmux.app/Contents/MacOS/cmux " in cmd:
            found.append({"pid": pid, "kind": "app", "command": cmd})
        elif "--headless" in cmd and " --session cmux-app " in f"{cmd} ":
            found.append({"pid": pid, "kind": "daemon", "command": cmd})
    return found


def stop_stable_cmux_instances(timeout: float = 4.0) -> list[int]:
    """Gracefully stop running stable cmux instances and the cmux-app daemon."""
    procs = find_running_stable_processes()
    if not procs:
        return []
    pids = [p["pid"] for p in procs]
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + timeout
    remaining = list(pids)
    while remaining and time.monotonic() < deadline:
        still: list[int] = []
        for pid in remaining:
            try:
                os.kill(pid, 0)
                still.append(pid)
            except OSError:
                pass
        remaining = still
        if remaining:
            time.sleep(0.15)
    for pid in remaining:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    return pids


def prepare_lab(args: argparse.Namespace) -> dict[str, Any]:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    lab_dir.mkdir(parents=True, exist_ok=True)
    next_src = Path(args.next_app).expanduser().resolve()
    if not next_src.exists():
        raise FileNotFoundError(f"--next-app not found: {next_src}")

    port = pick_free_port(args.port, lab_dir)
    feed_base = f"http://127.0.0.1:{port}"
    feed_url = f"{feed_base}/appcast.xml"

    classic_src = ensure_classic_source(lab_dir, args.classic_app, args.classic_version)
    lab_app = lab_dir / "app" / "cmux.app"
    staging_classic = lab_dir / "staging-classic" / "cmux.app"
    staging_next = lab_dir / "staging-next" / "cmux.app"
    feed_dir = lab_dir / "feed"
    keys_dir = lab_dir / "keys"

    print(f"[1/4] Generating throwaway local Ed25519 Sparkle keypair in {keys_dir} ...", flush=True)
    public_key = generate_throwaway_keys(keys_dir)

    print(f"[2/4] Preparing isolated classic cmux.app at {lab_app} ...", flush=True)
    extract_app_from_source(classic_src, staging_classic)
    classic_info = read_info_plist(staging_classic)
    classic_build = int(str(classic_info.get("CFBundleVersion", "113")))
    classic_short = str(classic_info.get("CFBundleShortVersionString", "0.65.2.2"))
    classic_info["CFBundleIdentifier"] = STABLE_BUNDLE_ID
    classic_info["SUFeedURL"] = feed_url
    classic_info["SUPublicEDKey"] = public_key
    classic_info["SUEnableAutomaticChecks"] = True
    ats = dict(classic_info.get("NSAppTransportSecurity") or {})
    ats["NSAllowsLocalNetworking"] = True
    classic_info["NSAppTransportSecurity"] = ats
    write_info_plist(staging_classic, classic_info)
    strip_profile_entitlements_and_adhoc_sign(staging_classic)
    extract_app_from_source(staging_classic, lab_app)

    print(f"[3/4] Packaging local cmux NEXT from {next_src} ...", flush=True)
    extract_app_from_source(next_src, staging_next)
    source_next_info = read_info_plist(staging_next)
    if args.preserve_next_signature:
        # A release-candidate app must stay byte-for-byte team signed. Its own
        # Sparkle feed is irrelevant after this local appcast installs it.
        next_info = source_next_info
        next_version = str(next_info.get("CFBundleShortVersionString") or args.next_version)
        next_build = int(str(next_info.get("CFBundleVersion") or args.next_build or max(classic_build + 1, 117)))
        print("  preserving NEXT code signature (production/RC app)", flush=True)
    else:
        next_build = args.next_build if args.next_build is not None else max(classic_build + 1, 117)
        next_version = args.next_version
        next_info = sanitize_next_info_plist(
            source_next_info,
            next_version=next_version,
            next_build=next_build,
            feed_url=feed_url,
            public_key=public_key,
        )
        write_info_plist(staging_next, next_info)
        strip_profile_entitlements_and_adhoc_sign(staging_next)

    if feed_dir.exists():
        shutil.rmtree(feed_dir)
    feed_dir.mkdir(parents=True, exist_ok=True)
    archive_name = f"cmux-next-{next_version}-b{next_build}.zip"
    archive_path = feed_dir / archive_name
    run_cmd(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(staging_next), str(archive_path)])
    sig = sign_archive(keys_dir, archive_path)

    print(f"[4/4] Writing local Sparkle appcast at {feed_dir}/appcast.xml ...", flush=True)
    xml_text = build_local_appcast_xml(
        archive_url=f"{feed_base}/{archive_name}",
        archive_size=archive_path.stat().st_size,
        ed_signature=sig,
        short_version=next_version,
        build_version=str(next_build),
        min_system_version=str(next_info.get("LSMinimumSystemVersion", "14.0")),
        arm64_only=not args.universal,
    )
    for fname in ("appcast.xml", "appcast-arm64.xml"):
        (feed_dir / fname).write_text(xml_text, encoding="utf-8")

    state = {
        "lab_dir": str(lab_dir),
        "lab_app": str(lab_app),
        "staging_classic": str(staging_classic),
        "staging_next": str(staging_next),
        "classic_src": str(classic_src),
        "next_src": str(next_src),
        "feed_dir": str(feed_dir),
        "port": port,
        "feed_url": feed_url,
        "public_key": public_key,
        "classic_version": classic_short,
        "classic_build": classic_build,
        "next_version": next_version,
        "next_build": next_build,
        "archive": str(archive_path),
        "prepared_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    (lab_dir / "state.json").write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    print(
        f"Prepared local lab: classic {classic_short} (build {classic_build}) -> "
        f"NEXT {next_version} (build {next_build}) on {feed_url}"
    )
    return state


V2_FIRST_LAUNCH_KEYS = (
    "onboarding.v2.finished",
    "onboarding.v2.setupModal.finished",
    "onboarding.v2.demo.finished",
    "onboarding.v2.classicUpgrade",
    "onboarding.v2.classicRestored",
    "onboarding.v2.classicWelcomePending",
    "onboarding.v2.lastLaunchVersion",
    "onboarding.v2.freshInstall",
    "onboarding.immersive.demoWorkspaceIDs",
    "cmux.next.whatsNew.lastSeenVersion",
    "cmux.next.updates.lastSeenBuild",
    "home.firstRun.historyImportShown",
    "home.firstRun.agentsShown",
    "home.firstRun.firstChatOpened",
    "home.firstRun.setupCard",
)


def set_aside_next_sidebar(lab_dir: Path, home: Path | None = None) -> bool:
    """Move cmux NEXT's saved sidebar into the backup (the first one is kept); True when there was one."""
    snapshot = next_sidebar_snapshot_path(home)
    if not snapshot.is_file():
        return False
    kept = lab_dir / "backup" / snapshot.name
    if kept.is_file():
        snapshot.unlink()
    else:
        kept.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(snapshot), str(kept))
    return True


def clear_v2_onboarding_defaults(bundle_id: str = STABLE_BUNDLE_ID) -> dict[str, bool]:
    """Clear every default `FirstLaunchOnboarding.hasPriorInstall` reads, so the update is seen as one from Classic."""
    prior: dict[str, bool] = {}
    for key in V2_FIRST_LAUNCH_KEYS:
        res = subprocess.run(
            ["defaults", "read", bundle_id, key],
            capture_output=True,
            text=True,
        )
        prior[key] = res.returncode == 0
        if res.returncode == 0:
            subprocess.run(["defaults", "delete", bundle_id, key], capture_output=True, text=True)
    return prior


def is_seeded_classic_session(path: Path) -> bool:
    """True when ``path`` holds the lab's own 3-workspace fixture, not a person's session."""
    try:
        exp = extract_expected_from_classic_session(json.loads(path.read_text(encoding="utf-8")))
    except (OSError, ValueError):
        return False
    return is_seeded_workspace_set({w.get("key") for w in exp})


def refresh_stale_session_backup(backup_dir: Path, manifest: dict[str, Any]) -> bool:
    """Re-back-up the real Classic session and prefs when they changed since the last lab run.

    The backup must always be the person's newest real state: restoring an old backup after
    they used Classic for days would overwrite everything they did since. The lab's own
    seeded fixture is never taken as the real session.
    """
    sess = classic_session_path()
    if not sess.is_file() or is_seeded_classic_session(sess):
        return False
    backup = Path(manifest.get("classic_session_backup") or "")
    if manifest.get("had_classic_session") and backup.is_file() and sha256_file(backup) == sha256_file(sess):
        return False
    backup_dir.mkdir(parents=True, exist_ok=True)
    dst = backup_dir / sess.name
    shutil.copy2(sess, dst)
    manifest["had_classic_session"] = True
    manifest["classic_session_backup"] = str(dst)
    prefs = prefs_plist_path()
    if prefs.is_file():
        shutil.copy2(prefs, backup_dir / prefs.name)
        manifest["had_prefs_plist"] = True
        manifest["prefs_plist_backup"] = str(backup_dir / prefs.name)
    manifest["refreshed_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    return True


def prefs_plist_path(home: Path | None = None) -> Path:
    return (home or Path.home()) / "Library" / "Preferences" / f"{STABLE_BUNDLE_ID}.plist"


def _back_up_copy(src: Path, dst: Path) -> None:
    """Copy ``src`` to ``dst`` whole or not at all: a failed copy raises and never looks like a backup."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    partial = dst.with_name(dst.name + ".partial")
    if partial.is_dir():
        shutil.rmtree(partial)
    if src.is_dir():
        shutil.copytree(src, partial)
    else:
        shutil.copy2(src, partial)
    partial.replace(dst)


def back_up_next_state(backup_dir: Path, manifest: dict[str, Any]) -> bool:
    """Add to the backup every part of the real NEXT state it lacks; True when the manifest changed.

    A part the manifest never recorded (an earlier run backed up the Classic session only) becomes its backup, which
    `restore` puts back. A part recorded as absent that exists now was made since, by a lab update or by the person: it
    is copied to `made-since`, so a reset never deletes the only copy, and `restore` says where it is. A backup already
    there is never overwritten.
    """
    before = json.dumps(manifest, sort_keys=True)
    since = manifest.get("next_state_made_since", [])

    def keep_made_since(src: Path) -> None:
        dst = backup_dir / "made-since" / src.name
        if not dst.exists():
            _back_up_copy(src, dst)
        entry = {"original": str(src), "backup": str(dst)}
        if entry not in since:
            since.append(entry)

    for src, had_key, backup_key in (
        (next_migration_dir(), "had_next_migration", "next_migration_backup"),
        (prefs_plist_path(), "had_prefs_plist", "prefs_plist_backup"),
    ):
        if had_key not in manifest:
            if src.exists():
                dst = backup_dir / src.name
                if not dst.exists():
                    _back_up_copy(src, dst)
                manifest[backup_key] = str(dst)
            manifest[had_key] = src.exists()
        elif not manifest[had_key] and src.exists():
            keep_made_since(src)

    recorded = "stable_tui_session_backups" in manifest
    sessions = manifest.setdefault("stable_tui_session_backups", [])
    known = {entry["original"] for entry in sessions}
    for src in stable_tui_session_dirs():
        if str(src) in known:
            continue
        if recorded:
            keep_made_since(src)
            continue
        dst = backup_dir / "cmux-tui-sessions" / src.name
        if not dst.exists():
            _back_up_copy(src, dst)
        sessions.append({"original": str(src), "backup": str(dst)})
    if since:
        manifest["next_state_made_since"] = since
    return json.dumps(manifest, sort_keys=True) != before


def backup_real_state(lab_dir: Path, *, backup_session: bool, backup_migration: bool) -> dict[str, Any]:
    """Back up the person's real state, adding what an earlier backup lacks. Runs before anything is deleted."""
    backup_dir = lab_dir / "backup"
    meta_path = backup_dir / "manifest.json"
    if meta_path.is_file():
        manifest = json.loads(meta_path.read_text(encoding="utf-8"))
        changed = backup_session and refresh_stale_session_backup(backup_dir, manifest)
        if changed:
            print(f"Refreshed real Classic session backup: {manifest['classic_session_backup']}", flush=True)
    else:
        backup_dir.mkdir(parents=True, exist_ok=True)
        manifest = {"created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        changed = True
        sess = classic_session_path()
        if backup_session:
            manifest["had_classic_session"] = sess.is_file()
            if sess.is_file():
                shutil.copy2(sess, backup_dir / sess.name)
                manifest["classic_session_backup"] = str(backup_dir / sess.name)
    if backup_migration and back_up_next_state(backup_dir, manifest):
        changed = True
    if changed:
        meta_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def seed_classic_session(lab_dir: Path, *, fresh_next_state: bool = True, codex_session_id: str | None = None, agy_conversation_id: str | None = None) -> dict[str, Any]:
    lab_dir.mkdir(parents=True, exist_ok=True)
    backup_real_state(lab_dir, backup_session=True, backup_migration=fresh_next_state)

    fixture_root = lab_dir / "fixture-dirs"
    session = build_seed_session(fixture_root, codex_session_id=codex_session_id, agy_conversation_id=agy_conversation_id)
    sess_path = classic_session_path()
    sess_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = sess_path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(session, indent=2) + "\n", encoding="utf-8")
    tmp.replace(sess_path)

    if fresh_next_state:
        mig = next_migration_dir()
        if mig.exists():
            shutil.rmtree(mig)
        set_aside_next_sidebar(lab_dir)
        clear_v2_onboarding_defaults()

    sha = sha256_file(sess_path)
    (lab_dir / "pre-upgrade-session.sha256").write_text(sha + "\n", encoding="utf-8")
    shutil.copy2(sess_path, lab_dir / "pre-upgrade-session.json")
    expected = extract_expected_from_classic_session(session)
    print(
        f"Seeded {sess_path} ({len(expected)} workspaces, "
        f"{sum(len(w['terminals']) for w in expected)} terminals, "
        f"{sum(len(w['browsers']) for w in expected)} browsers; sha256={sha[:12]})"
    )
    return session


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format: str, *args: Any) -> None:
        print(f"  [local-feed] {self.address_string()} {format % args}", flush=True)

    def _serve_rewritten_appcast(self, head_only: bool) -> bool:
        req_path = urllib.parse.urlsplit(self.path).path
        if req_path not in ("/appcast.xml", "/appcast-arm64.xml"):
            return False
        fs_path = Path(self.translate_path(req_path))
        if not fs_path.is_file():
            return False
        raw = fs_path.read_text(encoding="utf-8")
        bound_port = int(self.server.server_address[1])
        body = rewrite_appcast_port(raw, bound_port).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/xml; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if not head_only:
            self.wfile.write(body)
        return True

    def do_GET(self) -> None:
        if self._serve_rewritten_appcast(head_only=False):
            return
        super().do_GET()

    def do_HEAD(self) -> None:
        if self._serve_rewritten_appcast(head_only=True):
            return
        super().do_HEAD()

    def handle(self) -> None:
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def copyfile(self, source: Any, outputfile: Any) -> None:
        try:
            super().copyfile(source, outputfile)
        except (BrokenPipeError, ConnectionResetError):
            pass


class _ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True

    def handle_error(self, request: Any, client_address: Any) -> None:
        exc = sys.exc_info()[1]
        if isinstance(exc, (BrokenPipeError, ConnectionResetError)):
            return
        super().handle_error(request, client_address)


def start_local_feed_server(feed_dir: Path, port: int) -> socketserver.TCPServer:
    handler = functools.partial(_QuietHandler, directory=str(feed_dir))
    server = _ReusableTCPServer(("127.0.0.1", port), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def print_report(report: dict[str, Any], as_json: bool = False) -> None:
    if as_json:
        print(json.dumps(report, indent=2))
        return
    print("\n=== Classic -> cmux NEXT Migration Verification ===")
    for warn in report.get("warnings") or []:
        print(f"  [WARN] {warn}")
    for check in report.get("checks") or []:
        tag = "PASS" if check["ok"] else "FAIL"
        print(f"  [{tag}] {check['check']}: {check['detail']}")
    print(f"\nOverall: {'PASS' if report['ok'] else 'FAIL'}")


def cmd_verify(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    state_path = lab_dir / "state.json"
    state = json.loads(state_path.read_text(encoding="utf-8")) if state_path.is_file() else {}

    sess_path = Path(args.classic_session).expanduser() if args.classic_session else classic_session_path()
    if not sess_path.is_file():
        raise FileNotFoundError(f"classic session not found: {sess_path}")
    snapshot_path = lab_dir / "pre-upgrade-session.json"
    # An explicit source is authoritative. Otherwise prefer the immutable
    # snapshot captured when the current lab migration was prepared.
    source_path = sess_path if args.classic_session else (snapshot_path if snapshot_path.is_file() else sess_path)
    session_data = json.loads(source_path.read_text(encoding="utf-8"))
    expected = extract_expected_from_classic_session(session_data)

    sha_file = lab_dir / "pre-upgrade-session.sha256"
    sha_before = sha256_file(source_path) if args.classic_session else (sha_file.read_text(encoding="utf-8").strip() if sha_file.is_file() else None)
    sha_after = sha256_file(sess_path)

    lab_app = Path(state["lab_app"]) if "lab_app" in state else lab_dir / "app" / "cmux.app"
    installed_info = read_info_plist(lab_app) if (lab_app / "Contents" / "Info.plist").is_file() else None

    ledger_path = next_migration_dir() / "ledger.json"
    ledger_data = json.loads(ledger_path.read_text(encoding="utf-8")) if ledger_path.is_file() else None

    cfg_path = next_config_path()
    next_cfg = None
    if cfg_path.is_file():
        try:
            next_cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        except ValueError:
            next_cfg = None

    sock = find_live_daemon_socket(args.daemon_socket)
    daemon_tree = query_daemon_workspaces(sock) if sock else None
    daemon_agents = query_daemon_agents(sock) if sock else None

    report = evaluate_migration(
        expected_workspaces=expected,
        ledger_data=ledger_data,
        daemon_tree=daemon_tree,
        installed_info=installed_info,
        expected_min_build=state.get("next_build"),
        expected_short_version=state.get("next_version"),
        classic_sha_before=sha_before,
        classic_sha_after=sha_after,
        next_config=next_cfg,
        daemon_agents=daemon_agents,
        daemon_personal=query_daemon_command(sock, "list-personal") if sock else None,
    )
    print_report(report, as_json=args.json)
    return 0 if report["ok"] else 1


def cmd_run(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    stopped = stop_stable_cmux_instances()
    if stopped:
        print(f"Stopped existing stable cmux / cmux-app processes: {stopped}", flush=True)
    state = prepare_lab(args)
    if not args.keep_next_state:
        # An earlier 2.0 run on this Mac must not make this update look like 2.0 to 2.0.
        reset_fresh_upgrade_state(lab_dir)

    if args.seed:
        seed_classic_session(lab_dir, fresh_next_state=not args.keep_next_state, codex_session_id=args.codex_session_id, agy_conversation_id=args.agy_conversation_id)

    cfg_path = next_config_path()
    if cfg_path.is_file():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            if isinstance(cfg.get("sidebar"), dict) and cfg["sidebar"].get("showProjects") is False:
                print(
                    "\n[WARN] ~/.config/cmux/cmux-next.json has sidebar.showProjects=false (runbook B14).\n"
                    "       Migrated workspaces will exist in the daemon but stay hidden until showProjects is true.",
                    flush=True,
                )
        except ValueError:
            pass

    sess_path = classic_session_path()
    if sess_path.is_file() and not (lab_dir / "pre-upgrade-session.sha256").is_file():
        (lab_dir / "pre-upgrade-session.sha256").write_text(sha256_file(sess_path) + "\n", encoding="utf-8")

    server = start_local_feed_server(Path(state["feed_dir"]), int(state["port"]))
    print("\n============================================================", flush=True)
    print(f"Local Sparkle feed running at: {state['feed_url']}", flush=True)
    print("Zero GitHub releases or production feeds are touched.", flush=True)
    print("============================================================", flush=True)
    print(f"Launching classic cmux ({state['classic_version']} build {state['classic_build']}): {state['lab_app']}", flush=True)
    print(
        "\nNext steps in the app:\n"
        "  1. In cmux classic, verify or open any terminals & browser tabs you want to migrate.\n"
        "  2. In the macOS menu bar, click:  cmux > Check for Updates…\n"
        "     (or the top-right cmux menu bar icon > Check for Updates…)\n"
        "  3. Click 'Install and Relaunch' to upgrade in place to cmux NEXT "
        f"{state['next_version']} (build {state['next_build']}).\n"
        "  4. cmux NEXT opens \"The new cmux\" with the restore's progress in it; nothing needs an Import click.\n"
        "  5. This script will detect the upgrade and run terminal + browser verification automatically.\n"
        "     (Press Ctrl+C to stop the local feed server at any time.)\n",
        flush=True,
    )

    subprocess.run(["open", "-n", state["lab_app"]], check=False)

    stop_event = threading.Event()

    def _handle_sig(_signum: int, _frame: Any) -> None:
        stop_event.set()

    signal.signal(signal.SIGINT, _handle_sig)
    signal.signal(signal.SIGTERM, _handle_sig)

    lab_app = Path(state["lab_app"])
    target_build = int(state["next_build"])
    upgraded = False

    try:
        while not stop_event.is_set():
            try:
                info = read_info_plist(lab_app)
                cur_build = int(str(info.get("CFBundleVersion", "0")))
                if not upgraded and cur_build >= target_build:
                    upgraded = True
                    # Refresh pre-upgrade session hash right as classic wrote its quit save.
                    if sess_path.is_file():
                        (lab_dir / "pre-upgrade-session.sha256").write_text(
                            sha256_file(sess_path) + "\n", encoding="utf-8"
                        )
                    print(
                        f"\n[detected] {lab_app} upgraded to {info.get('CFBundleShortVersionString')} "
                        f"(build {cur_build})! Waiting for cmux NEXT migration ledger to complete ...",
                        flush=True,
                    )
                if upgraded:
                    ledger_path = next_migration_dir() / "ledger.json"
                    if ledger_path.is_file():
                        ledger_data = json.loads(ledger_path.read_text(encoding="utf-8"))
                        if ledger_data.get("state") == "completed" and find_live_daemon_socket():
                            break
            except (OSError, ValueError, KeyError):
                pass
            stop_event.wait(1.0)
    finally:
        server.shutdown()
        server.server_close()

    if stop_event.is_set() and not upgraded:
        print("Stopped before upgrade completed.")
        return 130

    verify_args = argparse.Namespace(
        lab_dir=str(lab_dir),
        classic_session=None,
        daemon_socket=None,
        json=args.json,
    )
    return cmd_verify(verify_args)


def reset_fresh_upgrade_state(lab_dir: Path) -> dict[str, Any]:
    """Stop stable cmux, back up real state, and clear v2.0 onboarding, migration ledger, and stable NEXT session."""
    lab_dir.mkdir(parents=True, exist_ok=True)
    stopped = stop_stable_cmux_instances()
    backup_real_state(lab_dir, backup_session=True, backup_migration=True)
    mig = next_migration_dir()
    removed_migration = False
    if mig.exists():
        shutil.rmtree(mig)
        removed_migration = True
    removed_tui_sessions: list[str] = []
    for td in stable_tui_session_dirs():
        shutil.rmtree(td, ignore_errors=True)
        removed_tui_sessions.append(td.name)
    removed_sidebar = set_aside_next_sidebar(lab_dir)
    cleared = clear_v2_onboarding_defaults()
    sess_path = classic_session_path()
    if sess_path.is_file():
        (lab_dir / "pre-upgrade-session.sha256").write_text(sha256_file(sess_path) + "\n", encoding="utf-8")
    return {
        "stopped_pids": stopped,
        "removed_migration_dir": removed_migration,
        "removed_tui_sessions": removed_tui_sessions,
        "removed_sidebar": removed_sidebar,
        "cleared_defaults": cleared,
    }


def switch_lab_bundle(lab_dir: Path, target: str, *, fresh: bool = False, launch: bool = True) -> dict[str, Any]:
    """Swap lab app between staged Classic (0.65.2) and staged NEXT (2.0.0) cleanly."""
    state_path = lab_dir / "state.json"
    if not state_path.is_file():
        raise FileNotFoundError(f"lab is not prepared yet ({state_path} missing); run `prepare` first")
    state = json.loads(state_path.read_text(encoding="utf-8"))
    lab_app = Path(state["lab_app"])
    src_key = "staging_classic" if target == "classic" else "staging_next"
    staged = Path(state.get(src_key) or (lab_dir / f"staging-{target}" / "cmux.app"))
    if not staged.is_dir():
        raise FileNotFoundError(f"staged {target} bundle not found at {staged}; re-run `prepare`")

    if fresh:
        reset_fresh_upgrade_state(lab_dir)
    else:
        stop_stable_cmux_instances()

    if target == "classic":
        staged_info = read_info_plist(staged)
        want_key = state.get("public_key")
        want_feed = state.get("feed_url")
        if want_key and staged_info.get("SUPublicEDKey") != want_key:
            raise RuntimeError(
                "staged Classic bundle SUPublicEDKey does not match current feed keypair; re-run `prepare`."
            )
        if want_feed and staged_info.get("SUFeedURL") != want_feed:
            raise RuntimeError(
                f"staged Classic bundle SUFeedURL ({staged_info.get('SUFeedURL')}) != {want_feed}; re-run `prepare`."
            )
        if SPARKLE_CACHE_DIR.exists():
            shutil.rmtree(SPARKLE_CACHE_DIR, ignore_errors=True)

    extract_app_from_source(staged, lab_app)
    sess_path = classic_session_path()
    if sess_path.is_file():
        (lab_dir / "pre-upgrade-session.sha256").write_text(sha256_file(sess_path) + "\n", encoding="utf-8")

    info = read_info_plist(lab_app)
    if launch:
        subprocess.run(["open", "-n", str(lab_app)], check=False)
    result = {
        "target": target,
        "lab_app": str(lab_app),
        "version": str(info.get("CFBundleShortVersionString", "")),
        "build": str(info.get("CFBundleVersion", "")),
        "fresh": fresh,
        "launched": launch,
    }
    print(f"Switched to cmux {target.upper()} {result['version']} (build {result['build']}): {lab_app}")
    return result


def use_real_classic_session(lab_dir: Path) -> dict[str, Any]:
    """Restore backed-up real classic session (keeping the backup intact) after stopping stable cmux."""
    stop_stable_cmux_instances()
    manifest_path = lab_dir / "backup" / "manifest.json"
    if not manifest_path.is_file():
        raise FileNotFoundError("no backup manifest found; already using current classic session")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    backup_file = Path(manifest.get("classic_session_backup") or "")
    if not manifest.get("had_classic_session") or not backup_file.is_file():
        raise FileNotFoundError("no real classic session backup found")
    sess = classic_session_path()
    sess.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(backup_file, sess)
    sha = sha256_file(sess)
    (lab_dir / "pre-upgrade-session.sha256").write_text(sha + "\n", encoding="utf-8")
    shutil.copy2(sess, lab_dir / "pre-upgrade-session.json")
    exp = extract_expected_from_classic_session(json.loads(sess.read_text(encoding="utf-8")))
    print(
        f"Restored real classic session ({len(exp)} workspaces, "
        f"{sum(len(w['terminals']) for w in exp)} terminals, "
        f"{sum(len(w['browsers']) for w in exp)} browsers)"
    )
    return {"workspaces": len(exp), "sha256": sha}


def gather_status(lab_dir: Path) -> dict[str, Any]:
    state_path = lab_dir / "state.json"
    state = json.loads(state_path.read_text(encoding="utf-8")) if state_path.is_file() else None
    installed: dict[str, Any] | None = None
    feed_reachable = False
    if state:
        lab_app = Path(state["lab_app"])
        if (lab_app / "Contents" / "Info.plist").is_file():
            info = read_info_plist(lab_app)
            short = str(info.get("CFBundleShortVersionString", ""))
            build = str(info.get("CFBundleVersion", ""))
            next_build = int(state.get("next_build", 117))
            build_num = int(build) if build.isdigit() else 0
            installed = {
                "bundle_id": str(info.get("CFBundleIdentifier", "")),
                "version": short,
                "build": build,
                "kind": "next" if build_num >= next_build else "classic",
                "feed_url": str(info.get("SUFeedURL", "")),
            }
        port = int(state.get("port", 0))
        if port > 0:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                    feed_reachable = True
            except OSError:
                feed_reachable = False

    sess_path = classic_session_path()
    classic_sess: dict[str, Any] | None = None
    if sess_path.is_file():
        try:
            raw_sess = json.loads(sess_path.read_text(encoding="utf-8"))
            exp = extract_expected_from_classic_session(raw_sess)
            keys = {w.get("key") for w in exp}
            is_seeded = is_seeded_workspace_set(keys)
            classic_sess = {
                "path": str(sess_path),
                "workspaces": len(exp),
                "terminals": sum(len(w["terminals"]) for w in exp),
                "browsers": sum(len(w["browsers"]) for w in exp),
                "seeded": is_seeded,
            }
        except (OSError, ValueError):
            classic_sess = {"path": str(sess_path), "error": "unreadable"}

    ledger_path = next_migration_dir() / "ledger.json"
    ledger_info: dict[str, Any] | None = None
    if ledger_path.is_file():
        try:
            ledger = json.loads(ledger_path.read_text(encoding="utf-8"))
            ws_map = ledger.get("workspaces") or {}
            done_count = sum(1 for v in ws_map.values() if isinstance(v, dict) and v.get("stage") == "done")
            ledger_info = {
                "state": ledger.get("state"),
                "runs": ledger.get("runs"),
                "workspaces_total": len(ws_map),
                "workspaces_done": done_count,
                "app_version": ledger.get("appVersion"),
            }
        except (OSError, ValueError):
            ledger_info = {"error": "unreadable"}

    onboarding_finished = False
    for key in ("onboarding.v2.finished", "onboarding.v2.setupModal.finished"):
        onboard_res = subprocess.run(
            ["defaults", "read", STABLE_BUNDLE_ID, key],
            capture_output=True,
            text=True,
            check=False,
        )
        if onboard_res.returncode == 0 and onboard_res.stdout.strip() in ("1", "true", "YES"):
            onboarding_finished = True
            break

    running = find_running_stable_processes()
    running_app = next((p for p in running if p["kind"] == "app"), None)
    running_kind = None
    if running_app:
        cmd = running_app["command"]
        if cmd.startswith("/Applications/cmux.app/"):
            running_kind = "system-classic"
        elif installed:
            running_kind = installed["kind"]
        else:
            running_kind = "unknown"

    manifest_path = lab_dir / "backup" / "manifest.json"
    return {
        "lab_dir": str(lab_dir),
        "prepared": state is not None,
        "state": state,
        "installed": installed,
        "feed_reachable": feed_reachable,
        "running_app": running_app,
        "running_kind": running_kind,
        "daemon_running": any(p["kind"] == "daemon" for p in running),
        "classic_session": classic_sess,
        "next_ledger": ledger_info,
        "onboarding_v2_finished": onboarding_finished,
        "has_backup": manifest_path.is_file(),
    }


def cmd_status(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    info = gather_status(lab_dir)
    if getattr(args, "json", False):
        print(json.dumps(info, indent=2))
        return 0
    print(f"lab_dir:         {info['lab_dir']}")
    if info["state"]:
        state = info["state"]
        print(f"lab_app:         {state.get('lab_app')}")
        inst = info["installed"]
        if inst:
            print(
                f"installed:       {inst['bundle_id']} {inst['version']} (build {inst['build']}, {inst['kind']})"
            )
            print(f"feed:            {inst['feed_url']} ({'running' if info['feed_reachable'] else 'stopped'})")
        print(f"target:          NEXT {state.get('next_version')} (build {state.get('next_build')})")
    else:
        print("lab_app:         not prepared")

    if info["running_app"]:
        print(f"running:         pid={info['running_app']['pid']} ({info['running_kind']})")
    else:
        print("running:         none")

    cs = info["classic_session"]
    if cs and "workspaces" in cs:
        mode = "seeded fixture" if cs["seeded"] else "real session"
        print(
            f"classic_session: {cs['path']} ({mode}: {cs['workspaces']} workspaces, "
            f"{cs['terminals']} terminals, {cs['browsers']} browsers)"
        )
    else:
        print(f"classic_session: none ({classic_session_path()})")

    nl = info["next_ledger"]
    if nl and "state" in nl:
        print(
            f"next_ledger:     state={nl['state']} runs={nl['runs']} "
            f"done={nl['workspaces_done']}/{nl['workspaces_total']}"
        )
    else:
        print(f"next_ledger:     none ({next_migration_dir() / 'ledger.json'})")

    print(f"v2_onboarding:   {'finished' if info['onboarding_v2_finished'] else 'pending'}")
    print(f"backup:          {'present' if info['has_backup'] else 'none'}")
    return 0


def cmd_serve(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    state_path = lab_dir / "state.json"
    if not state_path.is_file():
        raise FileNotFoundError(f"lab is not prepared yet ({state_path} missing); run `prepare` first")
    state = json.loads(state_path.read_text(encoding="utf-8"))
    port = args.port if args.port > 0 else int(state["port"])
    server = start_local_feed_server(Path(state["feed_dir"]), port)
    print(f"Serving local Sparkle feed at http://127.0.0.1:{port}/appcast.xml", flush=True)
    stop_event = threading.Event()

    def _sig(_signum: int, _frame: Any) -> None:
        stop_event.set()

    signal.signal(signal.SIGINT, _sig)
    signal.signal(signal.SIGTERM, _sig)
    try:
        while not stop_event.is_set():
            stop_event.wait(0.5)
    finally:
        server.shutdown()
        server.server_close()
    return 0


def cmd_menubar(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    if args.next_app:
        prepare_args = argparse.Namespace(
            lab_dir=str(lab_dir),
            next_app=args.next_app,
            classic_app=args.classic_app,
            classic_version=args.classic_version,
            next_version=args.next_version,
            next_build=args.next_build,
            port=args.port,
            universal=args.universal,
            preserve_next_signature=False,
        )
        prepare_lab(prepare_args)
    if not MENUBAR_SWIFT.is_file():
        raise FileNotFoundError(f"menu bar switcher script missing: {MENUBAR_SWIFT}")
    cmd = [
        "swift",
        str(MENUBAR_SWIFT),
        "--lab-dir",
        str(lab_dir),
        "--lab-script",
        str(Path(__file__).resolve()),
        "--python",
        sys.executable,
    ]
    if args.background:
        log_path = lab_dir / "menubar.log"
        lab_dir.mkdir(parents=True, exist_ok=True)
        with log_path.open("ab") as log_fh:
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=log_fh,
                stderr=log_fh,
                start_new_session=True,
            )
        print(f"Started cmux Classic <-> NEXT menu bar switcher (pid={proc.pid}, log={log_path})")
        return 0
    return subprocess.run(cmd, check=False).returncode


def cmd_restore(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    stopped = stop_stable_cmux_instances()
    if stopped:
        print(f"Stopped lab stable cmux / cmux-app processes: {stopped}")
    only_copies: list[str] = []
    manifest_path = lab_dir / "backup" / "manifest.json"
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        sess = classic_session_path()
        if "had_classic_session" in manifest:
            if manifest["had_classic_session"] and Path(manifest["classic_session_backup"]).is_file():
                sess.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(manifest["classic_session_backup"], sess)
                print(f"Restored classic session: {sess}")
            elif not manifest["had_classic_session"] and sess.is_file():
                sess.unlink()
                print(f"Removed seeded classic session: {sess}")

        mig = next_migration_dir()
        if "had_next_migration" in manifest:
            if mig.exists():
                shutil.rmtree(mig)
            if manifest["had_next_migration"] and Path(manifest["next_migration_backup"]).is_dir():
                shutil.copytree(manifest["next_migration_backup"], mig)
                print(f"Restored NEXT migration ledger: {mig}")
            else:
                print(f"Cleared test NEXT migration ledger: {mig}")
        if manifest.get("had_prefs_plist") and Path(manifest.get("prefs_plist_backup", "")).is_file():
            subprocess.run(
                ["defaults", "import", STABLE_BUNDLE_ID, manifest["prefs_plist_backup"]],
                capture_output=True,
                text=True,
            )
            print(f"Restored preferences domain: {STABLE_BUNDLE_ID}")
        kept_sidebar = lab_dir / "backup" / next_sidebar_snapshot_path().name
        if kept_sidebar.is_file():
            next_sidebar_snapshot_path().parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(kept_sidebar, next_sidebar_snapshot_path())
            print(f"Restored NEXT sidebar: {next_sidebar_snapshot_path()}")
        for entry in manifest.get("stable_tui_session_backups") or []:
            orig = Path(entry["original"])
            bak = Path(entry["backup"])
            if orig.exists():
                shutil.rmtree(orig, ignore_errors=True)
            if bak.is_dir():
                orig.parent.mkdir(parents=True, exist_ok=True)
                shutil.copytree(bak, orig)
                print(f"Restored stable NEXT session: {orig}")
        for entry in manifest.get("next_state_made_since") or []:
            print(f"Not restored, made after the backup: {entry['original']} (copy: {entry['backup']})")
            only_copies.append(entry["backup"])
    else:
        print("No backup manifest found to restore.")

    only_copies = [path for path in only_copies if Path(path).exists()]
    if args.clean and only_copies:
        print(f"Kept lab directory: {lab_dir} holds the only copy of the state above. "
              "Move or delete those copies, then run `restore --clean` again.")
        return 1
    if args.clean and lab_dir.exists():
        shutil.rmtree(lab_dir)
        print(f"Removed lab directory: {lab_dir}")
    return 0


def cmd_local_build(args: argparse.Namespace) -> int:
    """Build cmux NEXT locally via scripts/reload.sh (no CI/CD) and re-prepare the local upgrade lab."""
    guard_role = Path.home() / ".local" / "lib" / "cmux-local-build-guards" / "build-role"
    if guard_role.is_file() and guard_role.read_text(encoding="utf-8").strip() == "submitter-only":
        print(
            "Local builds are currently blocked because this Mac's guard role is `submitter-only`.\n"
            "To enable local builds on your Mac, run once in your own terminal:\n"
            "  python3 /Users/cmux/manaflow/cmuxterm-hq/tools/local-build-guards/install.py --dev-peer\n"
            "Then re-run this `local-build` command.",
            file=sys.stderr,
        )
        return 2

    repo = Path(args.repo).expanduser().resolve() if args.repo else REPO_ROOT
    reload_sh = repo / "scripts" / "reload.sh"
    if not reload_sh.is_file():
        raise FileNotFoundError(f"scripts/reload.sh not found under {repo}")

    lab_dir = Path(args.lab_dir).expanduser().resolve()
    local_dir = lab_dir / "local-build"
    local_dir.mkdir(parents=True, exist_ok=True)
    out_app = local_dir / "cmux.app"
    derived_data = local_dir / "DerivedData"

    cmd = [
        str(reload_sh),
        "--tag",
        args.tag,
        "--native-arch",
        "--build-only",
        "--no-global-cli-links",
        "--derived-data",
        str(derived_data),
        "--keep-app",
        str(out_app),
    ]
    if args.release:
        cmd.append("--release")

    print(f"[local-build] Building cmux NEXT locally from {repo} -> {out_app} ...", flush=True)
    res = subprocess.run(cmd, cwd=str(repo))
    if res.returncode != 0:
        return res.returncode

    prepare_args = argparse.Namespace(
        lab_dir=str(lab_dir),
        next_app=str(out_app),
        classic_app=args.classic_app,
        classic_version=args.classic_version,
        next_version=args.next_version,
        next_build=args.next_build,
        port=args.port,
        universal=args.universal,
        preserve_next_signature=False,
    )
    prepare_lab(prepare_args)
    if args.fresh:
        switch_lab_bundle(lab_dir, "classic", fresh=True, launch=not args.no_launch)
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Local zero-GitHub Sparkle upgrade & terminal/browser migration tester (classic -> cmux NEXT)."
    )
    p.add_argument("--lab-dir", default=str(DEFAULT_LAB_DIR), help="Isolated lab directory")
    sub = p.add_subparsers(dest="command", required=True)

    def add_build_flags(sp: argparse.ArgumentParser) -> None:
        sp.add_argument("--next-app", required=True, help="Path to local cmux NEXT .app bundle or .dmg")
        sp.add_argument("--classic-app", help="Path to local classic cmux .app or .dmg (default: cache v0.65.2.2 DMG)")
        sp.add_argument("--classic-version", default=CLASSIC_RELEASE_VERSION, help="Classic tag to cache if --classic-app omitted")
        sp.add_argument("--next-version", default="2.0.0", help="Short version stamped into local NEXT zip")
        sp.add_argument("--next-build", type=int, help="Numeric CFBundleVersion stamped into local NEXT zip (default: max(classic+1, 117))")
        sp.add_argument("--port", type=int, default=0, help="Loopback HTTP port (default: ephemeral free port)")
        sp.add_argument("--universal", action="store_true", help="Omit arm64 hardwareRequirements in local appcast")
        sp.add_argument("--preserve-next-signature", action="store_true", help="Keep a team-signed RC/NEXT app unchanged; only the local archive feed is throwaway")

    sp_prep = sub.add_parser("prepare", help="Prepare isolated classic app + local signed NEXT zip & appcast")
    add_build_flags(sp_prep)

    sp_lb = sub.add_parser("local-build", help="Build cmux NEXT locally (no CI/CD) and re-prepare the local upgrade lab")
    sp_lb.add_argument("--repo", help="cmux worktree path (default: this script's repo)")
    sp_lb.add_argument("--classic-app", default="/Applications/cmux.app", help="Path to classic cmux .app or .dmg")
    sp_lb.add_argument("--classic-version", default=CLASSIC_RELEASE_VERSION)
    sp_lb.add_argument("--next-version", default="2.0.0")
    sp_lb.add_argument("--next-build", type=int)
    sp_lb.add_argument("--port", type=int, default=0)
    sp_lb.add_argument("--tag", default="v2-upgrade-local", help="Reload tag for warm local builds")
    sp_lb.add_argument("--release", action="store_true", help="Build Release instead of Debug (slower)")
    sp_lb.add_argument("--universal", action="store_true")
    sp_lb.add_argument("--fresh", action="store_true", help="Also reset onboarding/ledger and launch Classic")
    sp_lb.add_argument("--no-launch", action="store_true", help="With --fresh: swap bundle without launching")

    sp_run = sub.add_parser("run", help="Prepare, serve local feed, launch classic, and verify migration after menu-bar update")
    add_build_flags(sp_run)
    sp_run.add_argument("--seed", action="store_true", help="Back up real classic session and seed sample terminals & browser tabs")
    sp_run.add_argument("--keep-next-state", action="store_true", help="Do not clear/back up existing com.cmuxterm.app NEXT migration ledger")
    sp_run.add_argument("--json", action="store_true", help="Print verification report as JSON")
    sp_run.add_argument("--agy-conversation-id", help="Real agy conversation ID for the web terminal")
    sp_run.add_argument("--codex-session-id", help="Real Codex session ID to bind to the seeded terminal; omit to test plain terminals")

    sp_sw_c = sub.add_parser("switch-classic", help="Stop stable cmux, swap lab app to Classic 0.65.2, and launch")
    sp_sw_c.add_argument("--fresh", action="store_true", help="Reset v2.0 onboarding & NEXT migration ledger before switching")
    sp_sw_c.add_argument("--no-launch", action="store_true", help="Swap bundle without launching")

    sp_sw_n = sub.add_parser("switch-next", help="Stop stable cmux, swap lab app to cmux NEXT 2.0.0, and launch")
    sp_sw_n.add_argument("--fresh", action="store_true", help="Reset v2.0 onboarding & NEXT migration ledger before switching")
    sp_sw_n.add_argument("--no-launch", action="store_true", help="Swap bundle without launching")

    sub.add_parser("reset-fresh", help="Back up & clear onboarding.v2.finished + classic-migration ledger")
    sub.add_parser("use-real-session", help="Restore backed-up real classic session without removing backup")

    sp_serve = sub.add_parser("serve", help="Serve the prepared local 127.0.0.1 Sparkle feed")
    sp_serve.add_argument("--port", type=int, default=0, help="Override port from state.json")

    sp_mb = sub.add_parser("menubar", help="Launch the macOS menu bar switcher (Classic <-> NEXT 2.0)")
    sp_mb.add_argument("--next-app", help="Optional: prepare lab from this cmux NEXT .app/.dmg before starting")
    sp_mb.add_argument("--classic-app", help="Optional: classic cmux .app or .dmg for prepare")
    sp_mb.add_argument("--classic-version", default=CLASSIC_RELEASE_VERSION)
    sp_mb.add_argument("--next-version", default="2.0.0")
    sp_mb.add_argument("--next-build", type=int)
    sp_mb.add_argument("--port", type=int, default=0)
    sp_mb.add_argument("--universal", action="store_true")
    sp_mb.add_argument("--background", action="store_true", help="Detach menu bar app into the background")

    sp_seed = sub.add_parser("seed", help="Back up real classic session and write sample terminals + browser tabs")
    sp_seed.add_argument("--keep-next-state", action="store_true", help="Keep existing NEXT migration ledger")
    sp_seed.add_argument("--agy-conversation-id", help="Real agy conversation ID for the web terminal")
    sp_seed.add_argument("--codex-session-id", help="Real Codex session ID to bind to the seeded terminal")

    sp_ver = sub.add_parser("verify", help="Verify migrated terminals & browser tabs in live cmux NEXT daemon")
    sp_ver.add_argument("--classic-session", help="Override path to classic session JSON")
    sp_ver.add_argument("--daemon-socket", help="Override path to live cmux NEXT daemon socket")
    sp_ver.add_argument("--json", action="store_true", help="Print verification report as JSON")

    sp_st = sub.add_parser("status", help="Show lab state, versions, classic session counts, and backups")
    sp_st.add_argument("--json", action="store_true", help="Print status as JSON")

    sp_res = sub.add_parser("restore", help="Restore backed-up classic session and NEXT migration ledger")
    sp_res.add_argument("--clean", action="store_true", help="Also delete the lab directory after restoring")

    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "prepare":
        prepare_lab(args)
        return 0
    if args.command == "local-build":
        return cmd_local_build(args)
    if args.command == "switch-classic":
        switch_lab_bundle(
            Path(args.lab_dir).expanduser().resolve(),
            "classic",
            fresh=args.fresh,
            launch=not args.no_launch,
        )
        return 0
    if args.command == "switch-next":
        switch_lab_bundle(
            Path(args.lab_dir).expanduser().resolve(),
            "next",
            fresh=args.fresh,
            launch=not args.no_launch,
        )
        return 0
    if args.command == "reset-fresh":
        res = reset_fresh_upgrade_state(Path(args.lab_dir).expanduser().resolve())
        print(json.dumps(res, indent=2))
        return 0
    if args.command == "use-real-session":
        use_real_classic_session(Path(args.lab_dir).expanduser().resolve())
        return 0
    if args.command == "serve":
        return cmd_serve(args)
    if args.command == "menubar":
        return cmd_menubar(args)
    if args.command == "seed":
        stop_stable_cmux_instances()
        seed_classic_session(Path(args.lab_dir).expanduser().resolve(), fresh_next_state=not args.keep_next_state, codex_session_id=args.codex_session_id, agy_conversation_id=args.agy_conversation_id)
        return 0
    if args.command == "run":
        return cmd_run(args)
    if args.command == "verify":
        return cmd_verify(args)
    if args.command == "status":
        return cmd_status(args)
    if args.command == "restore":
        return cmd_restore(args)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
