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
  run      Prepare, optionally --seed, serve local feed, launch classic, wait & verify
  prepare  Build the local lab classic app + signed NEXT zip + local appcast only
  seed     Back up real classic session and write a rich terminal+browser fixture
  verify   Verify bundle version, ledger, unchanged classic session, terminals & browsers
  status   Show current lab state, versions, session counts, and backups
  restore  Restore backed-up classic session / NEXT migration state (and --clean lab)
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
CLASSIC_RELEASE_VERSION = "v0.65.2.2"
CLASSIC_DMG_URL_TEMPLATE = (
    "https://github.com/manaflow-ai/cmux/releases/download/{version}/cmux-macos.dmg"
)
STABLE_BUNDLE_ID = "com.cmuxterm.app"
PRODUCTION_FEED_FRAGMENTS = (
    "github.com/manaflow-ai/cmux/releases/",
    "files.cmux.com/stable/",
    "files.cmux.com/nightly/",
    "files.cmux.com/rc/",
    "files-next.cmux.com/",
)
DEFAULT_LAB_DIR = Path.home() / "Library" / "Application Support" / "cmux-classic-upgrade-lab"


def classic_support_dir(home: Path | None = None) -> Path:
    h = home or Path.home()
    return h / "Library" / "Application Support" / "cmux"


def classic_session_path(home: Path | None = None, bundle_id: str = STABLE_BUNDLE_ID) -> Path:
    return classic_support_dir(home) / f"session-{bundle_id}.json"


def next_migration_dir(home: Path | None = None, bundle_id: str = STABLE_BUNDLE_ID) -> Path:
    h = home or Path.home()
    return h / "Library" / "Application Support" / "cmux-next" / bundle_id / "classic-migration"


def next_config_path(home: Path | None = None) -> Path:
    h = home or Path.home()
    return h / ".config" / "cmux" / "cmux-next.json"


def default_daemon_sockets(tmpdir: str | None = None, uid: int | None = None) -> list[Path]:
    t = tmpdir or os.environ.get("TMPDIR")
    if not t:
        try:
            t = subprocess.run(
                ["getconf", "DARWIN_USER_TEMP_DIR"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            t = "/tmp"
    u = os.getuid() if uid is None else uid
    base = Path(t) / f"cmux-tui-{u}"
    return [base / "cmux-app.sock", base / "cmux-app"]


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


def strip_profile_entitlements_and_adhoc_sign(app_path: Path) -> None:
    """Ad-hoc re-sign an app bundle without profile-bound entitlements so Sparkle XPC and AMFI accept it."""
    subprocess.run(["xattr", "-dr", "com.apple.quarantine", str(app_path)], capture_output=True, text=True)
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


def build_seed_session(fixture_root: Path, *, now: float | None = None) -> dict[str, Any]:
    """Create a realistic classic v1 session with split terminals and browser tabs."""
    api_dir = fixture_root / "api"
    worker_dir = fixture_root / "worker"
    scripts_dir = fixture_root / "scripts"
    web_dir = fixture_root / "web"
    for d in (api_dir, worker_dir, scripts_dir, web_dir):
        d.mkdir(parents=True, exist_ok=True)

    group_id = "grp-migration-lab"

    def term_panel(pid: str, folder: Path, title: str, scrollback: str | None = None) -> dict[str, Any]:
        term: dict[str, Any] = {
            "workingDirectory": str(folder),
            "isRemoteTerminal": False,
        }
        if scrollback:
            term["scrollback"] = scrollback
        return {
            "id": pid,
            "type": "terminal",
            "directory": str(folder),
            "title": title,
            "terminal": term,
        }

    def browser_panel(pid: str, url: str) -> dict[str, Any]:
        return {
            "id": pid,
            "type": "browser",
            "browser": {"urlString": url},
        }

    p_api = "panel-term-api"
    p_worker = "panel-term-worker"
    p_scripts = "panel-term-scripts"
    p_b1 = "panel-browser-example"
    p_b2 = "panel-browser-cmux"
    p_web = "panel-term-web"
    p_b3 = "panel-browser-docs"

    ws_terminals = {
        "stableId": "classic-lab-ws-terminals",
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
            term_panel(p_api, api_dir, "api-server", "\x1b[32m$\x1b[0m echo classic-scrollback-api\r\nclassic-scrollback-api"),
            term_panel(p_worker, worker_dir, "worker"),
            term_panel(p_scripts, scripts_dir, "scripts"),
        ],
    }

    ws_browsers = {
        "stableId": "classic-lab-ws-browsers",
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
        "stableId": "classic-lab-ws-mixed",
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
            term_panel(p_web, web_dir, "web-dev"),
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
                "sidebar": {"isVisible": True, "width": 240},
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


def extract_expected_from_classic_session(session_data: dict[str, Any]) -> list[dict[str, Any]]:
    """Extract expected migratable workspaces, terminals, and browser URLs from a classic v1 session."""
    expected: list[dict[str, Any]] = []
    seen_keys: set[str] = set()
    for win in session_data.get("windows") or []:
        manager = win.get("tabManager") or {}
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


def query_daemon_workspaces(sock_path: Path, timeout: float = 10.0) -> dict[str, Any]:
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    try:
        conn.connect(str(sock_path))
        conn.sendall((json.dumps({"id": 1, "cmd": "list-workspaces"}) + "\n").encode("utf-8"))
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8")) if buf else {}
    finally:
        conn.close()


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
        add(
            "classic_session_unchanged",
            classic_sha_before == classic_sha_after,
            f"before={classic_sha_before[:12]} after={classic_sha_after[:12]}",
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
    for exp in expected_workspaces:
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

        if duplicates > 1:
            add(f"no_duplicates:{name}", False, f"found {duplicates} workspaces named {name!r}")
        else:
            add(f"no_duplicates:{name}", True, f"unique workspace {name!r}")

        tabs: list[dict[str, Any]] = []
        collect_daemon_tabs(matched, tabs)
        actual_urls: list[str] = []
        actual_term_cwds: list[str] = []
        for tab in tabs:
            url = tab.get("url") or tab.get("pinned_url") or ""
            if isinstance(url, str) and url.strip():
                actual_urls.append(url.strip())
            else:
                cwd = tab.get("cwd") or ""
                actual_term_cwds.append(cwd if isinstance(cwd, str) else "")

        exp_terms = exp["terminals"]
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
                "ok": (
                    (not key or ledger_ok)
                    and duplicates <= 1
                    and term_count_ok
                    and not missing_cwds
                    and browser_count_ok
                    and not missing_urls
                ),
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


def pick_free_port(requested: int) -> int:
    if requested > 0:
        return requested
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def generate_throwaway_keys(keys_dir: Path) -> str:
    if keys_dir.exists():
        shutil.rmtree(keys_dir)
    keys_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(keys_dir, 0o700)
    return run_cmd(["swift", str(KEYS_SWIFT), "generate", str(keys_dir)]).stdout.strip()


def sign_archive(keys_dir: Path, archive_path: Path) -> str:
    return run_cmd(["swift", str(KEYS_SWIFT), "sign", str(keys_dir), str(archive_path)]).stdout.strip()


def prepare_lab(args: argparse.Namespace) -> dict[str, Any]:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    lab_dir.mkdir(parents=True, exist_ok=True)
    next_src = Path(args.next_app).expanduser().resolve()
    if not next_src.exists():
        raise FileNotFoundError(f"--next-app not found: {next_src}")

    port = pick_free_port(args.port)
    feed_base = f"http://127.0.0.1:{port}"
    feed_url = f"{feed_base}/appcast.xml"

    classic_src = ensure_classic_source(lab_dir, args.classic_app, args.classic_version)
    lab_app = lab_dir / "app" / "cmux.app"
    staging_next = lab_dir / "staging-next" / "cmux.app"
    feed_dir = lab_dir / "feed"
    keys_dir = lab_dir / "keys"

    print(f"[1/4] Generating throwaway local Ed25519 Sparkle keypair in {keys_dir} ...", flush=True)
    public_key = generate_throwaway_keys(keys_dir)

    print(f"[2/4] Preparing isolated classic cmux.app at {lab_app} ...", flush=True)
    extract_app_from_source(classic_src, lab_app)
    classic_info = read_info_plist(lab_app)
    classic_build = int(str(classic_info.get("CFBundleVersion", "113")))
    classic_short = str(classic_info.get("CFBundleShortVersionString", "0.65.2.2"))
    classic_info["CFBundleIdentifier"] = STABLE_BUNDLE_ID
    classic_info["SUFeedURL"] = feed_url
    classic_info["SUPublicEDKey"] = public_key
    classic_info["SUEnableAutomaticChecks"] = True
    ats = dict(classic_info.get("NSAppTransportSecurity") or {})
    ats["NSAllowsLocalNetworking"] = True
    classic_info["NSAppTransportSecurity"] = ats
    write_info_plist(lab_app, classic_info)
    strip_profile_entitlements_and_adhoc_sign(lab_app)

    next_build = args.next_build if args.next_build is not None else max(classic_build + 1, 117)
    next_version = args.next_version

    print(f"[3/4] Packaging local cmux NEXT {next_version} (build {next_build}) from {next_src} ...", flush=True)
    extract_app_from_source(next_src, staging_next)
    next_info = read_info_plist(staging_next)
    next_info["CFBundleIdentifier"] = STABLE_BUNDLE_ID
    next_info["CFBundleName"] = "cmux"
    next_info["CFBundleDisplayName"] = "cmux"
    next_info["CFBundleShortVersionString"] = next_version
    next_info["CFBundleVersion"] = str(next_build)
    next_info["SUFeedURL"] = feed_url
    next_info["SUPublicEDKey"] = public_key
    next_info["SUAllowsAutomaticUpdates"] = False
    ls_env = next_info.get("LSEnvironment")
    if isinstance(ls_env, dict):
        ls_env.pop("CMUX_TAG", None)
        if ls_env:
            next_info["LSEnvironment"] = ls_env
        else:
            next_info.pop("LSEnvironment", None)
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
        "feed_dir": str(feed_dir),
        "port": port,
        "feed_url": feed_url,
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


def clear_v2_onboarding_defaults(bundle_id: str = STABLE_BUNDLE_ID) -> dict[str, bool]:
    """Read and clear cmux 2.0 onboarding completion keys so fresh-upgrade tests show v2.0 onboarding."""
    prior: dict[str, bool] = {}
    for key in ("onboarding.v2.finished", "onboarding.immersive.demoWorkspaceIDs"):
        res = subprocess.run(
            ["defaults", "read", bundle_id, key],
            capture_output=True,
            text=True,
        )
        prior[key] = res.returncode == 0
        if res.returncode == 0:
            subprocess.run(["defaults", "delete", bundle_id, key], capture_output=True, text=True)
    return prior


def backup_real_state(lab_dir: Path, *, backup_session: bool, backup_migration: bool) -> dict[str, Any]:
    backup_dir = lab_dir / "backup"
    meta_path = backup_dir / "manifest.json"
    if meta_path.is_file():
        return json.loads(meta_path.read_text(encoding="utf-8"))
    backup_dir.mkdir(parents=True, exist_ok=True)
    manifest: dict[str, Any] = {"created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}

    sess = classic_session_path()
    if backup_session:
        manifest["had_classic_session"] = sess.is_file()
        if sess.is_file():
            shutil.copy2(sess, backup_dir / sess.name)
            manifest["classic_session_backup"] = str(backup_dir / sess.name)

    mig = next_migration_dir()
    if backup_migration:
        manifest["had_next_migration"] = mig.exists()
        if mig.exists():
            dst = backup_dir / "classic-migration"
            shutil.copytree(mig, dst)
            manifest["next_migration_backup"] = str(dst)
        prefs = Path.home() / "Library" / "Preferences" / f"{STABLE_BUNDLE_ID}.plist"
        manifest["had_prefs_plist"] = prefs.is_file()
        if prefs.is_file():
            shutil.copy2(prefs, backup_dir / prefs.name)
            manifest["prefs_plist_backup"] = str(backup_dir / prefs.name)

    meta_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def seed_classic_session(lab_dir: Path, *, fresh_next_state: bool = True) -> dict[str, Any]:
    lab_dir.mkdir(parents=True, exist_ok=True)
    backup_real_state(lab_dir, backup_session=True, backup_migration=fresh_next_state)

    fixture_root = lab_dir / "fixture-dirs"
    session = build_seed_session(fixture_root)
    sess_path = classic_session_path()
    sess_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = sess_path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(session, indent=2) + "\n", encoding="utf-8")
    tmp.replace(sess_path)

    if fresh_next_state:
        mig = next_migration_dir()
        if mig.exists():
            shutil.rmtree(mig)
        clear_v2_onboarding_defaults()

    sha = sha256_file(sess_path)
    (lab_dir / "pre-upgrade-session.sha256").write_text(sha + "\n", encoding="utf-8")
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


def start_local_feed_server(feed_dir: Path, port: int) -> socketserver.TCPServer:
    handler = functools.partial(_QuietHandler, directory=str(feed_dir))

    class ReusableTCPServer(socketserver.TCPServer):
        allow_reuse_address = True

    server = ReusableTCPServer(("127.0.0.1", port), handler)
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
    session_data = json.loads(sess_path.read_text(encoding="utf-8"))
    expected = extract_expected_from_classic_session(session_data)

    sha_file = lab_dir / "pre-upgrade-session.sha256"
    sha_before = sha_file.read_text(encoding="utf-8").strip() if sha_file.is_file() else None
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
    )
    print_report(report, as_json=args.json)
    return 0 if report["ok"] else 1


def cmd_run(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    state = prepare_lab(args)

    if args.seed:
        seed_classic_session(lab_dir, fresh_next_state=not args.keep_next_state)
    elif not args.keep_next_state:
        backup_real_state(lab_dir, backup_session=True, backup_migration=True)
        mig = next_migration_dir()
        if mig.exists():
            shutil.rmtree(mig)
            print(f"Moved aside previous NEXT migration ledger (backed up under {lab_dir / 'backup'})")
        cleared = clear_v2_onboarding_defaults()
        if cleared.get("onboarding.v2.finished"):
            print("Cleared onboarding.v2.finished so cmux 2.0 first-launch onboarding opens after upgrade.")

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
        "  4. When cmux NEXT launches, walk through the cmux 2.0 onboarding and click 'Import'\n"
        "     on the cmux Classic card in Stage 4 (or click 'Import' on the post-onboarding prompt if skipped).\n"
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


def cmd_status(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
    state_path = lab_dir / "state.json"
    print(f"lab_dir:         {lab_dir}")
    if state_path.is_file():
        state = json.loads(state_path.read_text(encoding="utf-8"))
        print(f"lab_app:         {state.get('lab_app')}")
        lab_app = Path(state["lab_app"])
        if (lab_app / "Contents" / "Info.plist").is_file():
            info = read_info_plist(lab_app)
            print(
                f"installed:       {info.get('CFBundleIdentifier')} "
                f"{info.get('CFBundleShortVersionString')} (build {info.get('CFBundleVersion')})"
            )
            print(f"feed:            {info.get('SUFeedURL')}")
        print(f"target:          NEXT {state.get('next_version')} (build {state.get('next_build')})")
    else:
        print("lab_app:         not prepared")

    sess_path = classic_session_path()
    if sess_path.is_file():
        exp = extract_expected_from_classic_session(json.loads(sess_path.read_text(encoding="utf-8")))
        print(
            f"classic_session: {sess_path} ({len(exp)} workspaces, "
            f"{sum(len(w['terminals']) for w in exp)} terminals, "
            f"{sum(len(w['browsers']) for w in exp)} browsers)"
        )
    else:
        print(f"classic_session: none ({sess_path})")

    ledger_path = next_migration_dir() / "ledger.json"
    if ledger_path.is_file():
        ledger = json.loads(ledger_path.read_text(encoding="utf-8"))
        print(
            f"next_ledger:     state={ledger.get('state')} runs={ledger.get('runs')} "
            f"workspaces={len(ledger.get('workspaces') or {})}"
        )
    else:
        print(f"next_ledger:     none ({ledger_path})")

    manifest_path = lab_dir / "backup" / "manifest.json"
    print(f"backup:          {'present (' + str(manifest_path) + ')' if manifest_path.is_file() else 'none'}")
    return 0


def cmd_restore(args: argparse.Namespace) -> int:
    lab_dir = Path(args.lab_dir).expanduser().resolve()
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
    else:
        print("No backup manifest found to restore.")

    if args.clean and lab_dir.exists():
        shutil.rmtree(lab_dir)
        print(f"Removed lab directory: {lab_dir}")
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

    sp_prep = sub.add_parser("prepare", help="Prepare isolated classic app + local signed NEXT zip & appcast")
    add_build_flags(sp_prep)

    sp_run = sub.add_parser("run", help="Prepare, serve local feed, launch classic, and verify migration after menu-bar update")
    add_build_flags(sp_run)
    sp_run.add_argument("--seed", action="store_true", help="Back up real classic session and seed sample terminals & browser tabs")
    sp_run.add_argument("--keep-next-state", action="store_true", help="Do not clear/back up existing com.cmuxterm.app NEXT migration ledger")
    sp_run.add_argument("--json", action="store_true", help="Print verification report as JSON")

    sp_seed = sub.add_parser("seed", help="Back up real classic session and write sample terminals + browser tabs")
    sp_seed.add_argument("--keep-next-state", action="store_true", help="Keep existing NEXT migration ledger")

    sp_ver = sub.add_parser("verify", help="Verify migrated terminals & browser tabs in live cmux NEXT daemon")
    sp_ver.add_argument("--classic-session", help="Override path to classic session JSON")
    sp_ver.add_argument("--daemon-socket", help="Override path to live cmux NEXT daemon socket")
    sp_ver.add_argument("--json", action="store_true", help="Print verification report as JSON")

    sub.add_parser("status", help="Show lab state, versions, classic session counts, and backups")

    sp_res = sub.add_parser("restore", help="Restore backed-up classic session and NEXT migration ledger")
    sp_res.add_argument("--clean", action="store_true", help="Also delete the lab directory after restoring")

    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "prepare":
        prepare_lab(args)
        return 0
    if args.command == "seed":
        seed_classic_session(Path(args.lab_dir).expanduser().resolve(), fresh_next_state=not args.keep_next_state)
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
